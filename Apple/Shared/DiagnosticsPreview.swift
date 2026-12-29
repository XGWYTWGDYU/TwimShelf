import SwiftUI

/// What an export of the diagnostics holds, file by file, before anything is written: the user
/// reads it, then exports it or not.
struct DiagnosticsPreview: View {
    let files: [DiagnosticFile]
    let export: () -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            // (grouped: a plain list on the Mac cuts the footer to one line)
            Form {
                Section {
                    ForEach(files) { f in
                        NavigationLink(value: f) {
                            LabeledContent(f.name, value: f.bytes.formatted(.byteCount(style: .file)))
                        }
                    }
                } footer: {
                    Text(Diagnostics.contents).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(L("common.diagnostics"))
            .navigationDestination(for: DiagnosticFile.self) { DiagnosticFileText(file: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("common.cancel"), action: close) }
                ToolbarItem(placement: .confirmationAction) { Button(L("common.exportEllipsis"), action: export).accessibilityIdentifier("exportDiagnosticsNow") }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(width: 620, height: 520)
        #endif
    }
}

/// One of the files, as text.
struct DiagnosticFileText: View {
    let file: DiagnosticFile
    /// A line a row: one text of a whole log takes seconds to lay out.
    private var lines: [Substring] { file.text.split(separator: "\n", omittingEmptySubsequences: false) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if file.cut { Text(verbatim: "…").foregroundStyle(.secondary) }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                    Text(verbatim: String(l)).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .padding(12)
        }
        .navigationTitle(file.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
