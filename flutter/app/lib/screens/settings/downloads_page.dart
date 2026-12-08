
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../../app/jobs.dart';
import '../../actions/media_actions.dart' show pickFolder;
import '../../app/library.dart';
import '../../l10n/l10n.dart';
import '../../mascot/mascot.dart';
import '../../services/downloads.dart';
import '../../widgets/choice_menu.dart';
import '../settings_page.dart';
import 'failed_downloads_page.dart';
import '../../platform/files.dart';

/// 下载帖子: links pasted one per line, a bookmarks JSON (Twitter Web Exporter), the download
/// method, and the running job with pause / resume / cancel — the native 下载 page.
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key, required this.downloads, this.library});
  final DownloadService downloads;
  /// What the quick download card held, carried over to this page's field.
  /// For the folders 放入文件夹 offers (and making a new one).
  final LibraryModel? library;

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  DownloadService get d => widget.downloads;
  /// How many links failed (kept in the library until retried or deleted).
  int _failed = 0;
  /// The status the count was last read for: read again when a run moves on.
  Object? _failedFor;

  @override
  void initState() {
    super.initState();
    _loadFailed();
  }

  Future<void> _loadFailed() async {
    final n = (await Core.downloadFailuresAsync()).length;
    if (mounted && n != _failed) setState(() => _failed = n);
  }

  Future<void> _openFailures() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => FailedDownloadsPage(downloads: d)));
    await _loadFailed();
  }

  static const _json = XTypeGroup(label: 'JSON', extensions: ['json'], uniformTypeIdentifiers: ['public.json'], mimeTypes: ['application/json']);

  void _toast(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } on DownloadServiceException catch (e) {
      _toast(L(e.messageKey));
    } catch (_) {
      _toast(L('common.couldNotStartDownload'));
    }
  }

  /// The batch: a bookmarks JSON chosen first (how many posts it holds shows), then started with
  /// the concurrency and the interval set here, as native.
  String? _batchPath;
  String? _batchName;
  int _batchCount = 0;
  bool _batchOptionsExpanded = false;

  Future<void> _pickBatch() async {
    final f = await openFile(acceptedTypeGroups: const [_json]);
    if (f == null) return;
    try {
      final path = await pickedPath(f);
      final urls = await loadBookmarkURLs(path);
      setState(() {
        _batchPath = path;
        _batchName = f.name;
        _batchCount = urls.length;
      });
    } catch (_) {
      _toast(L('settings.links.unrecognized'));
    }
  }

  Future<void> _startBatch() async {
    final path = _batchPath;
    if (path == null) return;
    await _run(() async {
      await d.importBookmarks(path);
      await d.start();
      setState(() {
        _batchPath = null;
        _batchName = null;
        _batchCount = 0;
      });
    });
  }

  /// 放入文件夹: none, a folder, or a new one (named here).
  Future<void> _chooseFolder() async {
    final folders = widget.library?.folders?.folders ?? const <Folder>[];
    final chosen = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(L('settings.intoFolder')),
        children: [
          SimpleDialogOption(onPressed: () => Navigator.pop(c, ''), child: Text(L('common.notIntoFolder'))),
          for (final f in folders) SimpleDialogOption(onPressed: () => Navigator.pop(c, f.name), child: Text(f.name)),
          SimpleDialogOption(onPressed: () => Navigator.pop(c, '\u0000new'), child: Text(L('common.newFolderEllipsis'))),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    var name = chosen;
    if (chosen == '\u0000new') {
      final lib = widget.library;
      if (lib == null) return;
      name = await pickFolder(context, lib) ?? '';
      if (name.isEmpty) return;
    }
    setState(() => d.folder = name.isEmpty ? null : name);
  }

  String _summary(DownloadStatus s) =>
      L('activity.downloadSummary', [s.done, s.skipped, s.failed, s.total]);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: d,
        builder: (context, _) {
          final s = d.status;
          final phase = d.phase;
          final key = (s?.generation, s?.failed, s?.running);
          if (key != _failedFor) {
            _failedFor = key;
            WidgetsBinding.instance.addPostFrameCallback((_) => _loadFailed());
          }
          final busy = phase == DownloadPhase.running || phase == DownloadPhase.queued || phase == DownloadPhase.pausing;
          return Scaffold(
            appBar: AppBar(title: Text(L('common.downloadPosts'))),
            body: SafeArea(
              top: false,
              bottom: false,
              child: ListView(padding: EdgeInsets.only(top: 8, bottom: 8 + MediaQuery.paddingOf(context).bottom), children: [
                // only while a download runs or waits paused, as on the Mac (no status panel of its own)
                if (busy || phase == DownloadPhase.paused)
                  SettingsSection(footer: phase == DownloadPhase.paused ? L('settings.paused.footer') : null, children: [
                    ListTile(
                      key: const ValueKey('download-status'),
                      leading: busy ? const MascotIcon('bag', size: 30, fallback: SizedBox.shrink()) : null,
                      title: Text(switch (phase) {
                        DownloadPhase.running || DownloadPhase.queued => L('settings.downloading'),
                        DownloadPhase.paused || DownloadPhase.pausing => L('download.paused'),
                        DownloadPhase.cancelled || DownloadPhase.cancelling => L('download.cancelled'),
                        DownloadPhase.failed => L('download.partial'),
                        DownloadPhase.idle => s == null ? L('download.notYet') : L('download.done'),
                      }),
                      subtitle: s == null ? null : Text(_summary(s)),
                    ),
                    if (busy && s != null && s.total > 0)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: LinearProgressIndicator(value: (s.done + s.skipped + s.failed) / s.total),
                      ),
                    if (busy)
                      ListTile(leading: const Icon(Icons.pause), title: Text(L('settings.pause')), onTap: () => _run(d.pause)),
                    if (phase == DownloadPhase.paused)
                      ListTile(leading: const Icon(Icons.play_arrow), title: Text(L('settings.resume')), onTap: () => _run(d.resume)),
                    if (busy || phase == DownloadPhase.paused)
                      ListTile(
                        leading: Icon(Icons.cancel_outlined, color: Theme.of(context).colorScheme.error),
                        title: Text(L('settings.cancelDownload'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
                        onTap: () => _run(d.cancel),
                      ),
                  ]),
                if (d.errorKey != null)
                  SettingsSection(children: [ListTile(leading: const Icon(Icons.error_outline), title: Text(L(d.errorKey!)))]),
                if (_failed > 0)
                  SettingsSection(children: [
                    ListTile(
                      key: const ValueKey('download-failures'),
                      leading: const Icon(Icons.warning_amber_rounded, color: Colors.orange),
                      title: Text(L('download.failed.title')),
                      subtitle: Text(L('download.failed.summary', [_failed])),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _openFailures,
                    ),
                  ]),
                SettingsSection(title: L('settings.section.method'), footer: L('settings.method.footer'), children: [
                  // a menu, as 放入文件夹 beside it
                  ListTile(
                    key: const ValueKey('download-method'),
                    leading: const SettingsIcon(Icons.alt_route),
                    title: Text(L('settings.method')),
                    trailing: ChoiceMenu<DownloadRoute>(
                      value: d.route,
                      items: [
                        (DownloadRoute.auto, L('common.auto')),
                        (DownloadRoute.fx, L('settings.method.fx')),
                        (DownloadRoute.cookie, L('settings.method.cookie')),
                      ],
                      onChanged: (v) => setState(() => d.route = v),
                    ),
                  ),
                  ListTile(
                    key: const ValueKey('download-folder'),
                    leading: const SettingsIcon(Icons.folder),
                    title: Text(L('settings.intoFolder')),
                    // the same light grey capsule as 下载方式 above
                    trailing: Material(
                      color: Theme.of(context).colorScheme.surfaceContainerHigh,
                      shape: const StadiumBorder(),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: _chooseFolder,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 170),
                            child: Row(mainAxisSize: MainAxisSize.min, children: [
                              Flexible(
                                child: Text(d.folder ?? L('common.notIntoFolder'),
                                    maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.labelLarge),
                              ),
                              const SizedBox(width: 2),
                              Icon(Icons.unfold_more, size: 18, color: Theme.of(context).colorScheme.onSurfaceVariant),
                            ]),
                          ),
                        ),
                      ),
                    ),
                    onTap: _chooseFolder,
                  ),
                ]),
                SettingsSection(title: L('settings.batch'), children: [
                  ListTile(
                    key: const ValueKey('batch-pick'),
                    leading: const SettingsIcon(Icons.note_add),
                    title: Text(L('settings.batch.pick')),
                    trailing: IconButton(
                      key: const ValueKey('batch-options'),
                      icon: Icon(_batchOptionsExpanded ? Icons.expand_less : Icons.expand_more),
                      onPressed: () => setState(() => _batchOptionsExpanded = !_batchOptionsExpanded),
                    ),
                    onTap: _pickBatch,
                  ),
                  if (_batchName != null)
                    ListTile(
                      key: const ValueKey('batch-file'),
                      leading: const SettingsIcon(Icons.description, iconColor: Colors.green),
                      title: Text(_batchName!, maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: Text(L('mac.batch.count', [_batchCount])),
                    ),
                  if (_batchOptionsExpanded) ...[
                    ListTile(
                      leading: const SettingsIcon(Icons.numbers),
                      title: Text(L('settings.batch.posts')),
                      trailing: Text(_batchPath == null ? '—' : '$_batchCount'),
                    ),
                    _Stepper(
                      icon: const SettingsIcon(Icons.call_split),
                      title: L('settings.batch.concurrency'),
                      value: '${d.concurrency}',
                      onMinus: d.concurrency > 1 ? () => setState(() => d.concurrency--) : null,
                      onPlus: d.concurrency < 16 ? () => setState(() => d.concurrency++) : null,
                    ),
                    _Stepper(
                      icon: const SettingsIcon(Icons.timer),
                      title: L('settings.batch.interval'),
                      value: L('settings.batch.seconds', [d.intervalMs / 1000]),
                      onMinus: d.intervalMs > 0 ? () => setState(() => d.intervalMs = (d.intervalMs - 250).clamp(0, 10000)) : null,
                      onPlus: d.intervalMs < 10000 ? () => setState(() => d.intervalMs = (d.intervalMs + 250).clamp(0, 10000)) : null,
                    ),
                  ],
                  ListTile(
                    key: const ValueKey('batch-start'),
                    enabled: _batchCount > 0,
                    leading: SettingsIcon(Icons.download_for_offline),
                    title: Text(L('settings.batch.start')),
                    onTap: _batchCount > 0 ? _startBatch : null,
                  ),
                ]),
                // the account Cookie that locked accounts' posts need, here as in the native apps
                const CookieSection(),
              ]),
            ),
          );
        },
      );
}

/// A value with − and + (the native stepper rows).
class _Stepper extends StatelessWidget {
  const _Stepper({required this.icon, required this.title, required this.value, this.onMinus, this.onPlus});
  final Widget icon;
  final String title;
  final String value;
  final VoidCallback? onMinus, onPlus;
  @override
  Widget build(BuildContext context) => ListTile(
        leading: icon,
        title: Text(title),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(value, style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
          const SizedBox(width: 8),
          IconButton.filledTonal(visualDensity: VisualDensity.compact, icon: const Icon(Icons.remove), onPressed: onMinus),
          IconButton.filledTonal(visualDensity: VisualDensity.compact, icon: const Icon(Icons.add), onPressed: onPlus),
        ]),
      );
}
