import AppKit

/// Folders: showing one, and putting media in and out of them.
extension MacFeedViewController {
    func removeFromFolder(_ folder: String, media: [String] = [], posts: [String] = []) {
        guard let receipt = try? Core.action(.folderRemove, media: media, posts: posts, folder: folder), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        reload(keepPosition: true)
        toast.show(L("folder.removed", receipt.count, folder), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
    }

    func showFolder(_ name: String?) {
        guard let name else { return onSearchKeys?(currentKeys().filter { !$0.hasPrefix("d:") }, true) ?? () }
        var f = FeedFilter(); f.folder = name
        search(f)
    }

    func folderMenuItem(_ title: String, media: [String] = [], posts: [String] = []) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for f in Core.folders() { sub.addItem(ClosureMenuItem(f.name) { [weak self] in self?.addToFolder(f.name, media: media, posts: posts) }) }
        if !sub.items.isEmpty { sub.addItem(.separator()) }
        sub.addItem(ClosureMenuItem(L("common.newFolderEllipsis")) { [weak self] in
            macPrompt(self?.view.window, title: L("common.newFolder"), placeholder: L("common.folderName")) { n in
                let n = n.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { self?.addToFolder(n, media: media, posts: posts) } }
        })
        mi.submenu = sub
        return mi
    }

    func addToFolder(_ name: String, media: [String], posts: [String]) {
        do {
            let receipt = try Core.action(.folderAdd, media: media, posts: posts, folder: name)
            let n = receipt.count
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            toast.show(n == 0 ? L("folder.already", name) : L("folder.added", n, name), action: n == 0 ? nil : L("common.undo")) { [weak self] in
                do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.reload(keepPosition: true)
            }
        } catch { macAlert(view.window, L("common.couldNotAddToFolder"), error.localizedDescription) }
    }
}
