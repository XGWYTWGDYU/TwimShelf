import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../settings_page.dart';

typedef DiagnosticFile = ({String name, int bytes, String text, bool cut});

/// What the page of the report needs from the rest of the app.
class ReportActions {
  const ReportActions({required this.load, required this.openLog, required this.export});
  final Future<List<DiagnosticFile>> Function() load;
  final void Function(BuildContext) openLog;
  final VoidCallback export;
}

/// 诊断报告: what an export of the diagnostics holds, file by file, the log, and the export.
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key, required this.actions});
  final ReportActions actions;

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  late final _files = widget.actions.load();

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(L('diag.report'))),
        body: SafeArea(
          top: false,
          bottom: false,
          child: FutureBuilder(
            future: _files,
            builder: (context, files) => ListView(padding: EdgeInsets.only(top: 8, bottom: 8 + MediaQuery.paddingOf(context).bottom), children: [
              SettingsSection(footer: L('diag.contents'), children: [
                if (!files.hasData) ListTile(title: Text(files.hasError ? '${files.error}' : L('settings.diagnostics.collecting'))),
                for (final f in files.data ?? const <DiagnosticFile>[])
                  ListTile(
                    title: Text(f.name),
                    subtitle: Text(f.bytes < 1024 ? '${f.bytes} B' : '${(f.bytes / 1024).toStringAsFixed(1)} KB'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _FilePage(file: f))),
                  ),
              ]),
              SettingsSection(children: [
                ListTile(
                  key: const ValueKey('reportLog'),
                  title: Text(L('about.logs')),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => widget.actions.openLog(context),
                ),
                ListTile(
                  key: const ValueKey('exportDiagnostics'),
                  title: Text(L('settings.exportDiagnostics')),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: widget.actions.export,
                ),
              ]),
            ]),
          ),
        ),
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
