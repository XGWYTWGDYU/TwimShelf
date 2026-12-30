import AppKit

/// The menu of a card and of a tag (right-click).
extension MacFeedViewController {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let p = collection.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        guard let ip = collection.indexPathForItem(at: p), let card = collection.item(at: ip) as? FeedCard, let item = card.current else { return }
        if !item.isLoose, let key = item.authorKey {
            menu.addItem(ClosureMenuItem(L("card.menu.onlyAuthor", item.authorDisplay)) { [weak self] in var f = FeedFilter(); f.author = key; self?.search(f) })
            if let sn = item.screenName, let u = URL(string: "https://x.com/\(sn)") {
                menu.addItem(ClosureMenuItem(L("card.menu.openProfile", sn)) { NSWorkspace.shared.open(u) })
            }
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem(item.isFavorite ? L("common.unfavorite") : L("common.favorite")) { [weak self] in
            self?.setFavorite(!item.isFavorite, for: item)
        })
        menu.addItem(ClosureMenuItem(L("card.menu.tagMedia")) { [weak self] in self?.showTagPicker(card, anchor: card.view, rect: card.view.bounds, wholePost: false) })
        if !item.isLoose { menu.addItem(ClosureMenuItem(L("card.menu.tagPost")) { [weak self] in self?.showTagPicker(card, anchor: card.view, rect: card.view.bounds, wholePost: true) }) }
        let pending = item.tags.filter { $0.isAI && !$0.isUser }
        if !pending.isEmpty {
            menu.addItem(ClosureMenuItem(L("card.menu.approveAll")) { [weak self] in
                pending.forEach { try? Core.addTag($0.label, to: item.mediaId) }; self?.reload(keepPosition: true) })
        }
        let taggers = ModelStore.shared.taggerIds
        if !taggers.isEmpty {
            let ref = Core.MediaRef(mediaId: item.mediaId, path: item.path, kind: item.kind.rawValue, text: item.text)
            let retag = NSMenuItem(title: L("card.menu.retag"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for id in taggers {
                let modelMenu = taggers.count == 1 ? sub : NSMenu()
                modelMenu.addItem(ClosureMenuItem(L("card.menu.retagAdd")) { AutoTagger.shared.retag([ref], model: id, replaceOld: false) })
                modelMenu.addItem(ClosureMenuItem(L("card.menu.retagReplace")) { AutoTagger.shared.retag([ref], model: id, replaceOld: true) })
                if taggers.count == 1 { break }
                let mi = NSMenuItem(title: (id == ModelStore.shared.activeTaggerId ? "★ " : "") + ModelStore.shared.displayName(id), action: nil, keyEquivalent: "")
                mi.submenu = modelMenu
                sub.addItem(mi)
            }
            retag.submenu = sub
            menu.addItem(retag)
        }
        if !item.tags.isEmpty { menu.addItem(ClosureMenuItem(L("card.menu.sources")) { [weak self] in self?.showSources(item) }) }
        if !item.tags.isEmpty { menu.addItem(.separator()) }
        for t in item.tags {
            let mi = NSMenuItem(title: t.label, action: nil, keyEquivalent: "")
            mi.image = NSImage.tagDot(NSColor.tagColor(t))
            mi.submenu = tagMenu(t, item: item)
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        menu.addItem(folderMenuItem(L("common.addToFolder"), media: [item.mediaId]))
        if !item.isLoose { menu.addItem(folderMenuItem(L("card.menu.postToFolder"), posts: [item.postId])) }
        let inFolders = Core.mediaFolders(item.mediaId)
        if !inFolders.isEmpty {
            let out = NSMenuItem(title: L("common.removeFromFolder"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for f in inFolders {
                sub.addItem(ClosureMenuItem(L("folder.removeMedia", f)) { [weak self] in self?.removeFromFolder(f, media: [item.mediaId]) })
                if !item.isLoose { sub.addItem(ClosureMenuItem(L("folder.removePost", f)) { [weak self] in self?.removeFromFolder(f, posts: [item.postId]) }) }
            }
            out.submenu = sub
            menu.addItem(out)
        }
        if item.canRedownload {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(item.bad == nil ? L("card.menu.redownload") : L("card.menu.redownloadBad")) { [weak self] in self?.repair(item) })
        }
        menu.addItem(.separator())
        if !item.tags.isEmpty {
            let del = NSMenuItem(title: L("card.menu.deleteTag"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for t in item.tags { sub.addItem(ClosureMenuItem(t.label) { [weak self] in self?.deleteTag(t, from: item) }) }
            del.submenu = sub
            menu.addItem(del)
        }
        menu.addItem(ClosureMenuItem(L("card.menu.deleteMedia")) { [weak self] in self?.deleteMedia([item]) })
        if !item.isLoose { menu.addItem(ClosureMenuItem(L("card.menu.deletePost")) { [weak self] in self?.deletePost(item) }) }
    }

    /// Menu for one tag of one media (card menu, right-click on a tag pill and, `beside` the media
    /// in the viewer, on a row of its tags).
    func tagMenu(_ t: TagView, item: FeedItem, beside tags: ViewerTagsModel? = nil) -> NSMenu {
        let sub = NSMenu()
        sub.addItem(ClosureMenuItem(L("card.menu.onlyTag")) { [weak self] in
            guard let self else { return }
            self.dismissViewerImmediately()      // what it finds shows in 浏览
            var f = FeedFilter(); f.labels = [t.label]
            self.search(f)
        })
        sub.addItem(ClosureMenuItem(L("card.menu.searchTag")) { [weak self] in self?.dismissViewerImmediately(); self?.addTerm(t.label) })
        if t.isAI && !t.isUser { sub.addItem(ClosureMenuItem(L("card.menu.approve")) { [weak self] in
            if let tags { return tags.approve([t]) }
            try? Core.addTag(t.label, to: item.mediaId); self?.reload(keepPosition: true) }) }
        sub.addItem(ClosureMenuItem(L("card.menu.renameTag")) { [weak self] in self?.renameTag(t.label) })
        sub.addItem(.separator())
        sub.addItem(ClosureMenuItem(L("card.menu.deleteTag")) { [weak self] in if let tags { tags.remove(t) } else { self?.deleteTag(t, from: item) } })
        return sub
    }

    func favoriteMenu(item: FeedItem) -> NSMenu {
        let sub = NSMenu()
        sub.addItem(ClosureMenuItem(L("common.unfavorite")) { [weak self] in self?.setFavorite(false, for: item) })
        return sub
    }
}

final class ClosureMenuItem: NSMenuItem {
    private var handler: () -> Void = {}
    convenience init(_ title: String, _ handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.handler = handler
        target = self
    }
    @objc private func fire() { handler() }
}
