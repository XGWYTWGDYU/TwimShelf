import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tl_core/tl_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import '../../services/downloads.dart';
import '../../widgets/text_menu.dart';
import '../settings_page.dart';
import '../../widgets/menus.dart';

/// What each failure reason is called and what can be done about it (the core gives a code).
extension FailedLinkText on FailedLink {
  static const _known = {'private', 'maybe_private', 'needs_cookie', 'cookie_rejected', 'gone', 'no_media', 'rate_limited', 'network', 'bad_link'};
  String get _code => _known.contains(reason) ? reason : 'other';
  // i18n-keys: download.reason.*
  String get title => L('download.reason.$_code');
  String get hint => L('download.reason.$_code.hint');
  /// Something the account cookies can fix.
  bool get needsCookie => const {'private', 'maybe_private', 'needs_cookie', 'cookie_rejected'}.contains(_code);
  IconData get icon => switch (_code) {
        'private' || 'maybe_private' || 'needs_cookie' || 'cookie_rejected' => Icons.lock_outline,
        'gone' => Icons.delete_forever_outlined,
        'no_media' || 'bad_link' => Icons.help_outline,
        'rate_limited' => Icons.hourglass_bottom,
        'network' => Icons.wifi_off,
        _ => Icons.error_outline,
      };
}

/// The links that failed (kept in the library until retried or deleted): why, what can be done
/// (for a private post: the cookie of an account that can see it, on the download page), the link
/// and the core's message; retried or deleted one by one or all at once.
class FailedDownloadsPage extends StatefulWidget {
  const FailedDownloadsPage({super.key, required this.downloads});
  final DownloadService downloads;

  @override
  State<FailedDownloadsPage> createState() => _FailedDownloadsPageState();
}

class _FailedDownloadsPageState extends State<FailedDownloadsPage> {
  List<FailedLink>? _failures;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    // links retried here fail again (or not) while the page is open
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final list = await Core.downloadFailuresAsync();
    if (!mounted) return;
    final old = _failures;
    if (old != null && old.length == list.length && [for (var i = 0; i < list.length; i++) old[i].url == list[i].url && old[i].at == list[i].at].every((e) => e)) return;
    setState(() => _failures = list);
  }

  void _toast(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _retry(List<String>? urls) async {
    final d = widget.downloads;
    try {
      final n = await Core.retryDownloadsAsync(urls, concurrency: d.concurrency, intervalMs: d.intervalMs);
      unawaited(d.poll().catchError((Object _) {}));
      if (urls == null || n > 1) _toast(L('download.failed.retried', [n]));
    } catch (_) {
      _toast(L('common.couldNotStartDownload'));
    }
    await _load();
  }

  Future<void> _remove(List<String>? urls) async {
    try {
      await Core.forgetDownloadsAsync(urls);
    } catch (_) {
      _toast(L('models.error'));
    }
    await _load();
  }

  Future<void> _confirmRemoveAll(int count) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('download.failed.removeAll')),
        content: Text(L('download.failed.removeAll.confirm', [count])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('common.cancel'))),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            style: TextButton.styleFrom(foregroundColor: Theme.of(c).colorScheme.error),
            child: Text(L('download.failed.removeAll')),
          ),
        ],
      ),
    );
    if (ok == true) await _remove(null);
  }

  String _when(int at) {
    final t = DateTime.fromMillisecondsSinceEpoch(at * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final list = _failures;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(L('download.failed.title'))),
      body: SafeArea(
        top: false,
        bottom: false,
        child: list == null
            ? const Center(child: CircularProgressIndicator())
            : ListView(padding: EdgeInsets.only(top: 8, bottom: 8 + MediaQuery.paddingOf(context).bottom), children: [
                SettingsSection(
                  title: L('download.failed.summary', [list.length]),
                  footer: list.isEmpty ? null : L('download.failed.footer'),
                  children: [
                    if (list.isNotEmpty) ...[
                      ListTile(
                        key: const ValueKey('failed-retry-all'),
                        leading: Icon(Icons.refresh, color: scheme.primary),
                        title: Text(L('download.failed.retryAll')),
                        onTap: () => _retry(null),
                      ),
                      ListTile(
                        key: const ValueKey('failed-remove-all'),
                        leading: Icon(Icons.delete_outline, color: scheme.error),
                        title: Text(L('download.failed.removeAll'), style: TextStyle(color: scheme.error)),
                        onTap: () => _confirmRemoveAll(list.length),
                      ),
                    ],
                  ],
                ),
                for (final f in list)
                  SettingsSection(children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Icon(f.icon, size: 20, color: f.needsCookie ? Colors.purple : Colors.orange),
                          const SizedBox(width: 8),
                          Expanded(child: Text(f.title, style: text.titleSmall)),
                          PopupMenuButton<String>(
                            clipBehavior: Clip.antiAlias,
                            tooltip: L('grid.more'),
                            onSelected: (v) async {
                              switch (v) {
                                case 'open':
                                  final u = Uri.tryParse(f.url);
                                  if (u != null) await launchUrl(u, mode: LaunchMode.externalApplication);
                                case 'copy':
                                  await Clipboard.setData(ClipboardData(text: f.url));
                                case 'remove':
                                  await _remove([f.url]);
                              }
                            },
                            itemBuilder: (_) => [
                              if (f.url.startsWith('http')) MenuEntry(value: 'open', child: Text(L('download.failed.openPost'))),
                              MenuEntry(value: 'copy', child: Text(L('download.failed.copyLink'))),
                              const PopupMenuDivider(),
                              MenuEntry(value: 'remove', child: Text(L('download.failed.remove'), style: TextStyle(color: scheme.error))),
                            ],
                          ),
                        ]),
                        const SizedBox(height: 4),
                        Text(f.hint, style: text.bodyMedium),
                        const SizedBox(height: 6),
                        SelectableText(f.url, contextMenuBuilder: appTextMenu, maxLines: 2, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                        const SizedBox(height: 2),
                        SelectableText(
                          '${L('download.failed.details', [f.message])} · ${_when(f.at)}',
                          contextMenuBuilder: appTextMenu,
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 8),
                        FilledButton.tonalIcon(
                          onPressed: () => _retry([f.url]),
                          icon: const Icon(Icons.refresh, size: 18),
                          label: Text(L('download.failed.retry')),
                        ),
                      ]),
                    ),
                  ]),
              ]),
      ),
    );
  }
}
