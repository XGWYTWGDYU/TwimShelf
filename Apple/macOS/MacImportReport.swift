import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func macSourceDisplayName(_ path: String?) -> String {
    guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return L("import.source.unknown")
    }
    let parts = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" })
    return parts.last.map(String.init) ?? raw
}

/// Native SwiftUI settings subpage for one import report: unified summary card (equal-height
/// metrics), plain secondary metadata lines, category filter + search, sortable full-list table
/// (no 500-item truncation), duplicates subpage navigation, and unchanged ZIP export.
struct ImportReportPageView: View {
    let file: String
    let date: Date?

    @EnvironmentObject private var env: PaneEnv
    @State private var report: ImportReport?
    @State private var sortKey: SortKey = .category
    @State private var sortAsc: Bool = true

    private enum SortKey { case category, path, reason, match }

    var body: some View {
        SettingsCanvas {
            if let report {
                content(report)
            } else {
                Card(spacing: 12) {
                    Text(L("import.history.none"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            if report == nil {
                report = try? Core.importReport(file)
            }
        }
    }

    @ViewBuilder
    private func content(_ report: ImportReport) -> some View {
        let issues = report.issues ?? []
        let addedPosts = max(0, report.posts - (report.mergedPosts ?? 0) - (report.postsWithoutMedia ?? 0))
        let addedMedia = report.newMedia ?? report.media
        let readCount = (report.entries ?? 0) > 0 ? (report.entries ?? 0) : (addedMedia + issues.count)
        let incomplete = report.incomplete?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasIncomplete = !incomplete.isEmpty
        let allOk = issues.isEmpty && !hasIncomplete
        let sourceName = macSourceDisplayName(report.source)
        let dateText: String? = date.map {
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
            return df.string(from: $0)
        }
        let metaLines = buildMetaLines(report)

        Card(spacing: 14) {
            // the record's name and time: the outcome is said once, in the row at the bottom (a
            // symbol here as well read as a second tick)
            VStack(alignment: .leading, spacing: 2) {
                Text(sourceName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(report.source ?? sourceName)
                if let dateText {
                    Text(dateText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // equal-height metrics, in the text colour (colour said nothing the numbers did not)
            HStack(spacing: 10) {
                metricTile(label: L("import.summary.readCount"), value: "\(readCount)")
                metricTile(label: L("import.summary.addedMedia"), value: "+\(addedMedia)")
                metricTile(label: L("import.summary.issuesLabel"), value: "\(issues.count)")
            }
            .fixedSize(horizontal: false, vertical: true)

            if !metaLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(metaLines, id: \.self) { line in
                        Text(line)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if hasIncomplete {
                Label(incomplete, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if allOk {
                RowDivider()
                CardRow(symbol: "checkmark.circle", title: L("import.summary.allOK").trimmingCharacters(in: .whitespacesAndNewlines),
                        detail: L("import.summary.okDetail", addedPosts, addedMedia)) { EmptyView() }
            }
        }

        if !issues.isEmpty {
            let rows = sorted(report)
            let hasDuplicates = issues.contains { $0.category == "duplicate" && $0.mediaId != nil }
            let hasExportable = issues.contains(where: \.isExported)

            VStack(alignment: .leading, spacing: 10) {
                // (no category filter or search: the table sorts by any column, and the list is
                // short enough to read)
                if hasDuplicates || hasExportable {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if hasDuplicates {
                            Button(L("import.dups.view")) {
                                env.open(ImportIssue.title("duplicate"), MacSettingsPages.importDuplicates(file: file))
                            }
                        }
                        if hasExportable {
                            Button(L("import.export")) { exportFiles() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }

                Card(spacing: 0) {
                    HStack(spacing: 12) {
                        sortHeader(L("import.col.category"), key: .category, width: 130)
                        sortHeader(L("import.col.path"), key: .path, width: nil)
                        sortHeader(L("import.col.reason"), key: .reason, width: nil)
                        sortHeader(L("import.col.match"), key: .match, width: 150)
                    }
                    .padding(.bottom, 8)

                    RowDivider()

                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { idx, issue in
                            if idx > 0 { RowDivider() }
                            HStack(alignment: .top, spacing: 12) {
                                Text(ImportIssue.title(issue.category))
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(width: 130, alignment: .leading)
                                    .textSelection(.enabled)
                                Text(issue.path)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                Text(issue.reason)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                Text(issue.sameAs ?? "")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 150, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
            }
        }
    }

    private func metricTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 18, weight: .semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func sortHeader(_ title: String, key: SortKey, width: CGFloat?) -> some View {
        let arrow = sortKey == key ? (sortAsc ? " ↑" : " ↓") : ""
        return Button {
            if sortKey == key { sortAsc.toggle() } else { sortKey = key; sortAsc = true }
        } label: {
            Text(title + arrow)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: width, alignment: .leading)
                .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func buildMetaLines(_ report: ImportReport) -> [String] {
        var lines: [String] = []
        if let f = report.folder, !f.isEmpty {
            lines.append(L("import.summary.folder", f, report.folderAdded ?? 0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let toBin = report.toBin, toBin > 0 {
            lines.append(L("import.summary.toBin", toBin).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if (report.renamesRestored ?? 0) + (report.foldersRestored ?? 0) > 0 {
            lines.append(L("import.summary.restored", report.renamesRestored ?? 0, report.foldersRestored ?? 0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return lines
    }

    private func sorted(_ report: ImportReport) -> [ImportIssue] {
        let base = report.grouped.flatMap(\.items)
        func val(_ i: ImportIssue) -> String {
            switch sortKey {
            case .category: ImportIssue.title(i.category)
            case .path: i.path
            case .reason: i.reason
            case .match: i.sameAs ?? ""
            }
        }
        return base.sorted { sortAsc ? val($0) < val($1) : val($0) > val($1) }
    }

    private func exportFiles() {
        let p = NSSavePanel()
        p.nameFieldStringValue = L("import.problemsZip")
        p.allowedContentTypes = [.zip]
        p.begin { r in
            guard r == .OK, let url = p.url else { return }
            let win = env.window
            macRun(win, { try Core.exportImportIssues(report: file, to: url) }) { n in
                macAlert(win, L("mac.models.exported"), L("import.exported.message", n))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }
}

/// Native SwiftUI settings subpage for an import record's duplicate media (opens in Quick Look).
struct ImportDuplicatesPageView: View {
    let file: String
    var body: some View {
        ImportDuplicatesView(duplicates: Core.importDuplicates(file))
    }
}

/// Fallback window host when opened from an import-finished alert outside the Settings panel.
final class MacImportReportWindowController: NSWindowController {
    private static var open: [MacImportReportWindowController] = []

    static func show(reportFile: String, date: Date? = nil) {
        let env = PaneEnv()
        let host = NSHostingController(rootView: ImportReportPageView(file: reportFile, date: date).environmentObject(env))
        env.host = host
        let c = MacImportReportWindowController(window: {
            let w = NSWindow(contentViewController: host)
            w.title = L("import.details")
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.setContentSize(NSSize(width: 820, height: 580))
            w.center()
            w.isReleasedWhenClosed = false
            return w
        }())
        env.push = { vc, title in
            let sub = NSWindow(contentViewController: vc)
            sub.title = title
            sub.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            sub.setContentSize(NSSize(width: 720, height: 540))
            sub.center()
            sub.makeKeyAndOrderFront(nil)
        }
        open.append(c)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: c.window, queue: .main) { [weak c] _ in
            if let c { Self.open.removeAll { $0 === c } }
        }
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }
}

/// Import finished: summary, with the details one click away when something needs attention.
func macShowImportResult(_ window: NSWindow?, _ r: ImportReport) {
    let a = NSAlert()
    a.messageText = L("import.done")
    a.informativeText = r.summary
    a.addButton(withTitle: L("common.ok"))
    let hasIssues = !(r.issues ?? []).isEmpty && r.reportFile != nil
    if hasIssues { a.addButton(withTitle: L("import.viewDetails")) }
    let handle: (NSApplication.ModalResponse) -> Void = { resp in
        if hasIssues, resp == .alertSecondButtonReturn, let f = r.reportFile { MacImportReportWindowController.show(reportFile: f) }
    }
    if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
}
