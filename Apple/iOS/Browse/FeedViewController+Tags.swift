import UIKit
import SwiftUI

/// Tags of the cards: adding, renaming, removing them, and where they come from.
extension FeedViewController {
    /// Renames a tag on every media (also merges into an existing tag of the new name).
    func renameTag(_ old: String) {
        let a = UIAlertController(title: L("tag.rename.title", old), message: L("tag.rename.message"), preferredStyle: .alert)
        a.addTextField { $0.text = old; $0.clearButtonMode = .whileEditing; $0.accessibilityIdentifier = "renameField" }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.rename"), style: .default) { [weak self] _ in
            let new = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard !new.isEmpty, new.lowercased() != old else { return }
            do {
                let name = try Core.renameTag(old, to: new)
                self?.replaceTerm(old, with: name)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.reload(keepPosition: true)
                self?.toast.show(L("tag.renamed", old, name))
            } catch { self?.alert(L("common.couldNotRename"), error.localizedDescription) }
        })
        present(a, animated: true)
    }

    func deleteTag(_ t: TagView, from item: FeedItem) {
        try? Core.removeTag(t.label, from: item.mediaId)
        reload(keepPosition: true)
        toast.show(L("tag.deleted", t.label), action: L("common.undo")) { [weak self] in
            // Put back the same origin (yours, AI, or endorsed).
            if t.isAI { try? Core.addTag(t.label, to: item.mediaId, ai: true) }
            if t.isUser { try? Core.addTag(t.label, to: item.mediaId) }
            self?.reload(keepPosition: true)
        }
    }

    func feedCellDidTapAddTag(_ cell: FeedCell) {
        guard let item = cell.currentItem else { return }
        showTagPicker(item, post: cell.items, wholePost: false)
    }

    /// The tag adder (search, existing tags, create): from the "+" chip and from the long-press
    /// menu's "添加标签" items alike.
    func showTagPicker(_ item: FeedItem, post: [FeedItem], wholePost: Bool) {
        guard let scope = try? Core.postScope(item.postId) else { alert(L("post.unreadable.title"), L("common.tryAgain")); return }
        let model = TagPickerModel(media: item, scope: scope, wholePost: wholePost)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.rootView = AnyView(TagPickerView(model: model) { [weak self, weak host] in
            host?.dismiss(animated: true)
            self?.reload(keepPosition: true)
        })
        // the sheet's glass shows through the list
        host.view.backgroundColor = .clear
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    func showSources(_ item: FeedItem) {
        let vc = TagSourcesViewController(item: item)
        let nav = UINavigationController(rootViewController: vc)
        nav.sheetPresentationController?.detents = [.medium(), .large()]
        nav.sheetPresentationController?.prefersGrabberVisible = true
        present(nav, animated: true)
    }
}
