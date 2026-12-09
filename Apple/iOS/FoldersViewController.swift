import UIKit

// MARK: - Folders page

/// The L("place.folders") tab, laid out like the Photos app's Collections: the folders as large covers in
/// a sideways-scrolling shelf (two rows once there are more than four), then one plain list: the
/// media types and the other collections (loose media, unreviewed, damaged, bin).
final class FoldersViewController: UIViewController, UICollectionViewDelegate {
    enum Section: Int { case folders, more, extras }
    enum More: String { case loose, album, favorites, unreviewed, reviewed, bad, trash }
    enum Item: Hashable {
        case folder(FolderOverview.Folder)
        case newFolder
        case empty
        case kind(MediaKind, Int)
        case more(More, String?)
    }

    /// L("grid.revealMedia"): the home shows 浏览 with this filter.
    var onShowInBrowse: ((FeedFilter) -> Void)?
    /// "在浏览中查看帖子" from a grid's long-press menu: the post of that media in 浏览.
    var onRevealPost: ((FeedItem) -> Void)?
    private var overview: FolderOverview?
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var observers: [NSObjectProtocol] = []
    private var kindPress: MascotPulse?
    private var loading = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("place.folders")
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .always
        let add = UIBarButtonItem(image: UIImage(systemName: "plus"), primaryAction: UIAction { [weak self] _ in self?.createFolder() })
        add.accessibilityLabel = L("common.newFolder")
        add.accessibilityIdentifier = "newFolder"
        navigationItem.rightBarButtonItem = add
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: makeLayout())
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.accessibilityIdentifier = "foldersPage"
        view.addSubview(collectionView)
        configureDataSource()
        let nc = NotificationCenter.default
        observers = [Notification.Name.libraryChanged, ActivityCenter.changed, LibraryPrefs.changed].map {
            nc.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        }
        reload()
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    // MARK: Layout

    /// A phone has L("search.kw.all.word") over the folders (Photos' "See All"); an iPad shows every
    /// folder in the row itself, scrolled sideways, with no page of its own.
    private var offersAllFolders: Bool { traitCollection.userInterfaceIdiom != .pad }

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] idx, env in
            guard let self, let section = self.dataSource?.sectionIdentifier(for: idx) else { return nil }
            let width = env.container.effectiveContentSize.width
            let side: CGFloat = width > 700 ? 28 : 20
            let header = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
                                                                     elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
            switch section {
            case .folders:
                let n = self.dataSource.snapshot().numberOfItems(inSection: .folders)
                // a little more than two covers per screen on a phone: the next one peeks in
                let w = width > 700 ? 190 : floor((width - side * 2 - 14) / 2.18)
                let rows = n > 4 ? 2 : 1
                let cellH = w
                if self.dataSource.snapshot().itemIdentifiers(inSection: .folders).last == .empty {
                    let hint = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)))
                    let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)), subitems: [hint])
                    let s = NSCollectionLayoutSection(group: group)
                    s.contentInsets = .init(top: 12, leading: side, bottom: 24, trailing: side)
                    return s
                }
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(cellH)))
                let group = NSCollectionLayoutGroup.vertical(layoutSize: .init(widthDimension: .absolute(w), heightDimension: .absolute(cellH * CGFloat(rows) + CGFloat(rows - 1) * 14)),
                                                             repeatingSubitem: item, count: rows)
                group.interItemSpacing = .fixed(14)
                let s = NSCollectionLayoutSection(group: group)
                s.orthogonalScrollingBehavior = .continuousGroupLeadingBoundary
                s.interGroupSpacing = 14
                let seeAll = n > 4 && self.offersAllFolders
                s.contentInsets = .init(top: seeAll ? 4 : 12, leading: side, bottom: 24, trailing: side)
                if seeAll { s.boundarySupplementaryItems = [header] }
                return s
            case .more:
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(0.5), heightDimension: .absolute(56)))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(56)), repeatingSubitem: item, count: 2)
                group.interItemSpacing = .fixed(4)
                let s = NSCollectionLayoutSection(group: group)
                s.interGroupSpacing = 4
                s.contentInsetsReference = .safeArea
                let hasExtras = self.dataSource.snapshot().sectionIdentifiers.contains(.extras)
                s.contentInsets = .init(top: 8, leading: side, bottom: hasExtras ? 12 : 24, trailing: side)
                s.boundarySupplementaryItems = [header]
                return s
            case .extras:
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(56)))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(56)), subitems: [item])
                let s = NSCollectionLayoutSection(group: group)
                s.interGroupSpacing = 4
                s.contentInsetsReference = .safeArea
                s.contentInsets = .init(top: 0, leading: side, bottom: 24, trailing: side)
                return s
            }
        }
    }

    private func configureDataSource() {
        let folderCell = UICollectionView.CellRegistration<FolderCoverCell, Item> { cell, _, item in
            switch item {
            case .folder(let f): cell.configure(f)
            case .newFolder: cell.configureNew()
            default: break
            }
        }
        let emptyCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { cell, _, _ in
            var c = UIListContentConfiguration.cell()
            c.text = L("folders.empty.hint")
            c.textProperties.font = .preferredFont(forTextStyle: .subheadline)
            c.textProperties.color = .secondaryLabel
            c.directionalLayoutMargins = .zero
            cell.contentConfiguration = c
            cell.backgroundConfiguration = .clear()
        }
        // photos, videos and other collections: two-column grouped tile grid
        let kindCell = UICollectionView.CellRegistration<CollectionTileCell, Item> { [weak self] cell, ip, item in
            guard case let .kind(k, _) = item else { return }
            let total = self?.dataSource.snapshot().numberOfItems(inSection: .more) ?? 1
            cell.configure(title: k == .video ? L("place.videos") : L("place.photos"),
                           symbol: k == .video ? "video" : "photo",
                           tint: .secondaryLabel,
                           index: ip.item, total: total)
            cell.accessibilityIdentifier = "kind-" + k.rawValue
        }
        let moreCell = UICollectionView.CellRegistration<CollectionTileCell, Item> { [weak self] cell, ip, item in
            guard case let .more(m, _) = item else { return }
            let (title, symbol) = Self.moreInfo(m)
            let section = self?.dataSource.sectionIdentifier(for: ip.section) ?? .more
            let fullWidth = section == .extras
            let total = self?.dataSource.snapshot().numberOfItems(inSection: section) ?? 1
            cell.configure(title: title, symbol: symbol, tint: m == .bad ? .systemRed : .secondaryLabel, index: ip.item, total: total, fullWidth: fullWidth)
            cell.accessibilityIdentifier = "more-" + m.rawValue
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { cv, ip, item in
            switch item {
            case .folder, .newFolder: cv.dequeueConfiguredReusableCell(using: folderCell, for: ip, item: item)
            case .empty: cv.dequeueConfiguredReusableCell(using: emptyCell, for: ip, item: item)
            case .kind: cv.dequeueConfiguredReusableCell(using: kindCell, for: ip, item: item)
            case .more: cv.dequeueConfiguredReusableCell(using: moreCell, for: ip, item: item)
            }
        }
        let header = UICollectionView.SupplementaryRegistration<FoldersSectionHeader>(elementKind: UICollectionView.elementKindSectionHeader) { [weak self] v, _, ip in
            guard let self, let s = self.dataSource.sectionIdentifier(for: ip.section) else { return }
            switch s {
            case .folders:
                let n = self.overview?.folders.count ?? 0
                v.configure(title: "", detail: nil, action: n > 4 && self.offersAllFolders ? L("search.kw.all.word") : nil) { [weak self] in self?.showAllFolders() }
            case .more: v.configure(title: L("grid.more"), detail: nil, action: nil, nil)
            case .extras: break
            }
            v.listInsets = s == .more
        }
        dataSource.supplementaryViewProvider = { cv, kind, ip in cv.dequeueConfiguredReusableSupplementary(using: header, for: ip) }
    }

    private static func moreInfo(_ m: More) -> (String, String) {
        switch m {
        case .loose: (L("place.loose"), "square.dashed")
        case .album: (L("place.album"), "photo.on.rectangle")
        case .favorites: (L("place.favorites"), "star.fill")
        case .unreviewed: (L("place.unreviewed"), "seal")
        case .reviewed: (L("place.reviewed"), "checkmark.seal")
        case .bad: (L("place.bad"), "exclamationmark.triangle")
        case .trash: (L("place.trash"), "trash")
        }
    }

    // MARK: Data

    func reload() {
        guard !loading else { return }
        loading = true
        Task.detached(priority: .userInitiated) {
            let o = Core.folderOverview()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loading = false
                self.apply(o)
            }
        }
    }

    private var lastApplied: [Item] = []

    private func apply(_ o: FolderOverview?) {
        let countChanged = o?.folders.count != overview?.folders.count
        overview = o
        var snap = NSDiffableDataSourceSnapshot<Section, Item>()
        let folders = o?.folders ?? []
        // no folders: no section for them (+ at the top makes one)
        if !folders.isEmpty {
            snap.appendSections([.folders])
            snap.appendItems(folders.map(Item.folder), toSection: .folders)
        }
        snap.appendSections([.more])
        appendKindsAndMore(&snap, o)
        // progress updates arrive every second: only touch the page when something changed
        guard snap.itemIdentifiers != lastApplied || countChanged else { return }
        lastApplied = snap.itemIdentifiers
        // the header shows the count (and L("search.kw.all.word")): refresh it when the number of folders changed
        if countChanged && dataSource.snapshot().sectionIdentifiers.contains(.folders) && snap.sectionIdentifiers.contains(.folders) { snap.reloadSections([.folders]) }
        finishApply(snap)
    }

    private func appendKindsAndMore(_ snap: inout NSDiffableDataSourceSnapshot<Section, Item>, _ o: FolderOverview?) {
        let stats = ActivityCenter.shared.stats
        let trashed = stats?.trashed ?? 0
        let more: [Item] = [
            .kind(.photo, o?.photos ?? 0),
            .kind(.video, o?.videos ?? 0),
            .more(.loose, nil),
            .more(.album, nil),
            .more(.favorites, nil),
            .more(.unreviewed, nil),
            .more(.reviewed, nil),
            .more(.trash, trashed > 0 ? "\(trashed)" : nil),
        ]
        snap.appendItems(more, toSection: .more)
        if LibraryPrefs.aboutExtras {
            snap.appendSections([.extras])
            snap.appendItems([.more(.bad, (stats?.bad ?? 0) > 0 ? "\(stats?.bad ?? 0)" : nil)], toSection: .extras)
        }
    }

    private func finishApply(_ snap: NSDiffableDataSourceSnapshot<Section, Item>) {
        dataSource.apply(snap, animatingDifferences: view.window != nil)
    }

    // MARK: Actions

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        cv.deselectItem(at: ip, animated: true)
        guard let item = dataSource.itemIdentifier(for: ip) else { return }
        switch item {
        case .folder(let f): open(MediaGridViewController(title: f.name, filter: FeedFilter(folder: f.name), folder: f.name))
        case .newFolder, .empty: createFolder()
        case .kind(let k, _):
            if Mascot.isOn, let cell = cv.cellForItem(at: ip) as? CollectionTileCell, let normal = UIImage(systemName: k == .video ? "video" : "photo") {
                kindPress?.cancel()
                kindPress = MascotPulse(k == .video ? "video" : "image", side: 24, normal: normal, show: { [weak cell, weak cv] image in
                    guard let cell, cv?.indexPath(for: cell) == ip else { return }
                    cell.setIcon(image)
                })
            }
            open(MediaGridViewController(title: k == .video ? L("place.videos") : L("place.photos"), filter: FeedFilter(kind: k)))
        case .more(let m, _):
            switch m {
            case .loose: open(MediaGridViewController(title: L("place.loose"), filter: FeedFilter(looseOnly: true)))
            case .album: open(MediaGridViewController(title: L("place.album"), filter: FeedFilter(albumOnly: true)))
            case .favorites: open(MediaGridViewController(title: L("place.favorites"), filter: FeedFilter(favoriteOnly: true)))
            case .reviewed: open(MediaGridViewController(title: L("place.reviewed"), filter: FeedFilter(review: .reviewed)))
            case .unreviewed: open(MediaGridViewController(title: L("place.unreviewed"), filter: FeedFilter(review: .unreviewed)))
            case .bad: open(MediaGridViewController(title: L("place.bad"), filter: FeedFilter(badOnly: true)))
            case .trash: open(MediaGridViewController(title: L("place.trash"), filter: FeedFilter(), bin: true))
            }
        }
    }

    private func open(_ vc: MediaGridViewController) {
        vc.onShowInBrowse = onShowInBrowse
        vc.onRevealPost = onRevealPost
        navigationController?.pushViewController(vc, animated: true)
    }

    private func showAllFolders() {
        let vc = AllFoldersViewController(folders: overview?.folders ?? [])
        vc.onOpen = { [weak self] f in self?.open(MediaGridViewController(title: f.name, filter: FeedFilter(folder: f.name), folder: f.name)) }
        navigationController?.pushViewController(vc, animated: true)
    }

    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, case .folder(let f)? = dataSource.itemIdentifier(for: ip) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in self?.folderMenu(f.name) })
    }

    func folderMenu(_ name: String) -> UIMenu {
        UIMenu(children: [
            UIAction(title: L("grid.revealMedia"), image: UIImage(systemName: "rectangle.stack")) { [weak self] _ in self?.onShowInBrowse?(FeedFilter(folder: name)) },
            UIAction(title: L("folder.exportZip"), image: UIImage(systemName: "doc.zipper")) { [weak self] _ in self?.exportFolderZip(name) },
            UIAction(title: L("folder.renameShort"), image: UIImage(systemName: "pencil")) { [weak self] _ in self?.renameFolder(name) { _ in self?.reload() } },
            UIMenu(options: .displayInline, children: [
                UIAction(title: L("folder.deleteEllipsis"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.confirmDeleteFolder(name) },
            ]),
        ])
    }

    private func createFolder() {
        let a = UIAlertController(title: L("common.newFolder"), message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = L("common.folderName"); $0.accessibilityIdentifier = "folderName" }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.create"), style: .default) { [weak self] _ in
            let n = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return }
            _ = try? Core.createFolder(n)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self?.reload()
        })
        present(a, animated: true)
    }
}

extension UIViewController {
    /// Renames a folder; a name that is already taken merges the two (asked first). `done` gets
    /// the new name.
    func renameFolder(_ name: String, done: ((String) -> Void)? = nil) {
        let a = UIAlertController(title: L("folder.rename.title"), message: nil, preferredStyle: .alert)
        a.addTextField { $0.text = name; $0.placeholder = L("common.folderName"); $0.clearButtonMode = .whileEditing }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.rename"), style: .default) { [weak self] _ in
            let new = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard !new.isEmpty, new != name else { return }
            let apply = {
                do { try Core.renameFolder(name, to: new); NotificationCenter.default.post(name: .libraryChanged, object: nil); done?(new) }
                catch {
                    let e = UIAlertController(title: L("common.couldNotRename"), message: error.localizedDescription, preferredStyle: .alert)
                    e.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                    self?.present(e, animated: true)
                }
            }
            if Core.folders().contains(where: { $0.name == new }) {
                let m = UIAlertController(title: L("folder.merge.title", new), message: L("folder.merge.message", new, name, name), preferredStyle: .alert)
                m.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
                m.addAction(UIAlertAction(title: L("folder.merge"), style: .default) { _ in apply() })
                self?.present(m, animated: true)
            } else { apply() }
        })
        present(a, animated: true)
    }

    /// Deletes a folder after a confirmation (its media stay in the library).
    func confirmDeleteFolder(_ name: String, done: (() -> Void)? = nil) {
        let a = UIAlertController(title: L("folder.delete.title", name), message: L("folder.delete.message"), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("folder.delete.confirm"), style: .destructive) { _ in
            try? Core.deleteFolder(name)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            done?()
        })
        present(a, animated: true)
    }

    /// Exports one folder's media as a plain zip (readable without this app) and offers to share it.
    func exportFolderZip(_ name: String) {
        let ids = Core.mediaIds(inFolder: name)
        exportAndShare(fileName: name.replacingOccurrences(of: "/", with: "_") + ".zip", ids: ids) { out in
            try Core.exportMedia(ids, options: ExportOptions(tags: false, folders: false, mediaOnly: true), to: out)
        }
    }

    /// Runs an export into a temporary file under a busy overlay, then offers the file for
    /// sharing; anything left out is said first, with each media's reason.
    /// Originals of `ids` that are on other devices (optimize storage) are fetched first, when the
    /// person agrees (cancel: no export); all of them, or nothing is exported. They are kept from
    /// being removed until the export is over.
    func exportAndShare(fileName: String, ids: [String], _ work: @escaping (URL) throws -> ExportReport) {
        let away = Core.originalsAway(ids)
        guard !away.isEmpty else { return runExport(fileName: fileName, ids: ids, work) }
        let a = UIAlertController(title: L("export.fetch.title"), message: L("export.fetch.message", away.count), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("export.fetch.continue"), style: .default) { [weak self] _ in
            guard let self else { return }
            ids.forEach { Core.mediaHold($0, held: true) }
            let release = { ids.forEach { Core.mediaHold($0, held: false) } }
            let hud = BusyOverlay(title: L("offload.fetching"))
            let stop = StopFlag()
            hud.onCancel = { stop.set() }
            hud.show(in: self.view.window ?? self.view)
            Task.detached(priority: .userInitiated) {
                let failed = OffloadSupport.fetchAll(away, progress: { done, total in
                    DispatchQueue.main.async { hud.detail = L("export.fetch.progress", done, total) }
                }, cancelled: { stop.isSet })
                await MainActor.run {
                    hud.dismiss { [weak self] in
                        NotificationCenter.default.post(name: .libraryChanged, object: nil)
                        guard let self, let failed else { return release() }
                        if failed > 0 {
                            release()
                            let e = UIAlertController(title: L("export.failed"), message: L("export.fetch.failed", failed), preferredStyle: .alert)
                            e.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                            return self.present(e, animated: true)
                        }
                        self.runExport(fileName: fileName, ids: ids, work, then: release)
                    }
                }
            }
        })
        present(a, animated: true)
    }

    private func runExport(fileName: String, ids: [String], _ work: @escaping (URL) throws -> ExportReport, then: @escaping () -> Void = {}) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(fileName)
        let hud = BusyOverlay(title: L("export.runningShort"))
        hud.onCancel = { Core.cancelExport() }
        let host: UIView = view.window ?? view
        hud.show(in: host)
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                if let p = Core.exportStatus(), p.total > 0 { hud.detail = L("export.progress", p.done, p.total) }
            }
        }
        Task.detached(priority: .userInitiated) {
            let r = Result { try work(out) }
            await MainActor.run {
                then()
                timer.invalidate()
                hud.dismiss { [weak self] in
                    guard let self else { return }
                    switch r {
                    case .success(let rep):
                        let share = {
                            let sheet = UIActivityViewController(activityItems: [out], applicationActivities: nil)
                            sheet.popoverPresentationController?.sourceView = self.view
                            sheet.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
                            sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: dir) }
                            self.present(sheet, animated: true)
                        }
                        guard !rep.skippedText.isEmpty else { return share() }
                        let a = UIAlertController(title: L("export.doneSome", rep.media), message: rep.skippedText, preferredStyle: .alert)
                        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel) { _ in try? FileManager.default.removeItem(at: dir) })
                        a.addAction(UIAlertAction(title: L("export.shareAnyway"), style: .default) { _ in share() })
                        self.present(a, animated: true)
                    case .failure(let e):
                        try? FileManager.default.removeItem(at: dir)
                        let a = UIAlertController(title: L("export.failed"), message: e.localizedDescription, preferredStyle: .alert)
                        a.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                        self.present(a, animated: true)
                    }
                }
            }
        }
    }
}

/// Section title in the Photos style: bold title, a count, and an optional L("search.kw.all.word") button.
final class FoldersSectionHeader: UICollectionReusableView {
    private let title = UILabel()
    private let detail = UILabel()
    private let button = UIButton(type: .system)
    private var action: (() -> Void)?
    private var leading: NSLayoutConstraint!
    /// The list section is inset by the list itself: its title lines up with the rows' text.
    var listInsets = false { didSet { leading.constant = listInsets ? 4 : 0 } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold))
        title.adjustsFontForContentSizeCategory = true
        detail.font = .preferredFont(forTextStyle: .body)
        detail.textColor = .secondaryLabel
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(systemName: "chevron.forward")
        cfg.imagePlacement = .trailing
        cfg.imagePadding = 4
        cfg.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
        cfg.contentInsets = .init(top: 4, leading: 8, bottom: 4, trailing: 0)
        button.configuration = cfg
        button.addAction(UIAction { [weak self] _ in self?.action?() }, for: .touchUpInside)
        button.accessibilityIdentifier = "allFolders"
        let st = UIStackView(arrangedSubviews: [title, detail, UIView(), button])
        st.spacing = 8
        st.alignment = .firstBaseline
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        leading = st.leadingAnchor.constraint(equalTo: leadingAnchor)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: topAnchor, constant: 6), st.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            leading, st.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title t: String, detail d: String?, action a: String?, _ act: (() -> Void)?) {
        title.text = t
        detail.text = d
        detail.isHidden = d == nil
        button.configuration?.title = a
        button.isHidden = a == nil
        action = act
        accessibilityElements = [title, button]
    }
}

/// A folder as a large rounded cover with its name overlaid at the bottom-left (or the L("common.newFolder") tile).
final class FolderCoverCell: UICollectionViewCell {
    private let cover = UIImageView()
    private let scrim = CAGradientLayer()
    private let placeholder = UIImageView()
    private let videoBadge = UIImageView(image: UIImage(systemName: "play.fill"))
    private let name = UILabel()
    private let dashed = CAShapeLayer()
    private var token: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 14
        cover.layer.cornerCurve = .continuous
        cover.backgroundColor = .tertiarySystemFill
        scrim.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.55).cgColor]
        cover.layer.addSublayer(scrim)
        placeholder.contentMode = .center
        placeholder.preferredSymbolConfiguration = .init(pointSize: 34, weight: .regular)
        placeholder.tintColor = .tertiaryLabel
        videoBadge.tintColor = .white
        videoBadge.preferredSymbolConfiguration = .init(pointSize: 12, weight: .bold)
        videoBadge.layer.shadowOpacity = 0.4
        videoBadge.layer.shadowRadius = 2
        videoBadge.layer.shadowOffset = .zero
        name.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        name.adjustsFontForContentSizeCategory = true
        name.numberOfLines = 1
        name.lineBreakMode = .byTruncatingTail
        dashed.fillColor = nil
        dashed.strokeColor = UIColor.tertiaryLabel.cgColor
        dashed.lineDashPattern = [6, 4]
        dashed.lineWidth = 1.5
        cover.layer.addSublayer(dashed)
        for v in [cover, placeholder, videoBadge, name] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: contentView.topAnchor),
            cover.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), cover.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            cover.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: cover.centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: cover.centerYAnchor, constant: -8),
            videoBadge.trailingAnchor.constraint(equalTo: cover.trailingAnchor, constant: -8), videoBadge.topAnchor.constraint(equalTo: cover.topAnchor, constant: 8),
            name.leadingAnchor.constraint(equalTo: cover.leadingAnchor, constant: 10),
            name.trailingAnchor.constraint(lessThanOrEqualTo: cover.trailingAnchor, constant: -10),
            name.bottomAnchor.constraint(equalTo: cover.bottomAnchor, constant: -10),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        dashed.frame = cover.bounds
        dashed.path = UIBezierPath(roundedRect: cover.bounds.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 14).cgPath
        let h = min(cover.bounds.height * 0.42, 60)
        scrim.frame = CGRect(x: 0, y: cover.bounds.height - h, width: cover.bounds.width, height: h)
    }

    private var imageRequest: MediaLoader.Token?

    override func prepareForReuse() {
        super.prepareForReuse()
        MediaLoader.shared.cancel(imageRequest); imageRequest = nil
        token = nil
        cover.image = nil
    }

    private func setNameStyle(hasPhoto: Bool) {
        scrim.isHidden = !hasPhoto
        name.textColor = hasPhoto ? .white : .label
        name.layer.shadowOpacity = hasPhoto ? 0.45 : 0
        name.layer.shadowRadius = hasPhoto ? 2.5 : 0
        name.layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    func configure(_ f: FolderOverview.Folder) {
        MediaLoader.shared.cancel(imageRequest); imageRequest = nil
        name.text = f.name
        dashed.isHidden = true
        placeholder.image = UIImage(systemName: "folder")
        placeholder.isHidden = false
        videoBadge.isHidden = true
        cover.backgroundColor = .tertiarySystemFill
        setNameStyle(hasPhoto: false)
        accessibilityLabel = f.name
        accessibilityIdentifier = "folder-" + f.name
        let resolved: (path: String, isVideo: Bool)?
        if let path = f.coverPath, FileManager.default.fileExists(atPath: path) {
            resolved = (path, f.coverVideo)
        } else if let id = f.coverId, let vp = Core.mediaViewPath(id) {
            resolved = (vp.path, vp.original && f.coverVideo)
        } else {
            resolved = nil
        }
        token = resolved?.path
        guard let src = resolved else { return }
        let px = max(bounds.width, 180) * traitCollection.displayScale
        imageRequest = MediaLoader.shared.load(path: src.path, isVideo: src.isVideo, maxPixel: px) { [weak self] img in
            guard let self, self.token == src.path, let img else { return }
            self.cover.image = img
            self.placeholder.isHidden = true
            self.videoBadge.isHidden = !f.coverVideo
            self.setNameStyle(hasPhoto: true)
        }
    }

    func configureNew() {
        MediaLoader.shared.cancel(imageRequest); imageRequest = nil
        token = nil
        cover.image = nil
        cover.backgroundColor = .clear
        dashed.isHidden = false
        placeholder.image = UIImage(systemName: "plus")
        placeholder.isHidden = false
        videoBadge.isHidden = true
        name.text = L("common.newFolder")
        setNameStyle(hasPhoto: false)
        accessibilityLabel = L("common.newFolder")
        accessibilityIdentifier = "newFolderTile"
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let d = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: d, size: pointSize)
    }
}

/// Rounded tile background that updates its corner mask from its own laid-out bounds.
private final class TileBackgroundView: UIView {
    private let maskLayer = CAShapeLayer()
    var radii: (tl: CGFloat, tr: CGFloat, bl: CGFloat, br: CGFloat) = (8, 8, 8, 8) {
        didSet { updateMask() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.mask = maskLayer
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateMask()
    }

    private func updateMask() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        maskLayer.frame = bounds
        maskLayer.path = Self.roundedPath(bounds, tl: radii.tl, tr: radii.tr, bl: radii.bl, br: radii.br).cgPath
    }

    private static func roundedPath(_ r: CGRect, tl: CGFloat, tr: CGFloat, bl: CGFloat, br: CGFloat) -> UIBezierPath {
        let cap = min(r.width, r.height) / 2
        let tl = min(tl, cap), tr = min(tr, cap), bl = min(bl, cap), br = min(br, cap)
        let p = UIBezierPath()
        p.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        p.addArc(withCenter: CGPoint(x: r.maxX - tr, y: r.minY + tr), radius: tr, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        p.addArc(withCenter: CGPoint(x: r.maxX - br, y: r.maxY - br), radius: br, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        p.addArc(withCenter: CGPoint(x: r.minX + bl, y: r.maxY - bl), radius: bl, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        p.addArc(withCenter: CGPoint(x: r.minX + tl, y: r.minY + tl), radius: tl, startAngle: .pi, endAngle: 3 * .pi / 2, clockwise: true)
        p.close()
        return p
    }
}

/// Two-column rounded tile for media types and other collections (outer corners larger, inner corners tight).
final class CollectionTileCell: UICollectionViewCell {
    private let bg = TileBackgroundView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        bg.backgroundColor = .secondarySystemGroupedBackground
        bg.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bg)
        iconView.contentMode = .scaleAspectFit
        iconView.preferredSymbolConfiguration = .init(pointSize: 19, weight: .regular)
        titleLabel.font = .systemFont(ofSize: 15.5, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        for v in [iconView, titleLabel] { v.translatesAutoresizingMaskIntoConstraints = false; bg.addSubview(v) }
        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: contentView.topAnchor),
            bg.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bg.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16),
            iconView.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: bg.trailingAnchor, constant: -12),
            titleLabel.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.14) {
                self.bg.backgroundColor = self.isHighlighted ? .tertiarySystemFill : .secondarySystemGroupedBackground
            }
        }
    }

    func setIcon(_ image: UIImage?) { iconView.image = image }

    func configure(title: String, symbol: String, tint: UIColor, index: Int, total: Int, fullWidth: Bool = false) {
        titleLabel.text = title
        iconView.image = UIImage(systemName: symbol)
        iconView.tintColor = tint
        accessibilityLabel = title
        let big: CGFloat = 20, small: CGFloat = 6
        if fullWidth {
            bg.radii = (tl: big, tr: big, bl: big, br: big)
            return
        }
        let row = index / 2, col = index % 2
        let lastRow = max(0, (total - 1) / 2)
        let isTop = row == 0
        let isBottom = row == lastRow
        let isLeft = col == 0
        let isRight = col == 1 || index == total - 1
        bg.radii = (
            tl: isTop && isLeft ? big : small,
            tr: isTop && isRight ? big : small,
            bl: isBottom && isLeft ? big : small,
            br: isBottom && isRight ? big : small
        )
    }
}

/// L("search.kw.all.word"): every folder in a two-column grid (Photos' "See All" for albums).
final class AllFoldersViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    var onOpen: ((FolderOverview.Folder) -> Void)?
    private var folders: [FolderOverview.Folder]
    private var collectionView: UICollectionView!

    init(folders: [FolderOverview.Folder]) { self.folders = folders; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("folders.all")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        let layout = UICollectionViewCompositionalLayout { _, env in
            let width = env.container.effectiveContentSize.width
            let columns = max(2, Int(width / 220))
            let side: CGFloat = 20, gap: CGFloat = 16
            let w = floor((width - side * 2 - gap * CGFloat(columns - 1)) / CGFloat(columns))
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(w), heightDimension: .absolute(w)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(w)), repeatingSubitem: item, count: columns)
            group.interItemSpacing = .fixed(gap)
            let s = NSCollectionLayoutSection(group: group)
            s.interGroupSpacing = 18
            s.contentInsets = .init(top: 12, leading: side, bottom: 24, trailing: side)
            return s
        }
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(FolderCoverCell.self, forCellWithReuseIdentifier: "f")
        view.addSubview(collectionView)
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { folders.count }
    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: "f", for: ip) as! FolderCoverCell
        c.configure(folders[ip.item])
        return c
    }
    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) { onOpen?(folders[ip.item]) }
}
