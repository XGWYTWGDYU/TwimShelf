import UIKit

/// Folders: showing one, and putting media in and out of them.
extension FeedViewController {
    func removeFromFolder(_ folder: String, media: [String] = [], posts: [String] = []) {
        guard let receipt = try? Core.action(.folderRemove, media: media, posts: posts, folder: folder), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        reload(keepPosition: true)
        toast.show(L("folder.removed", receipt.count, folder), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
    }

    /// Shows only one folder's media (nil = everything).
    func showFolder(_ name: String?) {
        guard let name else {
            if role == .browse && searchElsewhere { return }   // 浏览 has no search to clear
            searchField.tokens = searchField.tokens.filter { !(($0.representedObject as? String)?.hasPrefix("d:") ?? false) }
            return applyTokens()
        }
        var f = FeedFilter(); f.folder = name
        search(f)
    }

    /// "Add to folder" menu: existing folders plus a new one.
    func folderAddMenu(title: String, image: String, media: [String] = [], posts: [String] = []) -> UIMenu {
        let pick = UIDeferredMenuElement.uncached { [weak self] done in
            var acts: [UIMenuElement] = Core.folders().map { f in
                UIAction(title: f.name, image: UIImage(systemName: "folder")) { _ in self?.addToFolder(f.name, media: media, posts: posts) }
            }
            acts.append(UIAction(title: L("common.newFolderEllipsis"), image: UIImage(systemName: "folder.badge.plus")) { _ in
                self?.askFolderName { name in self?.addToFolder(name, media: media, posts: posts) }
            })
            done(acts)
        }
        return UIMenu(title: title, image: UIImage(systemName: image), children: [pick])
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
        } catch { alert(L("common.couldNotAddToFolder"), error.localizedDescription) }
    }

    func askFolderName(_ done: @escaping (String) -> Void) {
        let a = UIAlertController(title: L("common.newFolder"), message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = L("common.folderName") }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.create"), style: .default) { _ in
            let n = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { done(n) }
        })
        present(a, animated: true)
    }
}
