import AppKit
import SwiftUI

/// Tags of the cards: adding, renaming, removing them, and where they come from.
extension MacFeedViewController {
    /// Renames a tag on every media (merges into an existing tag of the new name); undoable.
    func renameTag(_ old: String) {
        macPrompt(view.window, title: L("tag.rename.title", old), message: L("tag.rename.message"), placeholder: old) { [weak self] text in
            let new = text.trimmingCharacters(in: .whitespaces)
            guard let self, !new.isEmpty, new.lowercased() != old else { return }
            do {
                let name = try Core.renameTag(old, to: new)
                self.onRenameTerm?(old, name)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.reload(keepPosition: true)
                self.toast.show(L("tag.renamed", old, name))
            } catch { macAlert(self.view.window, L("common.couldNotRename"), error.localizedDescription) }
        }
    }

    func deleteTag(_ t: TagView, from item: FeedItem) {
        try? Core.removeTag(t.label, from: item.mediaId)
        reload(keepPosition: true)
        toast.show(L("tag.deleted", t.label), action: L("common.undo")) { [weak self] in
            if t.isAI { try? Core.addTag(t.label, to: item.mediaId, ai: true) }
            if t.isUser { try? Core.addTag(t.label, to: item.mediaId) }
            self?.reload(keepPosition: true)
        }
    }

    func showSources(_ item: FeedItem) {
        let lines = item.tags.map { t -> String in
            let who = t.isUser && t.isAI ? L("tag.source.both") : (t.isAI ? "AI" : L("tag.source.me"))
            let models = t.models.map { ModelStore.shared.displayName($0) }
            return models.isEmpty ? L("tag.sourceLine", t.label, who) : L("tag.sourceLineModels", t.label, who, models.joined(separator: L("list.separator")))
        }
        macAlert(view.window, L("tag.sources.title"), lines.joined(separator: "\n"))
    }

    /// The tag adder, from the "+" pill and from the menu's L("card.addTag") items alike: the same view
    /// as on iOS (`TagPickerView`), floating in a popover beside the card.
    func showTagPicker(_ card: FeedCard, anchor: NSView, rect: NSRect, wholePost: Bool = false) {
        guard let item = card.current else { return }
        guard let scope = try? Core.postScope(item.postId) else { macAlert(view.window, L("post.unreadable.title"), L("common.tryAgain")); return }
        let model = TagPickerModel(media: item, scope: scope, wholePost: wholePost)
        model.onChange = { [weak self] in self?.reload(keepPosition: true) }
        let pop = NSPopover()
        let host = NSHostingController(rootView: TagPickerView(model: model) { [weak pop] in pop?.performClose(nil) })
        host.view.frame = NSRect(x: 0, y: 0, width: 360, height: 480)
        pop.contentViewController = host
        pop.contentSize = NSSize(width: 360, height: 480)
        pop.behavior = .transient
        pop.animates = true
        pop.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
        tagPopover = pop
        // released when it closes (it holds the picker and the whole tag list)
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: pop, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.tagPopover === pop { self?.tagPopover = nil } }
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }
}
