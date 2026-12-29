import UIKit

/// The menu of a card (a long press).
extension FeedViewController {
    /// The long-press preview has the card's own rounded shape (the system's rectangle showed the
    /// background in the four corners).
    private func cardPreview(_ cv: UICollectionView, _ ip: IndexPath) -> UITargetedPreview? {
        // (out of the window, e.g. another tab chosen meanwhile, UIKit would throw)
        guard let cell = cv.cellForItem(at: ip), cell.window != nil else { return nil }
        let p = UIPreviewParameters()
        p.visiblePath = UIBezierPath(roundedRect: cell.contentView.bounds, cornerRadius: cell.contentView.layer.cornerRadius)
        p.backgroundColor = .clear
        return UITargetedPreview(view: cell.contentView, parameters: p)
    }

    func collectionView(_ cv: UICollectionView, contextMenuConfiguration config: UIContextMenuConfiguration, highlightPreviewForItemAt ip: IndexPath) -> UITargetedPreview? { cardPreview(cv, ip) }

    func collectionView(_ cv: UICollectionView, contextMenuConfiguration config: UIContextMenuConfiguration, dismissalPreviewForItemAt ip: IndexPath) -> UITargetedPreview? { cardPreview(cv, ip) }

    func collectionView(_ cv: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        cardMenuOpen = true
    }

    func collectionView(_ cv: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        let closed = { [weak self] in
            guard let self else { return }
            self.cardMenuOpen = false
            let waiting = self.afterCardMenu
            self.afterCardMenu = []
            waiting.forEach { $0() }
        }
        if let animator { animator.addCompletion(closed) } else { closed() }
    }

    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, let cell = cv.cellForItem(at: ip) as? FeedCell, let item = cell.currentItem else { return nil }
        // on the post text, a long press selects words (the text view's own gesture)
        if cell.isOnText(cv.convert(point, to: cell)) { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            guard let self else { return nil }
            var top: [UIMenuElement] = []
            if !item.isLoose, let key = item.authorKey {
                top.append(UIAction(title: L("card.menu.onlyAuthor", item.authorDisplay), image: UIImage(systemName: "person.crop.circle")) { _ in self.onlyAuthor(key) })
                if let sn = item.screenName, let u = URL(string: "https://x.com/\(sn)") {
                    top.append(UIAction(title: L("card.menu.openProfile", sn), image: UIImage(systemName: "arrow.up.right.square")) { _ in UIApplication.shared.open(u) })
                }
            }
            var tagging: [UIMenuElement] = [
                UIAction(title: L("card.menu.tagMedia"), image: UIImage(systemName: "tag")) { _ in self.showTagPicker(item, post: cell.items, wholePost: false) },
            ]
            if !item.isLoose {
                tagging.append(UIAction(title: L("card.menu.tagPost"), image: UIImage(systemName: "square.stack")) { _ in self.showTagPicker(item, post: cell.items, wholePost: true) })
            }
            let pending = item.tags.filter { $0.isAI && !$0.isUser }
            if !pending.isEmpty {
                tagging.append(UIAction(title: L("card.menu.approveAll"), image: UIImage(systemName: "checkmark.seal")) { _ in
                    pending.forEach { try? Core.addTag($0.label, to: item.mediaId) }
                    self.reload(keepPosition: true)
                })
            }
            let taggers = ModelStore.shared.taggerIds
            if !taggers.isEmpty {
                let ref = Core.MediaRef(mediaId: item.mediaId, path: item.path, kind: item.kind.rawValue, text: item.text)
                // one entry per model (built-in or external), the default starred
                let perModel: [UIMenuElement] = taggers.map { id in
                    UIMenu(title: ModelStore.shared.displayName(id), image: UIImage(systemName: id == ModelStore.shared.activeTaggerId ? "star.fill" : ExternalModels.isExternal(id) ? "network" : "cpu"), children: [
                        UIAction(title: L("card.menu.retagAdd"), image: UIImage(systemName: "plus.circle")) { _ in AutoTagger.shared.retag([ref], model: id, replaceOld: false) },
                        UIAction(title: L("card.menu.retagReplace"), image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in AutoTagger.shared.retag([ref], model: id, replaceOld: true) },
                    ])
                }
                tagging.append(taggers.count == 1
                    ? UIMenu(title: L("card.menu.retag"), image: UIImage(systemName: "sparkles"), children: (perModel.first as? UIMenu)?.children ?? [])
                    : UIMenu(title: L("card.menu.retag"), image: UIImage(systemName: "sparkles"), children: perModel))
            }
            if !item.tags.isEmpty {
                tagging.append(UIAction(title: L("card.menu.sources"), image: UIImage(systemName: "info.circle")) { _ in self.showSources(item) })
            }
            let perTag: [UIMenuElement] = item.tags.map { t in
                UIMenu(title: t.label, image: UIImage(systemName: t.isAI ? (t.isUser ? "checkmark.seal.fill" : "sparkles") : "tag"), children: self.tagActions(t, item: item))
            }
            var folderItems: [UIMenuElement] = [self.folderAddMenu(title: L("common.addToFolder"), image: "folder.badge.plus", media: [item.mediaId])]
            if !item.isLoose { folderItems.append(self.folderAddMenu(title: L("card.menu.postToFolder"), image: "folder.fill.badge.plus", posts: [item.postId])) }
            let inFolders = Core.mediaFolders(item.mediaId)
            if !inFolders.isEmpty {
                folderItems.append(UIMenu(title: L("common.removeFromFolder"), image: UIImage(systemName: "folder.badge.minus"), children: inFolders.map { f in
                    let media = UIAction(title: L("card.menu.removeMedia")) { _ in self.removeFromFolder(f, media: [item.mediaId]) }
                    let post = UIAction(title: L("card.menu.removePost")) { _ in self.removeFromFolder(f, posts: [item.postId]) }
                    return UIMenu(title: f, image: UIImage(systemName: "folder"), children: item.isLoose ? [media] : [media, post])
                }))
            }
            let redownload = UIAction(title: item.bad == nil ? L("card.menu.redownload") : L("card.menu.redownloadBad"), image: UIImage(systemName: "arrow.clockwise.icloud"),
                                      attributes: [], state: .off) { _ in self.repair(item) }
            var delete: [UIMenuElement] = []
            if !item.tags.isEmpty {
                delete.append(UIMenu(title: L("card.menu.deleteTag"), image: UIImage(systemName: "tag.slash"), children: item.tags.map { t in
                    UIAction(title: t.label, image: UIImage(systemName: "minus.circle"), attributes: .destructive) { _ in self.deleteTag(t, from: item) }
                }))
            }
            delete.append(UIAction(title: L("card.menu.deleteMedia"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self.deleteMedia([item]) })
            if !item.isLoose { delete.append(UIAction(title: L("card.menu.deletePost"), image: UIImage(systemName: "trash.square"), attributes: .destructive) { _ in
                self.deletePost(item) }) }
            var children: [UIMenuElement] = []
            if !top.isEmpty { children.append(UIMenu(title: "", options: .displayInline, children: top)) }
            let favAction = UIAction(title: item.isFavorite ? L("common.unfavorite") : L("common.favorite"),
                                     image: UIImage(systemName: item.isFavorite ? "star.slash" : "star.fill")) { _ in
                self.setFavorite(!item.isFavorite, for: item)
            }
            children.append(UIMenu(title: "", options: .displayInline, children: [favAction] + tagging))
            if !perTag.isEmpty { children.append(UIMenu(title: "", options: .displayInline, children: perTag)) }
            children.append(UIMenu(title: "", options: .displayInline, children: folderItems))
            if item.canRedownload { children.append(UIMenu(title: "", options: .displayInline, children: [redownload])) }
            children.append(UIMenu(title: "", options: .displayInline, children: delete))
            return UIMenu(children: children)
        })
    }

    /// Actions for one tag of one media (card menu and the tag chip's own long-press menu).
    func tagActions(_ t: TagView, item: FeedItem) -> [UIMenuElement] {
        var acts: [UIMenuElement] = [
            UIAction(title: L("card.menu.onlyTag"), image: UIImage(systemName: "line.3.horizontal.decrease.circle")) { [weak self] _ in self?.onlyLabel(t.label) },
            UIAction(title: L("card.menu.searchTag"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in self?.addTerm(t.label) },
        ]
        if t.isAI && !t.isUser {
            acts.append(UIAction(title: L("card.menu.approve"), image: UIImage(systemName: "checkmark.seal")) { [weak self] _ in
                try? Core.addTag(t.label, to: item.mediaId); self?.reload(keepPosition: true)
            })
        }
        acts.append(UIAction(title: L("card.menu.renameTag"), image: UIImage(systemName: "pencil")) { [weak self] _ in self?.renameTag(t.label) })
        acts.append(UIAction(title: L("card.menu.deleteTag"), image: UIImage(systemName: "tag.slash"), attributes: .destructive) { [weak self] _ in self?.deleteTag(t, from: item) })
        return acts
    }
}
