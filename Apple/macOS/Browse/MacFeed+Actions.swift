import AppKit

/// Filters, favorites, deletion and repair.
extension MacFeedViewController {
    func setFavorite(_ on: Bool, for item: FeedItem) {
        guard let receipt = try? Core.action(on ? .favorite : .unfavorite, media: [item.mediaId]), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        reload(keepPosition: true)
        toast.show(L(on ? "favorite.added" : "favorite.removed", receipt.count), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self?.reload(keepPosition: true)
        }
    }

    func toggleRecentOnly() {
        guard query.recent else { var f = FeedFilter(); f.recentOnly = true; return search(f) }
        onSearchKeys?(currentKeys().filter { $0 != SearchKeyword.recent }, true)
    }

    func toggleFavoriteOnly() {
        guard query.favorite else { var f = FeedFilter(); f.favoriteOnly = true; return search(f) }
        onSearchKeys?(currentKeys().filter { $0 != SearchKeyword.favorite }, true)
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
        toast.show(L("common.redownloading"))
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Core.repair(item.mediaId) }
            DispatchQueue.main.async {
                switch r {
                case .success(.replaced): self.toast.show(L("repair.fixed"))
                case .success(.replacedNew): macAlert(self.view.window, L("repair.replacedNew.title"), L("repair.replacedNew.message"))
                case .success(.fromPeers): macAlert(self.view.window, L("repair.fromPeers.title"), L("repair.fromPeers.message"))
                case .failure(let e): self.toast.hide(); macAlert(self.view.window, L("repair.failed"), e.localizedDescription)
                }
                MacMediaLoader.shared.forget()
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.reload(keepPosition: true)
            }
        }
    }
}
