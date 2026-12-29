import SwiftUI

/// 诊断报告: what an export of the diagnostics holds, file by file, the problem log, and the export.
final class ReportViewController: FormViewController {
    private var files: [DiagnosticFile] = []
    private var failure: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("diag.report")
        navigationItem.largeTitleDisplayMode = .never
        build()
        Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { Result { try Diagnostics.preview() } }.value
            guard let self else { return }
            switch read {
            case .success(let f): files = f
            case .failure(let e): failure = e.localizedDescription
            }
            build()
        }
    }

    private func build() {
        let rows: [Row] = files.map { f in
            .navigation(f.name, detail: f.bytes.formatted(.byteCount(style: .file)), id: "f:\(f.name)") { [weak self] in
                self?.navigationController?.pushViewController(UIHostingController(rootView: DiagnosticFileText(file: f)), animated: true)
            }
        }
        sections = [
            Section(id: "files", footer: Diagnostics.contents,
                    rows: rows.isEmpty ? [.value(failure ?? L("settings.diagnostics.collecting"), nil, id: "v:reading")] : rows),
            Section(id: "log", rows: [
                .navigation(L("common.problemLog"), detail: L("common.items", AppLog.problemCount), id: "n:problems") { [weak self] in
                    self?.navigationController?.pushViewController(ProblemsViewController(), animated: true)
                },
            ]),
            Section(id: "export", rows: [
                .button(L("settings.exportDiagnostics"), id: "b:diag") { [weak self] in
                    if let self { SettingsViewController.shareDiagnostics(from: self) }
                },
            ]),
        ]
        reloadForm(animated: false)
    }
}
