import UIKit
import SwiftUI

private func sourceDisplayName(_ path: String?) -> String {
    guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return L("import.source.unknown")
    }
    let parts = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" })
    return parts.last.map(String.init) ?? raw
}

/// One import report: every file or folder that was not imported as a normal new media, with its
/// path inside the source, the reason, and what it matches. The files can be exported unchanged.
final class ImportReportViewController: FormViewController {
    private let report: ImportReport
    private let file: String
    private let date: Date?

    init(report: ImportReport, file: String, date: Date? = nil) {
        self.report = report
        self.file = file
        self.date = date
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("import.details")
        navigationItem.largeTitleDisplayMode = .never

        let issues = report.issues ?? []
        let addedPosts = max(0, report.posts - (report.mergedPosts ?? 0) - (report.postsWithoutMedia ?? 0))
        let addedMedia = report.newMedia ?? report.media
        let readCount = (report.entries ?? 0) > 0 ? (report.entries ?? 0) : (addedMedia + issues.count)
        let incomplete = report.incomplete?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasIncomplete = !(incomplete ?? "").isEmpty

        var summaryRows: [Row] = [
            .custom("summary-card", makeSummaryCard(readCount: readCount, addedMedia: addedMedia, issuesCount: issues.count)),
        ]
        if let incomplete, !incomplete.isEmpty {
            summaryRows.append(.custom("incomplete", makeStatusRow(
                symbol: "exclamationmark.triangle.fill",
                tint: .systemOrange,
                title: incomplete,
                subtitle: nil
            )))
        }
        if issues.isEmpty && !hasIncomplete {
            summaryRows.append(.custom("all-ok", makeStatusRow(
                symbol: "checkmark.circle.fill",
                tint: .systemGreen,
                title: L("import.summary.allOK").trimmingCharacters(in: .whitespacesAndNewlines),
                subtitle: L("import.summary.okDetail", addedPosts, addedMedia)
            )))
        }

        let sourceFooter: String? = report.source.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : L("import.source") + sourceDisplayName(trimmed)
        }
        var s: [Section] = [Section(id: "summary", footer: sourceFooter, rows: summaryRows)]

        var detailRows: [Row] = []
        if let folder = report.folder, !folder.isEmpty {
            detailRows.append(.value(L("import.summary.folderRow"), "\(folder) (+\(report.folderAdded ?? 0))"))
        }
        if let toBin = report.toBin, toBin > 0 {
            detailRows.append(.value(L("import.summary.toBinRow"), "\(toBin)"))
        }
        if let renames = report.renamesRestored, renames > 0 {
            detailRows.append(.value(L("import.summary.renamesRow"), "\(renames)"))
        }
        if let folders = report.foldersRestored, folders > 0 {
            detailRows.append(.value(L("import.summary.foldersRow"), "\(folders)"))
        }
        if !detailRows.isEmpty {
            s.append(Section(id: "details", header: L("import.summary.detailsHeader"), rows: detailRows))
        }

        // (the duplicates are in the library: they are shown, not exported)
        if issues.contains(where: \.isExported) {
            s.append(Section(id: "export", rows: [
                .button(L("import.export"), icon: .init("square.and.arrow.up", .systemBlue)) { [weak self] in self?.export() },
            ]))
        }

        for g in report.grouped {
            var rows: [Row] = []
            // the library's copies of the duplicates, on a page of their own (records from before
            // duplicates named their media have only the list)
            if g.category == "duplicate", g.items.contains(where: { $0.mediaId != nil }) {
                rows.append(.navigation(L("import.dups.view"), icon: .init("square.on.square", .systemBlue), id: "n:duplicates") { [weak self] in self?.showDuplicates() })
            }
            rows += g.items.enumerated().map { i, it -> Row in
                let l = UILabel()
                l.numberOfLines = 0
                let a = NSMutableAttributedString(string: it.path + "\n", attributes: [.font: UIFont.preferredFont(forTextStyle: .footnote).withTraits(.traitBold)])
                a.append(NSAttributedString(string: it.reason, attributes: [.font: UIFont.preferredFont(forTextStyle: .footnote), .foregroundColor: UIColor.secondaryLabel]))
                if let same = it.sameAs { a.append(NSAttributedString(string: L("import.matches") + same, attributes: [.font: UIFont.preferredFont(forTextStyle: .footnote), .foregroundColor: UIColor.secondaryLabel])) }
                l.attributedText = a
                return .custom("\(g.category)-\(i)", l)
            }
            s.append(Section(id: g.category, header: L("format.nameDetail", ImportIssue.title(g.category), g.items.count), rows: rows))
        }

        s.append(Section(id: "delete", footer: L("import.delete.footer"), rows: [
            .button(L("import.delete"), icon: .init("trash", .systemRed), destructive: true, id: "b:deleteReport") { [weak self] in
                guard let self else { return }
                self.confirmDeleteImportReports([self.file], what: L("mac.importHistory.this")) { [weak self] in self?.navigationController?.popViewController(animated: true) }
            },
        ]))

        sections = s
        reloadForm(animated: false)
    }

    private func makeSummaryCard(readCount: Int, addedMedia: Int, issuesCount: Int) -> UIView {
        let titleLabel = UILabel()
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.text = sourceDisplayName(report.source)

        let stack = UIStackView(arrangedSubviews: [titleLabel])
        stack.axis = .vertical
        stack.spacing = 4

        if let date {
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .short
            let dateLabel = UILabel()
            dateLabel.font = .preferredFont(forTextStyle: .footnote)
            dateLabel.textColor = .secondaryLabel
            dateLabel.text = df.string(from: date)
            stack.addArrangedSubview(dateLabel)
        }

        let metrics = UIStackView(arrangedSubviews: [
            makeMetricTile(value: "\(readCount)", label: L("import.summary.readCount"), color: .label),
            makeMetricTile(value: "+\(addedMedia)", label: L("import.summary.addedMedia"), color: .systemBlue),
            makeMetricTile(value: "\(issuesCount)", label: L("import.summary.issuesLabel"), color: issuesCount == 0 ? .systemGreen : .systemOrange),
        ])
        metrics.axis = .horizontal
        metrics.distribution = .fillEqually
        metrics.spacing = 8

        let root = UIStackView(arrangedSubviews: [stack, metrics])
        root.axis = .vertical
        root.spacing = 12
        return root
    }

    private func makeMetricTile(value: String, label: String, color: UIColor) -> UIView {
        let val = UILabel()
        val.font = .monospacedDigitSystemFont(ofSize: 17, weight: .bold)
        val.textColor = color
        val.textAlignment = .center
        val.text = value

        let cap = UILabel()
        cap.font = .preferredFont(forTextStyle: .caption2)
        cap.textColor = .secondaryLabel
        cap.textAlignment = .center
        cap.text = label

        let v = UIStackView(arrangedSubviews: [val, cap])
        v.axis = .vertical
        v.spacing = 2
        v.isLayoutMarginsRelativeArrangement = true
        v.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 6, bottom: 8, trailing: 6)
        v.backgroundColor = .tertiarySystemFill
        v.layer.cornerRadius = 10
        v.layer.cornerCurve = .continuous
        return v
    }

    private func makeStatusRow(symbol: String, tint: UIColor, title: String, subtitle: String?) -> UIView {
        let icon = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)))
        icon.tintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let t = UILabel()
        t.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        t.numberOfLines = 0
        t.text = title

        let textStack = UIStackView(arrangedSubviews: [t])
        textStack.axis = .vertical
        textStack.spacing = 2
        if let subtitle, !subtitle.isEmpty {
            let s = UILabel()
            s.font = .preferredFont(forTextStyle: .footnote)
            s.textColor = .secondaryLabel
            s.numberOfLines = 0
            s.text = subtitle
            textStack.addArrangedSubview(s)
        }

        let row = UIStackView(arrangedSubviews: [icon, textStack])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        return row
    }

    private func showDuplicates() {
        let vc = UIHostingController(rootView: ImportDuplicatesView(duplicates: Core.importDuplicates(file)))
        vc.title = ImportIssue.title("duplicate")
        vc.navigationItem.largeTitleDisplayMode = .never
        navigationController?.pushViewController(vc, animated: true)
    }

    private func export() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("import-issues", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(L("import.problemsZip"))
        runBusy(L("export.runningShort"), { try Core.exportImportIssues(report: self.file, to: out) }) { [weak self] _ in
            guard let self else { return }
            let share = UIActivityViewController(activityItems: [out], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = self.view
            share.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: 120, width: 1, height: 1)
            share.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: dir) }
            self.present(share, animated: true)
        }
    }
}

/// Saved import reports, newest first.
final class ImportHistoryViewController: FormViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("common.importRecords")
        navigationItem.largeTitleDisplayMode = .never
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        build()
    }

    private func build() {
        let f = DateFormatter(); f.dateFormat = L("date.monthDayTime")
        let list = Core.importReports()
        sections = [Section(id: "list", footer: L("import.history.footer"), rows: list.isEmpty ? [.value(L("import.history.none"), nil)] : list.map { r in
            .navigation(f.string(from: r.date) + " · " + sourceDisplayName(r.source), detail: r.issues == 0 ? L("mac.importHistory.ok") : L("import.issuesCount", r.issues),
                        icon: .init(r.issues == 0 ? "checkmark.circle" : "exclamationmark.circle", r.issues == 0 ? .systemGreen : .systemOrange), id: "r:" + r.file) { [weak self] in
                guard let rep = try? Core.importReport(r.file) else { return }
                self?.navigationController?.pushViewController(ImportReportViewController(report: rep, file: r.file, date: r.date), animated: true)
            }
        })]
        if !list.isEmpty {
            sections.append(Section(id: "deleteAll", rows: [
                .button(L("import.deleteAll"), icon: .init("trash", .systemRed), destructive: true, id: "b:deleteAllReports") { [weak self] in
                    self?.confirmDeleteImportReports(list.map(\.file), what: L("mac.importHistory.all", list.count)) { self?.build() }
                },
            ]))
        }
        reloadForm(animated: false)
    }
}

extension UIViewController {
    /// Deletes import records after a confirmation; the app's own copies of their sources go too.
    func confirmDeleteImportReports(_ files: [String], what: String, done: @escaping () -> Void) {
        let a = UIAlertController(title: L("mac.importHistory.deleteTitle", what), message: L("import.deleteAll.message"), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.delete"), style: .destructive) { [weak self] _ in
            do {
                let r = try Core.deleteImportReports(files, owned: ShareInbox.ownedRoots)
                let msg = r.sources > 0 ? L("import.deleted.sources", r.sources, ActivityCenter.bytes(r.bytes)) : L("import.deleted.freed", ActivityCenter.bytes(r.bytes))
                let ok = UIAlertController(title: L("mac.importHistory.deleted", r.reports), message: msg, preferredStyle: .alert)
                ok.addAction(UIAlertAction(title: L("common.ok"), style: .default) { _ in done() })
                self?.present(ok, animated: true)
            } catch {
                let e = UIAlertController(title: L("mac.deleteFailed"), message: error.localizedDescription, preferredStyle: .alert)
                e.addAction(UIAlertAction(title: L("common.ok"), style: .cancel))
                self?.present(e, animated: true)
            }
        })
        present(a, animated: true)
    }
}

extension UIFont {
    func withTraits(_ t: UIFontDescriptor.SymbolicTraits) -> UIFont {
        fontDescriptor.withSymbolicTraits(t).map { UIFont(descriptor: $0, size: pointSize) } ?? self
    }
}

extension UIViewController {
    /// Import finished: summary, with the details one tap away when something needs attention.
    func showImportResult(_ r: ImportReport, extra: String = "") {
        let a = UIAlertController(title: L("import.done"), message: r.summary + extra, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.ok"), style: .cancel))
        if let f = r.reportFile, !(r.issues ?? []).isEmpty {
            a.addAction(UIAlertAction(title: L("import.viewDetails"), style: .default) { [weak self] _ in
                let vc = ImportReportViewController(report: r, file: f)
                if let nav = (self as? UINavigationController) ?? self?.navigationController { nav.pushViewController(vc, animated: true) }
                else { self?.present(UINavigationController(rootViewController: vc), animated: true) }
            })
        }
        present(a, animated: true)
    }
}
