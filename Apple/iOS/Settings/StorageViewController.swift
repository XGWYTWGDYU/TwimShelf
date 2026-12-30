import SwiftUI
import UIKit

/// 设置 → 存储空间: the shared page. Its heading says what it is, so the bar stays empty. A part
/// opens its own page (pushed, as the system's Storage page opens an app's).
final class StorageViewController: UIHostingController<AnyView> {
    init() {
        super.init(rootView: AnyView(EmptyView()))
        title = L("storage.title")
        rootView = AnyView(
            ScrollView {
                StorageUsageView(links: links)
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            // one colour for the whole page, whatever the content's height: the grouped gray of the
            // other settings pages, the sections white on it
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        )
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
    }

    private var links: StorageLinks {
        StorageLinks(
            models: { [weak self] in self?.navigationController?.pushViewController(ModelsViewController(), animated: true) },
            optimizeStorage: { [weak self] in self?.navigationController?.pushViewController(OptimizeStorageViewController(), animated: true) },
            importRecords: { [weak self] in self?.navigationController?.pushViewController(ImportHistoryViewController(), animated: true) },
            openPart: { [weak self] key in self?.openPart(key) },
            wipe: { [weak self] in
                (self?.navigationController?.viewControllers.first { $0 is SettingsViewController } as? SettingsViewController)?.confirmWipe()
            })
    }

    private func openPart(_ key: String) {
        // the part's page leads on from its own place in the stack
        let page = UIHostingController(rootView: AnyView(EmptyView()))
        page.rootView = AnyView(StoragePartView(key: key, links: StorageLinks(
            models: { [weak page] in page?.navigationController?.pushViewController(ModelsViewController(), animated: true) },
            optimizeStorage: { [weak page] in page?.navigationController?.pushViewController(OptimizeStorageViewController(), animated: true) },
            importRecords: { [weak page] in page?.navigationController?.pushViewController(ImportHistoryViewController(), animated: true) })))
        page.title = StorageReport.title(key)
        page.navigationItem.largeTitleDisplayMode = .never
        page.view.backgroundColor = .systemGroupedBackground
        navigationController?.pushViewController(page, animated: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
