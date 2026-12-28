import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';

typedef DiagnosticFile = ({String name, int bytes, String text, bool cut});

/// What an export of the diagnostics holds, file by file, before anything is written.
class DiagnosticsPage extends StatelessWidget {
  const DiagnosticsPage({super.key, required this.files, required this.onExport});
  final List<DiagnosticFile> files;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(L('mac.diagnostics')), actions: [
          TextButton(key: const ValueKey('exportDiagnosticsNow'), onPressed: onExport, child: Text(L('mac.exportEllipsis'))),
          const SizedBox(width: 8),
        ]),
        body: ListView(children: [
          for (final f in files)
            ListTile(
              title: Text(f.name),
              subtitle: Text(f.bytes < 1024 ? '${f.bytes} B' : '${(f.bytes / 1024).toStringAsFixed(1)} KB'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _FilePage(file: f))),
            ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(L('diag.contents'), style: Theme.of(context).textTheme.bodySmall),
          ),
        ]),
      );
}

class _FilePage extends StatelessWidget {
  const _FilePage({required this.file});
  final DiagnosticFile file;

  @override
  Widget build(BuildContext context) {
    // a line a row: one text of a whole log takes seconds to lay out
    final lines = [if (file.cut) '…', ...file.text.split('\n')];
    return Scaffold(
      appBar: AppBar(title: Text(file.name)),
      body: SelectionArea(
        child: ListView.builder(
          padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
          itemCount: lines.length,
          itemBuilder: (_, i) => Text(lines[i], style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
        ),
      ),
    );
  }
}
