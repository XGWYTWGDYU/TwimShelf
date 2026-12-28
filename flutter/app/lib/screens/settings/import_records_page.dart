import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../../actions/search_export.dart';
import '../../app/library.dart';
import '../../l10n/l10n.dart';
import '../../platform/os.dart';
import '../../widgets/core_thumbnail.dart';
import '../settings_page.dart';
import '../viewer_page.dart';

/// 导入记录: every import, newest first, with how many of its files did not import normally;
/// each opens its details. Records can be deleted one by one or all at once.
class ImportRecordsPage extends StatefulWidget {
  const ImportRecordsPage({super.key, required this.library, required this.ownedRoots});
  final LibraryModel library;
  /// Where the app keeps its own copies of what it imported.
  final Future<List<String>> Function() ownedRoots;

  @override
  State<ImportRecordsPage> createState() => _ImportRecordsPageState();
}

String _date(BuildContext context, DateTime d) {
  final ml = MaterialLocalizations.of(context);
  return '${ml.formatShortMonthDay(d)} ${ml.formatTimeOfDay(TimeOfDay.fromDateTime(d), alwaysUse24HourFormat: true)}';
}

/// Extracts a clean display name from any import source (ZIP, .tlpack, directory path,
/// share inbox folder, or empty/null fallback).
String _sourceDisplay(String? path) {
  if (path == null) return L('import.source.unknown');
  final trimmed = path.trim();
  if (trimmed.isEmpty) return L('import.source.unknown');
  final parts = trimmed.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? trimmed : parts.last;
}

String _bytes(int b) {
  const units = ['B', 'KB', 'MB', 'GB']; // i18n-exempt: unit symbols
  var v = b.toDouble();
  var u = 0;
  while (v >= 1000 && u < units.length - 1) {
    v /= 1000;
    u++;
  }
  return '${v.toStringAsFixed(u == 0 ? 0 : 1)} ${units[u]}';
}

/// Deletes records after asking; the app's own copies of their sources go too, never a file of
/// the user's elsewhere.
Future<bool> deleteImportRecords(BuildContext context, List<String> files, String what, {required Future<List<String>> Function() owned}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      icon: Icon(Icons.delete_outline, color: Theme.of(c).colorScheme.error),
      title: Text(L('mac.importHistory.deleteTitle', [what])),
      content: Text(L('import.deleteAll.message')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('common.cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error),
          onPressed: () => Navigator.pop(c, true),
          child: Text(L('common.delete')),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return false;
  try {
    final r = await Core.deleteImportReportsAsync(files, owned: await owned());
    if (!context.mounted) return true;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('mac.importHistory.deleted', [r.reports])),
        content: Text(r.sources > 0 ? L('import.deleted.sources', [r.sources, _bytes(r.bytes)]) : L('import.deleted.freed', [_bytes(r.bytes)])),
        actions: [FilledButton.tonal(onPressed: () => Navigator.pop(c), child: Text(L('common.ok')))],
      ),
    );
  } catch (e) {
    if (!context.mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    return false;
  }
  return true;
}

class _ImportRecordsPageState extends State<ImportRecordsPage> {
  List<({String file, DateTime date, String source, int issues})> _list = const [];
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    try {
      _list = Core.importReports();
      _error = null;
    } catch (e) {
      _list = const [];
      _error = e;
    }
  }

  void _reload() => setState(_load);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bottom = 24 + MediaQuery.paddingOf(context).bottom;

    return Scaffold(
      appBar: AppBar(title: Text(L('common.importRecords'))),
      body: ListView(
        padding: EdgeInsets.only(top: 8, bottom: bottom),
        children: [
          if (_error != null)
            _CenteredBox(
              child: _StateCard(
                icon: Icons.error_outline,
                iconBg: scheme.errorContainer,
                iconFg: scheme.onErrorContainer,
                title: L('import.history.loadError'),
                subtitle: '$_error',
                action: FilledButton.tonalIcon(
                  onPressed: _reload,
                  icon: const Icon(Icons.refresh),
                  label: Text(L('models.retry')),
                ),
              ),
            )
          else if (_list.isEmpty)
            _CenteredBox(
              child: _StateCard(
                icon: Icons.inbox_outlined,
                iconBg: scheme.secondaryContainer,
                iconFg: scheme.onSecondaryContainer,
                title: L('import.history.none'),
                subtitle: L('import.history.footer'),
              ),
            )
          else ...[
            SettingsSection(
              footer: L('import.history.footer'),
              children: [
                for (final r in _list)
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    leading: _StatusBadgeIcon(ok: r.issues == 0),
                    title: Text(_sourceDisplay(r.source), maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    subtitle: Text(_date(context, r.date), style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      _StatusChip(
                        label: r.issues == 0 ? L('mac.importHistory.ok') : L('import.issuesCount', [r.issues]),
                        ok: r.issues == 0,
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
                    ]),
                    onTap: () async {
                      final ImportReport rep;
                      try {
                        rep = await Core.importReportAsync(r.file);
                      } catch (e) {
                        if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
                        return;
                      }
                      if (!context.mounted) return;
                      await Navigator.of(context).push(MaterialPageRoute(
                        builder: (_) => ImportReportPage(
                          library: widget.library,
                          ownedRoots: widget.ownedRoots,
                          file: r.file,
                          report: rep,
                          date: r.date,
                        ),
                      ));
                      _reload();
                    },
                  ),
              ],
            ),
            SettingsSection(children: [
              ListTile(
                leading: const SettingsIcon(Icons.delete_outline, danger: true),
                title: Text(L('import.deleteAll'), style: TextStyle(color: scheme.error, fontWeight: FontWeight.w500)),
                onTap: () async {
                  if (await deleteImportRecords(context, [for (final r in _list) r.file], L('mac.importHistory.all', [_list.length]), owned: widget.ownedRoots)) _reload();
                },
              ),
            ]),
          ],
        ],
      ),
    );
  }
}

/// 导入详情: what did not import normally, by kind (where it was inside the source, why, and
/// what it matches); the problem files can be exported unchanged; the record can go.
class ImportReportPage extends StatefulWidget {
  const ImportReportPage({
    super.key,
    required this.library,
    required this.file,
    required this.report,
    required this.ownedRoots,
    this.date,
  });
  final LibraryModel library;
  final Future<List<String>> Function() ownedRoots;
  final String file;
  final ImportReport report;
  final DateTime? date;

  /// What exporting the files unchanged writes (a duplicate is in the library already).
  static bool isExported(ImportIssue i) => !i.category.startsWith('post_') && i.category != 'duplicate' && i.category != 'unsafe_path';

  static const _categoryOrder = [
    'not_media',
    'unsupported',
    'unreadable',
    'ignored_location',
    'unsafe_path',
    'duplicate',
    'in_bin',
    'post_not_imported',
    'post_hidden',
    'post_merged',
    'post_text_truncated',
  ];

  static String categoryTitle(String c) => switch (c) {
        'not_media' || 'unsupported' || 'unreadable' || 'duplicate' || 'in_bin' || 'ignored_location' || 'unsafe_path' || 'post_not_imported' || 'post_hidden' || 'post_merged' || 'post_text_truncated' =>
          L('import.cat.$c'), // i18n-exempt: keys import.cat.<category>
        _ => L('sidebar.other'),
      };

  @override
  State<ImportReportPage> createState() => _ImportReportPageState();
}

sealed class _ReportListEntry {
  const _ReportListEntry();
}

final class _GroupHeaderEntry extends _ReportListEntry {
  const _GroupHeaderEntry(this.title);
  final String title;
}

final class _IssueRowEntry extends _ReportListEntry {
  const _IssueRowEntry(this.issue, {required this.first, required this.last});
  final ImportIssue issue;
  final bool first;
  final bool last;
}

class _ImportReportPageState extends State<ImportReportPage> {
  String? _selectedCategory;
  bool _exporting = false;

  late final List<MapEntry<String, List<ImportIssue>>> _groups = _buildGroups();

  List<MapEntry<String, List<ImportIssue>>> _buildGroups() {
    final map = <String, List<ImportIssue>>{};
    for (final i in widget.report.issues) {
      map.putIfAbsent(i.category, () => []).add(i);
    }
    final entries = map.entries.toList();
    entries.sort((a, b) {
      final ia = ImportReportPage._categoryOrder.indexOf(a.key);
      final ib = ImportReportPage._categoryOrder.indexOf(b.key);
      return (ia < 0 ? 999 : ia).compareTo(ib < 0 ? 999 : ib);
    });
    return entries;
  }

  List<_ReportListEntry> _visibleEntries() {
    final out = <_ReportListEntry>[];
    for (final g in _groups) {
      if (_selectedCategory != null && g.key != _selectedCategory) continue;
      out.add(_GroupHeaderEntry(L('format.nameDetail', [ImportReportPage.categoryTitle(g.key), g.value.length])));
      for (var i = 0; i < g.value.length; i++) {
        out.add(_IssueRowEntry(g.value[i], first: i == 0, last: i == g.value.length - 1));
      }
    }
    return out;
  }

  Future<void> _export() async {
    if (_exporting) return;
    final out = await outputPath(L('import.problemsZip'));
    if (out == null || !mounted) return;
    setState(() => _exporting = true);
    try {
      await Core.exportImportIssuesAsync(widget.file, out);
      await deliver(out);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _deleteThis() async {
    if (await deleteImportRecords(context, [widget.file], L('mac.importHistory.this'), owned: widget.ownedRoots) && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final report = widget.report;
    final hasDuplicates = report.issues.any((i) => i.category == 'duplicate' && i.media_id != null);
    final hasExportable = report.issues.any(ImportReportPage.isExported);
    final entries = _visibleEntries();
    final readCount = report.entries > 0 ? report.entries : (report.new_media + report.issues.length);
    final addedMedia = report.new_media;
    final newPosts = report.posts - report.merged_posts - report.posts_without_media;
    final addedPosts = newPosts < 0 ? 0 : newPosts;
    final incomplete = report.incomplete?.trim();
    final hasIncomplete = incomplete != null && incomplete.isNotEmpty;
    final metaNotes = <String>[
      if (report.folder != null && report.folder!.isNotEmpty) L('import.summary.folder', [report.folder!, report.folder_added]).trim(),
      if (report.to_bin > 0) L('import.summary.toBin', [report.to_bin]).trim(),
      if (report.renames_restored + report.folders_restored > 0) L('import.summary.restored', [report.renames_restored, report.folders_restored]).trim(),
    ];

    return Scaffold(
      // (deleting is the tile at the bottom: not a second one in the app bar)
      appBar: AppBar(title: Text(L('import.details'))),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: _CenteredBox(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                _HeroSummaryCard(
                  sourceName: _sourceDisplay(report.source),
                  dateText: widget.date == null ? null : _date(context, widget.date!),
                  readCount: readCount,
                  addedMedia: addedMedia,
                  issuesCount: report.issues.length,
                  allOk: report.issues.isEmpty && !hasIncomplete,
                  okDetail: L('import.summary.okDetail', [addedPosts, addedMedia]),
                  metaNotes: metaNotes,
                ),
                if (hasIncomplete) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(20)),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(Icons.warning_amber_rounded, color: scheme.onErrorContainer, size: 20),
                      const SizedBox(width: 10),
                      Expanded(child: Text(incomplete, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer))),
                    ]),
                  ),
                ],
                if (hasDuplicates || hasExportable) ...[
                  const SizedBox(height: 12),
                  _ConnectedActionBar(
                    showDuplicates: hasDuplicates,
                    showExport: hasExportable,
                    exporting: _exporting,
                    onDuplicates: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImportDuplicatesPage(library: widget.library, file: widget.file))),
                    onExport: _export,
                  ),
                ],
                if (_groups.length > 1) ...[
                  const SizedBox(height: 14),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: FilterChip(
                          selected: _selectedCategory == null,
                          showCheckmark: false,
                          label: Text(L('import.filter.all', [report.issues.length])),
                          onSelected: (_) => setState(() => _selectedCategory = null),
                        ),
                      ),
                      for (final g in _groups)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: FilterChip(
                            selected: _selectedCategory == g.key,
                            showCheckmark: false,
                            label: Text(L('format.nameDetail', [ImportReportPage.categoryTitle(g.key), g.value.length])),
                            onSelected: (_) => setState(() => _selectedCategory = _selectedCategory == g.key ? null : g.key),
                          ),
                        ),
                    ]),
                  ),
                ],
              ]),
            ),
          ),
          if (entries.isNotEmpty)
            SliverList.builder(
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                return _CenteredBox(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: switch (entry) {
                    _GroupHeaderEntry(:final title) => Padding(
                        padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
                        child: Text(title, style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600)),
                      ),
                    _IssueRowEntry(:final issue, :final first, :final last) => Padding(
                        padding: EdgeInsets.only(top: first ? 0 : 3),
                        child: SettingsPiece(
                          first: first,
                          last: last,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              SelectableText(
                                issue.path,
                                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600, fontSize: 13.5),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                issue.reason + (issue.same_as == null ? '' : L('import.matches') + issue.same_as!),
                                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                              ),
                            ]),
                          ),
                        ),
                      ),
                  },
                );
              },
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(top: 10, bottom: 24 + MediaQuery.paddingOf(context).bottom),
              child: SettingsSection(
                // (what deleting loses is the export: said only where there is something to export)
                footer: hasExportable ? L('import.delete.footer') : null,
                children: [
                  ListTile(
                    leading: const SettingsIcon(Icons.delete_outline, danger: true),
                    title: Text(L('import.delete'), style: TextStyle(color: scheme.error, fontWeight: FontWeight.w500)),
                    onTap: _deleteThis,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// An import record's duplicates: the library's media with the same content as each file, as tiles
/// of their own (not 浏览: nothing of its state is touched), the imported file's name under each; a
/// tile opens the library's copies in the viewer.
class ImportDuplicatesPage extends StatefulWidget {
  const ImportDuplicatesPage({super.key, required this.library, required this.file});
  final LibraryModel library;
  final String file;

  @override
  State<ImportDuplicatesPage> createState() => _ImportDuplicatesPageState();
}

class _ImportDuplicatesPageState extends State<ImportDuplicatesPage> {
  late Future<List<ImportDuplicate>> _list = Core.importDuplicatesAsync(widget.file);

  String get _cacheDir => widget.library.thumbsIfReady?.cacheDir ?? '${widget.library.directory}${OS.pathSeparator}.covers';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final secondary = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    return Scaffold(
      appBar: AppBar(title: Text(L('import.cat.duplicate'))),
      body: FutureBuilder<List<ImportDuplicate>>(
        future: _list,
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(
              child: _CenteredBox(
                child: _StateCard(
                  icon: Icons.error_outline,
                  iconBg: scheme.errorContainer,
                  iconFg: scheme.onErrorContainer,
                  title: L('import.history.loadError'),
                  subtitle: '${snap.error}',
                  action: FilledButton.tonalIcon(
                    onPressed: () => setState(() => _list = Core.importDuplicatesAsync(widget.file)),
                    icon: const Icon(Icons.refresh),
                    label: Text(L('models.retry')),
                  ),
                ),
              ),
            );
          }
          final list = snap.data;
          if (list == null) return const Center(child: CircularProgressIndicator());
          // what the viewer pages through: the live copies, in the record's order
          final items = [for (final d in list) ?d.item];
          return CustomScrollView(slivers: [
            SliverToBoxAdapter(
              child: _CenteredBox(
                // a plain note at the top left, as a list's supporting text: not in a container
                padding: const EdgeInsets.fromLTRB(20, 12, 16, 8),
                child: Align(alignment: Alignment.centerLeft, child: Text(L('import.dups.footer'), style: secondary)),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 20 + MediaQuery.paddingOf(context).bottom),
              sliver: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 150, mainAxisSpacing: 14, crossAxisSpacing: 12, childAspectRatio: 0.74),
                itemCount: list.length,
                itemBuilder: (context, i) => _tile(context, list[i], i, items, secondary),
              ),
            ),
          ]);
        },
      ),
    );
  }

  Widget _tile(BuildContext context, ImportDuplicate d, int index, List<FeedItem> items, TextStyle? secondary) {
    final item = d.item;
    final scheme = Theme.of(context).colorScheme;
    final picture = AspectRatio(
      aspectRatio: 1,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: item == null
            ? ColoredBox(color: scheme.surfaceContainerHighest, child: Icon(Icons.broken_image_outlined, color: scheme.onSurfaceVariant))
            : Stack(fit: StackFit.expand, children: [
                CoreThumbnail(
                  mediaId: item.media_id,
                  cacheDir: _cacheDir,
                  size: 150,
                  video: item.kind == MediaKind.video,
                  videoPath: item.kind == MediaKind.video ? item.path : null,
                ),
                if (item.kind == MediaKind.video)
                  const Positioned(left: 6, bottom: 6, child: Icon(Icons.play_circle_fill, color: Colors.white, size: 20)),
              ]),
      ),
    );
    final name = _sourceDisplay(d.path);
    return Semantics(
      key: ValueKey('dup-$index'),
      button: item != null,
      label: item == null ? '$name${L('list.separator')}${L('import.dups.gone')}' : name,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: item == null ? null : () => ViewerPage.push(context, library: widget.library, items: items, index: items.indexOf(item)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          picture,
          const SizedBox(height: 6),
          Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
          if (item == null) Text(L('import.dups.gone'), maxLines: 1, overflow: TextOverflow.ellipsis, style: secondary),
        ]),
      ),
    );
  }
}

class _CenteredBox extends StatelessWidget {
  const _CenteredBox({required this.child, this.padding = const EdgeInsets.symmetric(horizontal: 16)});
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: SizedBox(
            width: double.infinity,
            child: Padding(padding: padding, child: child),
          ),
        ),
      );
}

class _StatusBadgeIcon extends StatelessWidget {
  const _StatusBadgeIcon({required this.ok});
  final bool ok;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: ok ? scheme.secondaryContainer : scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Icon(
        ok ? Icons.check_rounded : Icons.report_problem_outlined,
        size: 20,
        color: ok ? scheme.onSecondaryContainer : scheme.onTertiaryContainer,
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.ok});
  final String label;
  final bool ok;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: ok ? scheme.secondaryContainer : scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: ok ? scheme.onSecondaryContainer : scheme.onTertiaryContainer,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}

class _StateCard extends StatelessWidget {
  const _StateCard({
    required this.icon,
    required this.iconBg,
    required this.iconFg,
    required this.title,
    this.subtitle,
    this.action,
  });
  final IconData icon;
  final Color iconBg;
  final Color iconFg;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
      decoration: BoxDecoration(color: scheme.surfaceContainerLow, borderRadius: BorderRadius.circular(28)),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(16)),
          child: Icon(icon, color: iconFg, size: 24),
        ),
        const SizedBox(height: 12),
        Text(title, textAlign: TextAlign.center, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
        if (subtitle != null && subtitle!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(subtitle!, textAlign: TextAlign.center, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
        ],
        if (action != null) ...[
          const SizedBox(height: 14),
          action!,
        ],
      ]),
    );
  }
}

class _HeroSummaryCard extends StatelessWidget {
  const _HeroSummaryCard({
    required this.sourceName,
    required this.dateText,
    required this.readCount,
    required this.addedMedia,
    required this.issuesCount,
    required this.allOk,
    required this.okDetail,
    required this.metaNotes,
  });
  final String sourceName;
  final String? dateText;
  final int readCount;
  final int addedMedia;
  final int issuesCount;
  final bool allOk;
  final String okDetail;
  final List<String> metaNotes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // with problems, a light red whatever the theme's colour (error's hue does not follow the
    // seed): the theme's primary container was loud and said nothing about the outcome
    final bg = allOk ? scheme.secondaryContainer : scheme.errorContainer;
    final fg = allOk ? scheme.onSecondaryContainer : scheme.onErrorContainer;
    final statBg = theme.brightness == Brightness.dark ? Colors.black.withValues(alpha: 0.22) : Colors.white.withValues(alpha: 0.52);

    Widget stat(String value, String label) => Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(color: statBg, borderRadius: BorderRadius.circular(16)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(value, style: theme.textTheme.titleMedium?.copyWith(color: fg, fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.labelSmall?.copyWith(color: fg.withValues(alpha: 0.8))),
            ]),
          ),
        );

    final sourceLabel = L('import.source').replaceAll(RegExp(r'[:\uFF1A\s]+$'), '');
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(28)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
          dateText == null ? sourceLabel : '$sourceLabel · $dateText',
          style: theme.textTheme.labelMedium?.copyWith(color: fg.withValues(alpha: 0.8)),
        ),
        const SizedBox(height: 4),
        Text(sourceName, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleMedium?.copyWith(color: fg, fontWeight: FontWeight.w700)),
        const SizedBox(height: 14),
        Row(children: [
          stat('$readCount', L('import.summary.readCount')),
          const SizedBox(width: 8),
          stat('+$addedMedia', L('import.summary.addedMedia')),
          const SizedBox(width: 8),
          stat('$issuesCount', L('import.summary.issuesLabel')),
        ]),
        if (metaNotes.isNotEmpty) ...[
          const SizedBox(height: 10),
          for (final note in metaNotes)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(note, style: theme.textTheme.bodySmall?.copyWith(color: fg.withValues(alpha: 0.88))),
            ),
        ],
        if (allOk) ...[
          const SizedBox(height: 14),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.check_circle_rounded, size: 22, color: fg),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(L('import.summary.allOK').trim(), style: theme.textTheme.titleSmall?.copyWith(color: fg, fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(okDetail, style: theme.textTheme.bodySmall?.copyWith(color: fg.withValues(alpha: 0.8))),
              ]),
            ),
          ]),
        ],
      ]),
    );
  }
}

class _ConnectedActionBar extends StatelessWidget {
  const _ConnectedActionBar({
    required this.showDuplicates,
    required this.showExport,
    required this.exporting,
    required this.onDuplicates,
    required this.onExport,
  });
  final bool showDuplicates;
  final bool showExport;
  final bool exporting;
  final VoidCallback onDuplicates;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    final both = showDuplicates && showExport;
    const outer = Radius.circular(999);
    const inner = Radius.circular(10);

    final dupsShape = RoundedRectangleBorder(
      borderRadius: both ? const BorderRadius.horizontal(left: outer, right: inner) : const BorderRadius.all(outer),
    );
    final exportShape = RoundedRectangleBorder(
      borderRadius: both ? const BorderRadius.horizontal(left: inner, right: outer) : const BorderRadius.all(outer),
    );

    return Row(children: [
      if (showDuplicates)
        Expanded(
          child: FilledButton.tonalIcon(
            key: const ValueKey('importDuplicates'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44), shape: dupsShape),
            onPressed: onDuplicates,
            icon: const Icon(Icons.collections_outlined, size: 18),
            label: Text(L('import.dups.view'), maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
      if (both) const SizedBox(width: 4),
      if (showExport)
        Expanded(
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44), shape: exportShape),
            onPressed: exporting ? null : onExport,
            icon: exporting
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.ios_share, size: 18),
            label: Text(both ? L('import.export.short') : L('import.export'), maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
    ]);
  }
}
