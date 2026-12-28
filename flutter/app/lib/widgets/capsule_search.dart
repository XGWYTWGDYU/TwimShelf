import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';

import '../app/prefs.dart';
import '../l10n/l10n.dart';
import '../mascot/mascot.dart';
import '../platform/apple_platform.dart';
import '../platform/window_chrome.dart';
import '../search/history.dart';
import '../search/query.dart';
import '../search/suggestions.dart';
import 'text_menu.dart';

/// The native apps' search field: finished condition words turn into capsules (a keyword, a
/// folder; with a leading minus they exclude), words to search for stay text, and while typing a
/// panel under the field suggests keywords, tags, folders and recent searches. Every change
/// reports the whole query. Keys handed in and out carry the words as "t:" keys.
class CapsuleSearch extends StatefulWidget {
  const CapsuleSearch({
    super.key,
    required this.onChanged,
    this.onEditingChanged,
    required this.folders,
    this.initialKeys = const [],
    this.fullScreen = false,
    this.inline = false,
    this.popOnSubmit = false,
    this.results,
    this.autofocus = false,
    this.trailing,
    this.addKey,
    this.setKeys,
    this.flat = false,
    this.resultCount,
  });
  /// On a capsule of its own: no fill of its own.
  final bool flat;
  /// While editing inline with something searched for: how many media match (the tonal 查看 N 条
  ///结果 bar above the suggestions); null: no bar.
  final int? resultCount;
  /// Set to a key (a term, a folder…) to add it as a capsule from outside (a card's 搜索此标签).
  final ValueNotifier<String?>? addKey;
  /// Set to a whole list of capsules to put in the field's place (a filter of 浏览 becomes a
  /// search: "名字 用户", "文件夹 名字"…); what is being typed stays.
  final ValueNotifier<List<String>?>? setKeys;
  /// Beside the field in the inline layout (the full-screen page's 完成).
  final Widget Function(List<String> keys)? trailing;
  final void Function(TokenQuery query) onChanged;
  final ValueChanged<bool>? onEditingChanged;
  final List<String> initialKeys;
  /// A phone's way (the native iPhone app's): the field only shows the query; a tap opens
  /// searching full screen, and the query chosen there comes back.
  final bool fullScreen;
  /// The suggestions as a list under the field filling the space (the search tab / full-screen page),
  /// rather than a panel floating over the page.
  final bool inline;
  /// When [inline] is a modal route ([SearchScreen]), submitting pops with the chosen keys.
  final bool popOnSubmit;
  /// When [inline] is a standalone search page, the results widget shown under the field once
  /// a query is active and the user is not actively editing filters.
  final Widget? results;
  final bool autofocus;
  /// The folders to suggest (name and media count).
  final List<SearchFolder> Function() folders;

  @override
  CapsuleSearchState createState() => CapsuleSearchState();
}

class CapsuleSearchState extends State<CapsuleSearch> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _panel = OverlayPortalController();
  final _link = LayerLink();
  final _scroll = ScrollController();
  /// The capsules (conditions only; the words are the field's text).
  late List<String> _keys = TokenQuery.separate(widget.initialKeys).keys;
  List<TagCount> _tags = const [];
  SearchHistory? _history;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    if (widget.autofocus) WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
    if (widget.inline) unawaited(_loadTags());
    final initialWords = TokenQuery.separate(widget.initialKeys).words;
    if (_keys.isNotEmpty || initialWords.isNotEmpty) _setText(TokenQuery.appending(initialWords, ''));
    widget.addKey?.addListener(_external);
    widget.setKeys?.addListener(_replaced);
    _focus.addListener(() {
      if (widget.inline) {
        if (_focus.hasFocus) {
          unawaited(_loadTags());
          if (!_editing) {
            setState(() => _editing = true);
            widget.onEditingChanged?.call(true);
          }
        }
        return;
      }
      if (_focus.hasFocus) {
        if (widget.fullScreen) return;
        unawaited(_loadTags());
        _panel.show();
        widget.onEditingChanged?.call(true);
      } else {
        // a tap on a panel row arrives after the field loses focus
        Future.delayed(const Duration(milliseconds: 150), () {
          if (mounted && !_focus.hasFocus) {
            _panel.hide();
            widget.onEditingChanged?.call(false);
          }
        });
      }
      setState(() {});
    });
    SharedPreferences.getInstance().then((p) {
      if (mounted) setState(() => _history = SearchHistory(p));
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    widget.addKey?.removeListener(_external);
    widget.setKeys?.removeListener(_replaced);
    super.dispose();
  }

  void _replaced() {
    final k = widget.setKeys?.value;
    if (k == null) return;
    widget.setKeys!.value = null;
    final parts = TokenQuery.separate(k);
    setState(() {
      _keys = List.of(parts.keys);
      if (widget.inline && k.isNotEmpty) {
        _editing = false;
        _focus.unfocus();
      }
    });
    if (widget.inline && k.isNotEmpty) widget.onEditingChanged?.call(false);
    // the keys are the whole search (what was typed came along as words)
    _setText(TokenQuery.appending(parts.words, ''));
    widget.onChanged(query);
  }

  void _external() {
    final k = widget.addKey?.value;
    if (k == null) return;
    widget.addKey!.value = null;
    final parts = TokenQuery.separate([k]);
    setState(() {
      for (final c in parts.keys) {
        _keys = _appendKey(_keys, c);
      }
      if (widget.inline) {
        _editing = false;
        _focus.unfocus();
      }
    });
    if (widget.inline) widget.onEditingChanged?.call(false);
    _setText(TokenQuery.appending(parts.words, _typedText));
    widget.onChanged(query);
  }

  /// The tags for the suggestions, read off the UI thread (in a large library counting every
  /// tag takes a while, and on iOS the UI thread is the app's main thread).
  Future<void> _loadTags() async {
    try {
      final tags = await coreRunAsync(Core.allTags);
      if (mounted) setState(() => _tags = tags);
    } catch (_) {}
  }

  void openSearch() {
    if (widget.fullScreen) {
      unawaited(_openFullScreen());
    } else {
      _focus.requestFocus();
    }
  }

  /// Opens searching full screen with the current capsules; what is chosen there comes back.
  Future<void> _openFullScreen() async {
    final keys = await Navigator.of(context, rootNavigator: true).push<List<String>>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => SearchScreen(initialKeys: _keys, folders: widget.folders),
    ));
    if (keys == null || !mounted) return;
    final parts = TokenQuery.separate(keys);
    setState(() => _keys = parts.keys);
    _setText(TokenQuery.appending(parts.words, ''));
    widget.onChanged(query);
  }

  /// The query: the capsules and the words beside them (the one being typed too, so the results
  /// follow the typing).
  TokenQuery get query => TokenQuery.withText(_keys, _typedText);

  /// With capsules, the field holds an invisible mark before what is typed: an on-screen
  /// keyboard says nothing about a delete in an empty field, but deleting the mark is a change —
  /// it takes the last capsule away, as deleting does in the native search field.
  static const _mark = '\u200B';
  String get _typedText => _text.text.replaceAll(_mark, '');

  /// The field shows [rest] (after the mark while there are capsules), the cursor at the end.
  void _setText(String rest) {
    final t = (_keys.isNotEmpty ? _mark : '') + rest;
    _text.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
  }

  void _typed(String raw) {
    if (_keys.isNotEmpty && !raw.startsWith(_mark)) {
      // the mark was deleted: the last capsule goes
      setState(() => _keys = [..._keys]..removeLast());
      _setText(raw.replaceAll(_mark, ''));
      widget.onChanged(query);
      return;
    }
    final value = raw.replaceAll(_mark, '');
    // a condition followed by a space becomes a capsule; words to search for stay text
    final split = TokenQuery.split(value, existing: _keys);
    if (split != null) {
      _keys = split.keys.map(_knownFolderCase).toList();
      _setText(split.rest);
    }
    setState(() {});
    widget.onChanged(query);
    _toEnd();
  }

  void _toEnd() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });

  /// A folder capsule named as the folder is (a typed name matches it in any case).
  String _knownFolderCase(String key) {
    final ex = TokenQuery.isExcluded(key);
    final bare = ex ? key.substring(1) : key;
    if (!bare.startsWith('d:')) return key;
    final typed = bare.substring(2).toLowerCase();
    final name = widget.folders().where((f) => f.name.toLowerCase() == typed).map((f) => f.name).firstOrNull ?? bare.substring(2);
    return '${ex ? '-' : ''}${TokenQuery.folderKey(name)}';
  }

  static List<String> _appendKey(List<String> keys, String key) {
    final last = keys.isEmpty ? null : keys.last;
    if ((last == TokenQuery.pendingFolder || last == '-${TokenQuery.pendingFolder}') && key.contains('d:')) {
      return [...keys.sublist(0, keys.length - 1), key];
    }
    if (keys.contains(key)) return keys;
    return [...keys, key];
  }

  void _pick(SearchSuggestion row) {
    final text = _typedText;
    // the other words stay; the one being typed gives way to what was picked
    final others = TokenQuery.appending(const [], text.substring(0, text.length - TokenQuery.typedWord(text).length));
    switch (row.kind) {
      case SuggestionKind.clearHistory:
        _history?.clear().catchError((_) {});
      case SuggestionKind.history:
        final s = TokenQuery.split('${row.label} ', existing: const []);
        _keys = s?.keys.toList() ?? const [];
        _setText(s?.rest ?? '${row.label} ');
      case SuggestionKind.empty:
        return;
      default:
        if (row.word case final w?) {
          _setText(TokenQuery.replacingTyped(text, w));
        } else {
          final key = row.key;
          if (key == null) return;
          _keys = _appendKey(_keys, key);
          _setText(others);
        }
    }
    setState(() {});
    widget.onChanged(query);
    _focus.requestFocus();
  }

  void _remove(String key) {
    setState(() => _keys = [..._keys]..remove(key));
    _setText(_typedText);
    widget.onChanged(query);
  }

  void submit() => _submit();

  void _submit() {
    // a last condition typed without a space after it becomes a capsule too
    final s = TokenQuery.split('$_typedText ', existing: _keys);
    if (s != null) {
      setState(() => _keys = s.keys.map(_knownFolderCase).toList());
      _setText(s.rest);
      widget.onChanged(query);
    }
    final q = query;
    final written = [for (final k in _keys) _word(k), ...TokenQuery.words(_typedText)];
    if (written.isNotEmpty) _history?.add(written.join(' ')).catchError((_) {});
    _focus.unfocus();
    if (widget.inline && _editing) {
      setState(() => _editing = false);
      widget.onEditingChanged?.call(false);
    }
    if (widget.popOnSubmit) Navigator.of(context).pop(q.keys);
  }

  /// A key written back as the user would type it (for the history).
  static String _word(String key) {
    final ex = TokenQuery.isExcluded(key);
    final bare = ex ? key.substring(1) : key;
    final word = bare.startsWith('d:')
        ? '${SearchKeyword.folder.word} ${TokenQuery.quoted(bare.substring(2))}'
        : TokenQuery.title(bare);
    return ex ? '-$word' : word;
  }

  void _clear() {
    setState(() {
      _keys = const [];
      _setText('');
    });
    widget.onChanged(query);
  }

  static IconData _icon(String? symbol) => switch (symbol) {
        'tag' => Icons.sell_outlined,
        'text.quote' => Icons.notes,
        'person' => Icons.person_outline,
        'person.crop.circle' => Icons.account_circle_outlined,
        'sparkles' => Icons.auto_awesome_outlined,
        'checkmark.seal' => Icons.verified_outlined,
        'circle.grid.2x2' => Icons.apps,
        'video' => Icons.videocam_outlined,
        'photo' => Icons.photo_outlined,
        'folder' => Icons.folder_outlined,
        'clock.badge.checkmark' => Icons.history_toggle_off,
        'square.and.arrow.down' => Icons.download_outlined,
        'star' => Icons.star_outline,
        'minus.circle' => Icons.remove_circle_outline,
        'clock' || 'clock.arrow.circlepath' => Icons.history,
        'trash' => Icons.delete_outline,
        _ => Icons.search,
      };

  List<Widget> _rows(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sections = suggestionSections(_typedText, _keys, _tags, widget.folders(), history: _history?.items ?? const [], offerDamaged: Prefs.instance.aboutExtras);
    final rows = <Widget>[];
    for (final s in sections) {
      if (s.rows.isEmpty) continue;
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(s.title, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant)),
      ));
      for (final r in s.rows) {
        final color = switch (r.tint) {
          SuggestionTint.exclude => scheme.error,
          SuggestionTint.folder => scheme.tertiary,
          SuggestionTint.secondary => scheme.onSurfaceVariant,
          SuggestionTint.accent => scheme.primary,
        };
        rows.add(ListTile(
          key: ValueKey('suggest-${r.id}'),
          dense: true,
          enabled: r.kind != SuggestionKind.empty,
          leading: Icon(_icon(r.symbol), color: r.destructive ? scheme.error : color),
          title: Text(r.label, style: r.destructive ? TextStyle(color: scheme.error) : null),
          subtitle: r.detail == null ? null : Text(r.detail!),
          onTap: () => _pick(r),
        ));
      }
    }
    return rows;
  }

  Widget _panelView(BuildContext context, double width) {
    final scheme = Theme.of(context).colorScheme;
    final rows = _rows(context);
    if (rows.isEmpty) return const SizedBox.shrink();
    return Material(
      elevation: 3,
      color: scheme.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5, maxWidth: width),
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.only(bottom: 8), children: rows),
      ),
    );
  }

  /// Grouped M3 cards for the full-page inline filter/suggestion list (matching iOS insetGrouped style).
  List<Widget> _groupedSections(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sections = suggestionSections(_typedText, _keys, _tags, widget.folders(), history: _history?.items ?? const [], offerDamaged: Prefs.instance.aboutExtras);
    final out = <Widget>[];
    for (final s in sections) {
      if (s.rows.isEmpty) continue;
      out.add(Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
        child: Text(s.title, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
      ));
      out.add(Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: scheme.surfaceContainerLow,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (var i = 0; i < s.rows.length; i++) ...[
                if (i > 0) Divider(height: 1, indent: 56, color: scheme.outlineVariant.withValues(alpha: 0.45)),
                _rowTile(context, s.rows[i]),
              ],
            ],
          ),
        ),
      ));
    }
    return out;
  }

  Widget _rowTile(BuildContext context, SearchSuggestion r) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (r.tint) {
      SuggestionTint.exclude => scheme.error,
      SuggestionTint.folder => scheme.tertiary,
      SuggestionTint.secondary => scheme.onSurfaceVariant,
      SuggestionTint.accent => scheme.primary,
    };
    return ListTile(
      key: ValueKey('suggest-${r.id}'),
      dense: true,
      enabled: r.kind != SuggestionKind.empty,
      leading: Icon(_icon(r.symbol), color: r.destructive ? scheme.error : color),
      title: Text(r.label, style: r.destructive ? TextStyle(color: scheme.error) : null),
      subtitle: r.detail == null ? null : Text(r.detail!),
      onTap: () => _pick(r),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.inline) {
      final showFilters = widget.results == null || _editing;
      return LayoutBuilder(builder: (context, c) {
        final width = c.maxWidth.isFinite ? c.maxWidth : 480.0;
        return Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
            child: Row(children: [
              Expanded(child: _field(context, width)),
              if (widget.trailing != null) widget.trailing!(query.keys),
            ]),
          ),
          Expanded(
            child: showFilters
                ? ListView(
                    key: const ValueKey('searchSuggestions'),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.only(top: 4, bottom: 100),
                    children: [
                      if (widget.resultCount != null) _resultsBar(context, widget.resultCount!),
                      ..._groupedSections(context),
                    ],
                  )
                : widget.results!,
          ),
        ]);
      });
    }
    return LayoutBuilder(builder: (context, c) {
      final width = c.maxWidth.isFinite ? c.maxWidth : 480.0;
      return OverlayPortal(
        controller: _panel,
        overlayChildBuilder: (context) => CompositedTransformFollower(
          link: _link,
          targetAnchor: Alignment.bottomLeft,
          offset: const Offset(0, 6),
          child: Align(alignment: Alignment.topLeft, child: SizedBox(width: width, child: _panelView(context, width))),
        ),
        child: CompositedTransformTarget(
          link: _link,
          child: _field(context, width),
        ),
      );
    });
  }

  /// Material 3's tonal bar above the suggestions: straight to the results (after picking
  /// capsules, without the keyboard's Search key).
  Widget _resultsBar(BuildContext context, int count) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          key: const ValueKey('searchResultsBar'),
          borderRadius: BorderRadius.circular(16),
          onTap: _submit,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(children: [
              Expanded(child: Text(L('search.resultsBar', [count]), style: TextStyle(color: scheme.onSecondaryContainer, fontWeight: FontWeight.w600))),
              Icon(Icons.arrow_forward, color: scheme.onSecondaryContainer),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _field(BuildContext context, double width) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(color: widget.flat ? Colors.transparent : scheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(24)),
            child: Row(children: [
              // once something is searched for
              // Material 3: while editing inline the magnifying glass becomes ← (the keyboard and
              // the suggestions go, the results show); otherwise it is the field's mark
              if (widget.inline && _editing)
                IconButton(
                  key: const ValueKey('searchBack'),
                  visualDensity: VisualDensity.compact,
                  tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                  icon: Icon(Icons.arrow_back, color: scheme.onSurfaceVariant),
                  onPressed: _submit,
                )
              else
                MascotIcon(_keys.isEmpty ? null : 'search', fallback: Icon(Icons.search, color: scheme.onSurfaceVariant)),
              const SizedBox(width: 8),
              // the capsules (at most about 60% of the field, scrolling, the newest in view), then
              // the text field in all the room left: what is typed always starts at its own edge
              if (_keys.isNotEmpty)
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: width * 0.6),
                  child: SingleChildScrollView(
                    controller: _scroll,
                    scrollDirection: Axis.horizontal,
                    child: Row(children: [
                      for (final k in _keys)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(end: 6),
                          child: InputChip(
                            key: ValueKey('capsule-$k'),
                            label: Text(TokenQuery.title(k)),
                            tooltip: TokenQuery.spoken(k),
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            avatar: TokenQuery.isExcluded(k) ? Icon(Icons.remove, size: 16, color: scheme.error) : null,
                            backgroundColor: TokenQuery.isExcluded(k) ? scheme.errorContainer : null,
                            onDeleted: () => _remove(k),
                          ),
                        ),
                    ]),
                  ),
                ),
              Expanded(
                child: TextField(contextMenuBuilder: appTextMenu, 
                  key: const ValueKey('search'),
                  controller: _text,
                  focusNode: _focus,
                  textAlign: TextAlign.start,
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    isDense: true,
                    hintText: _keys.isEmpty ? L('search.placeholder') : null,
                    hintMaxLines: 1,
                  ),
                  readOnly: widget.fullScreen,
                  onTap: widget.fullScreen ? _openFullScreen : null,
                  onChanged: _typed,
                  onSubmitted: (_) => _submit(),
                ),
              ),
              if (_keys.isNotEmpty || _typedText.isNotEmpty)
                IconButton(key: const ValueKey('searchClear'), tooltip: L('common.clear'), icon: const Icon(Icons.close), onPressed: _clear),
            ]),
          );
  }
}

/// Searching full screen (a phone): the field at the top with 取消, the suggestions filling the
/// rest. Done hands the capsules back to the page that opened it.
class SearchScreen extends StatelessWidget {
  const SearchScreen({super.key, required this.initialKeys, required this.folders});
  final List<String> initialKeys;
  final List<SearchFolder> Function() folders;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Rect>(
        valueListenable: ApplePlatform.instance.windowControls,
        builder: (context, _, _) {
          final mq = MediaQuery.of(context);
          final chromeTop = WindowChrome.top(context);
          final data = chromeTop > mq.padding.top
              ? mq.copyWith(padding: mq.padding.copyWith(top: math.max(mq.padding.top, chromeTop)))
              : mq;
          return MediaQuery(
            data: data,
            child: Scaffold(
              body: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
                  child: CapsuleSearch(
                    key: const ValueKey('searchScreen'),
                    inline: true,
                    popOnSubmit: true,
                    autofocus: true,
                    initialKeys: initialKeys,
                    folders: folders,
                    onChanged: (_) {},
                    trailing: (keys) => TextButton(
                      key: const ValueKey('searchDone'),
                      onPressed: () => Navigator.of(context).pop(keys),
                      child: Text(L('common.done')),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
}
