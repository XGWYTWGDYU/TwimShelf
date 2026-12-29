import UIKit

/// Filters from a card, favorites, deletion and repair.
extension FeedViewController {
    func onlyAuthor(_ key: String) {
        var f = FeedFilter(); f.author = key
        search(f)
    }

    func onlyLabel(_ label: String) {
        var f = FeedFilter(); f.labels = [label]
        search(f)
    }

    func setFavorite(_ on: Bool, for item: FeedItem) {
        guard let receipt = try? Core.action(on ? .favorite : .unfavorite, media: [item.mediaId]), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: self)
        reload(keepPosition: true)
        toast.show(L(on ? "favorite.added" : "favorite.removed", receipt.count), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: self)
            self?.reload(keepPosition: true)
        }
    }

    func deleteMedia(_ items: [FeedItem]) {
        do { afterDelete(try Core.action(.trash, media: items.map(\.mediaId))) }
        catch { toast.show(error.localizedDescription) }
    }

    func deletePost(_ item: FeedItem) {
        do { afterDelete(try Core.action(.trash, posts: [item.postId])) }
        catch { toast.show(error.localizedDescription) }
    }

    private func afterDelete(_ receipt: Core.ActionReceipt) {
        guard receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        reload(keepPosition: true)
        toast.show(L("trash.moved", receipt.count), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self?.reload(keepPosition: true)
        }
    }

    func repair(_ item: FeedItem) {
        let overlay = BusyOverlay(title: L("common.redownloading"))
        overlay.show(in: view)
        Task.detached(priority: .userInitiated) {
            let r = Result { try Core.repair(item.mediaId) }
            await MainActor.run {
                overlay.dismiss {}
                switch r {
                case .success(.replaced): self.toast.show(L("repair.fixed"))
                case .success(.replacedNew): self.alert(L("repair.replacedNew.title"), L("repair.replacedNew.message"))
                case .success(.fromPeers): self.alert(L("repair.fromPeers.title"), L("repair.fromPeers.message"))
                case .failure(let e): self.alert(L("repair.failed"), e.localizedDescription)
                }
                MediaLoader.shared.forget(item)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.reload(keepPosition: true)
            }
        }
    }

    func alert(_ title: String, _ message: String? = nil) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.ok"), style: .default))
        present(a, animated: true)
    }
}
