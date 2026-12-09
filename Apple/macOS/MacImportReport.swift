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

/// Shows one import report: every file or folder that was not imported as a normal new media,
/// with its path inside the source, the reason, and what it matches. The listed files can be
/// exported byte for byte (with 说明.txt) into a ZIP.
final class MacImportReportWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static var open: [MacImportReportWindowController] = []

    static func show(reportFile: String, date: Date? = nil) {
        guard let r = try? Core.importReport(reportFile) else { return }
        let c = MacImportReportWindowController(report: r, file: reportFile, date: date)
        open.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }

    private let report: ImportReport
    private let file: String
    private let date: Date?
    private var rows: [ImportIssue] = []
    private let table = NSTableView()
    private let filter = NSPopUpButton()
    private let searchField = NSSearchField()

    private init(report: ImportReport, file: String, date: Date?) {
        self.report = report
        self.file = file
        self.date = date
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 620), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = L("import.details") + " — " + macSourceDisplayName(report.source)
        w.center()
        super.init(window: w)
        w.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            Self.open.removeAll { $0 === self }
        }
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeStatBox(label: String, value: String, valueColor: NSColor = .labelColor, sub: String? = nil, tooltip: String? = nil) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.fillColor = .controlBackgroundColor
        box.borderColor = .separatorColor
        box.borderWidth = 1
        box.contentViewMargins = NSSize(width: 12, height: 10)

        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor

        let v = NSTextField(labelWithString: value)
        v.font = .monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
        v.textColor = valueColor
        v.lineBreakMode = .byTruncatingMiddle
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [l, v])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        if let sub, !sub.isEmpty {
            let s = NSTextField(labelWithString: sub)
            s.font = .systemFont(ofSize: 11)
            s.textColor = .tertiaryLabelColor
            s.lineBreakMode = .byTruncatingMiddle
            s.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(s)
        }
        box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(stack)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cv.topAnchor),
                stack.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
            ])
        }
        if let tooltip, !tooltip.isEmpty { box.toolTip = tooltip }
        return box
    }

    private func build() {
        let issues = report.issues ?? []
        let addedPosts = max(0, report.posts - (report.mergedPosts ?? 0) - (report.postsWithoutMedia ?? 0))
        let addedMedia = report.newMedia ?? report.media
        let readCount = (report.entries ?? 0) > 0 ? (report.entries ?? 0) : (addedMedia + issues.count)
        let incomplete = report.incomplete?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasIncomplete = !(incomplete ?? "").isEmpty

        let sourceLabel = L("import.source").trimmingCharacters(in: CharacterSet(charactersIn: ":\u{FF1A} "))
        let dateSub: String? = date.map {
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
            return df.string(from: $0)
        }

        let kpiRow = NSStackView(views: [
            makeStatBox(label: L("import.summary.readCount"), value: "\(readCount)"),
            makeStatBox(label: L("import.summary.addedMedia"), value: "+\(addedMedia)", valueColor: .controlAccentColor),
            makeStatBox(label: L("import.summary.issuesLabel"), value: "\(issues.count)", valueColor: issues.isEmpty ? .systemGreen : .systemOrange),
            makeStatBox(label: sourceLabel, value: macSourceDisplayName(report.source), sub: dateSub, tooltip: report.source),
        ])
        kpiRow.orientation = .horizontal
        kpiRow.distribution = .fillEqually
        kpiRow.spacing = 10

        var topViews: [NSView] = [kpiRow]

        // Plain secondary text lines for extra import metadata (no chip borders)
        var metaLines: [String] = []
        if let f = report.folder, !f.isEmpty {
            metaLines.append(L("import.summary.folder", f, report.folderAdded ?? 0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let toBin = report.toBin, toBin > 0 {
            metaLines.append(L("import.summary.toBin", toBin).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if (report.renamesRestored ?? 0) + (report.foldersRestored ?? 0) > 0 {
            metaLines.append(L("import.summary.restored", report.renamesRestored ?? 0, report.foldersRestored ?? 0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !metaLines.isEmpty {
            let meta = NSTextField(wrappingLabelWithString: metaLines.joined(separator: "\n"))
            meta.font = .systemFont(ofSize: 12)
            meta.textColor = .secondaryLabelColor
            topViews.append(meta)
        }
        if let incomplete, !incomplete.isEmpty {
            let warn = NSTextField(wrappingLabelWithString: incomplete)
            warn.font = .systemFont(ofSize: 12, weight: .medium)
            warn.textColor = .systemOrange
            topViews.append(warn)
        }

        let headerStack = NSStackView(views: topViews)
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        kpiRow.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([kpiRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor)])

        let root = NSView()
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerStack)

        if issues.isEmpty {
            if !hasIncomplete {
                let okBox = NSBox()
                okBox.boxType = .custom
                okBox.cornerRadius = 10
                okBox.fillColor = .controlBackgroundColor
                okBox.borderColor = .separatorColor
                okBox.borderWidth = 1
                okBox.contentViewMargins = NSSize(width: 18, height: 18)

                let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil) ?? NSImage())
                icon.contentTintColor = .systemGreen
                icon.symbolConfiguration = .init(pointSize: 22, weight: .medium)

                let title = NSTextField(labelWithString: L("import.summary.allOK").trimmingCharacters(in: .whitespacesAndNewlines))
                title.font = .systemFont(ofSize: 14, weight: .semibold)
                let detail = NSTextField(wrappingLabelWithString: L("import.summary.okDetail", addedPosts, addedMedia))
                detail.font = .systemFont(ofSize: 12)
                detail.textColor = .secondaryLabelColor

                let txt = NSStackView(views: [title, detail])
                txt.orientation = .vertical
                txt.alignment = .leading
                txt.spacing = 3

                let row = NSStackView(views: [icon, txt])
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 12
                row.translatesAutoresizingMaskIntoConstraints = false
                okBox.contentView?.addSubview(row)
                if let cv = okBox.contentView {
                    NSLayoutConstraint.activate([
                        row.topAnchor.constraint(equalTo: cv.topAnchor),
                        row.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                        row.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
                        row.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                    ])
                }
                okBox.translatesAutoresizingMaskIntoConstraints = false
                root.addSubview(okBox)
                NSLayoutConstraint.activate([
                    okBox.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 14),
                    okBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
                    okBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
                ])
            }
            NSLayoutConstraint.activate([
                headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
                headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
                headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            ])
            window?.contentView = root
            return
        }

        filter.removeAllItems()
        filter.addItem(withTitle: L("import.allIssues", issues.count))
        for g in report.grouped { filter.addItem(withTitle: L("format.nameDetail", ImportIssue.title(g.category), g.items.count)) }
        filter.target = self
        filter.action = #selector(filterChanged)

        searchField.placeholderString = L("import.searchPlaceholder")
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(filterChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: 210).isActive = true

        var buttons: [NSView] = [filter, searchField, NSView()]
        if issues.contains(where: { $0.category == "duplicate" && $0.mediaId != nil }) {
            buttons.append(ClosureButton(title: L("import.dups.view")) { [weak self] in self?.showDuplicates() })
        }
        if issues.contains(where: \.isExported) {
            let export = ClosureButton(title: L("import.export")) { [weak self] in self?.exportFiles() }
            export.bezelColor = .controlAccentColor
            buttons.append(export)
        }
        let bar = NSStackView(views: buttons)
        bar.spacing = 8

        for (id, title, width) in [("cat", L("import.col.category"), 150.0), ("path", L("import.col.path"), 340.0), ("reason", L("import.col.reason"), 290.0), ("same", L("import.col.match"), 180.0)] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = width
            col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            table.addTableColumn(col)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.style = .fullWidth
        let sc = NSScrollView()
        sc.documentView = table
        sc.hasVerticalScroller = true
        sc.hasHorizontalScroller = true

        [bar, sc].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; root.addSubview($0) }
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            bar.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 12),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            sc.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            sc.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sc.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sc.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window?.contentView = root
        filterChanged()
    }

    @objc private func filterChanged() {
        let i = filter.indexOfSelectedItem
        var base = i <= 0 ? report.grouped.flatMap(\.items) : report.grouped[i - 1].items
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            base = base.filter {
                $0.path.lowercased().contains(q)
                    || $0.reason.lowercased().contains(q)
                    || ImportIssue.title($0.category).lowercased().contains(q)
                    || ($0.sameAs?.lowercased().contains(q) ?? false)
            }
        }
        rows = base
        applySort()
        table.reloadData()
    }

    func controlTextDidChange(_ obj: Notification) { filterChanged() }

    private func applySort() {
        guard let d = table.sortDescriptors.first, let key = d.key else { return }
        func v(_ i: ImportIssue) -> String { switch key { case "cat": ImportIssue.title(i.category); case "path": i.path; case "reason": i.reason; default: i.sameAs ?? "" } }
        rows.sort { d.ascending ? v($0) < v($1) : v($0) > v($1) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = tableColumn?.identifier.rawValue ?? ""
        let cell = (tableView.makeView(withIdentifier: .init("cell-" + id), owner: nil) as? NSTextField) ?? {
            let t = NSTextField(labelWithString: "")
            t.identifier = .init("cell-" + id)
            t.lineBreakMode = id == "path" ? .byTruncatingMiddle : .byTruncatingTail
            t.isSelectable = true
            return t
        }()
        let r = rows[row]
        cell.stringValue = switch id { case "cat": ImportIssue.title(r.category); case "path": r.path; case "reason": r.reason; default: r.sameAs ?? "" }
        cell.toolTip = cell.stringValue
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        applySort()
        table.reloadData()
    }

    private var duplicatesWindow: NSWindow?

    private func showDuplicates() {
        if let w = duplicatesWindow { w.makeKeyAndOrderFront(nil); return }
        let host = NSHostingController(rootView: ImportDuplicatesView(duplicates: Core.importDuplicates(file)))
        let w = NSWindow(contentViewController: host)
        w.title = L("format.nameDetail", ImportIssue.title("duplicate"), report.issues?.filter { $0.category == "duplicate" }.count ?? 0)
        w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        w.setContentSize(NSSize(width: 720, height: 560))
        w.isReleasedWhenClosed = false
        if let parent = window { w.setFrameTopLeftPoint(NSPoint(x: parent.frame.minX + 40, y: parent.frame.maxY - 40)) }
        duplicatesWindow = w
        w.makeKeyAndOrderFront(nil)
    }

    private func exportFiles() {
        let p = NSSavePanel()
        p.nameFieldStringValue = L("import.problemsZip")
        p.allowedContentTypes = [.zip]
        p.begin { [weak self] r in
            guard r == .OK, let url = p.url, let self else { return }
            macRun(self.window, { try Core.exportImportIssues(report: self.file, to: url) }) { n in
                macAlert(self.window, L("mac.models.exported"), L("import.exported.message", n))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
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
