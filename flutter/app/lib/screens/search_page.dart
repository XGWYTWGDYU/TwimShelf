import 'dart:async';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../actions/card_menu.dart';
import '../actions/search_export.dart';
import '../app/library.dart';
import '../l10n/l10n.dart';
import '../platform/os.dart';
import '../search/query.dart';
import '../widgets/capsule_search.dart';
import 'browse_page.dart';

/// The search place: its own page (a tab of the bottom bar, the top row of the sidebar), as the
/// native apps' search tab. The field at the top, always there; under it the cards of what is
/// searched for, in the order 浏览 was last left in. 浏览 sends its searches here (a tag tapped
/// on a card, "only this author", a grid's 在浏览中查看).
class SearchPage extends StatefulWidget {
  const SearchPage({super.key, required this.library});
  final LibraryModel library;

  /// The search place was chosen (its tab tapped): with nothing searched, the field is ready to type.
  static final focusRequest = ValueNotifier<int>(0);

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  // a debug or profile run can start with a search (TL_SEARCH, typed as in the field: "贴文 的"):
  // how the performance tests work in search results
  late TokenQuery _query = !kReleaseMode && OS.environment['TL_SEARCH'] != null ? TokenQuery.parse(OS.environment['TL_SEARCH']!) : TokenQuery();
  final _addKeys = ValueNotifier<String?>(null);
  final _setKeys = ValueNotifier<List<String>?>(null);
  final _field = GlobalKey<CapsuleSearchState>();
  List<FeedItem> _items = const [];
  bool _editing = false;
  /// How many media the search matches (for the suggestions' 查看 N 条结果 bar while typing).
  int? _count;
  int _counting = 0;

  /// Counts what [_query] matches (the latest search only).
  Future<void> _countResults() async {
    final q = _query;
    final mine = ++_counting;
    if (q.keys.isEmpty) {
      setState(() => _count = null);
      return;
    }
    final n = q.isContradictory ? 0 : (await widget.library.feed(q.request(newestFirst: true, wholePosts: false))).length;
    if (mounted && mine == _counting) setState(() => _count = n);
  }

  @override
  void initState() {
    super.initState();
    widget.library.filterRequest.addListener(_showFilter);
    widget.library.searchRequest.addListener(_searchRequested);
    SearchPage.focusRequest.addListener(_focus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _showFilter();
      _searchRequested();
      if (_query.keys.isEmpty) _focus();
    });
  }

  @override
  void dispose() {
    widget.library.filterRequest.removeListener(_showFilter);
    widget.library.searchRequest.removeListener(_searchRequested);
    SearchPage.focusRequest.removeListener(_focus);
    _addKeys.dispose();
    _setKeys.dispose();
    super.dispose();
  }

  void _focus() {
    if (mounted && _query.keys.isEmpty) _field.currentState?.openSearch();
  }

  /// 在浏览中查看 of a grid, a tag's 只在首页显示…: searched for, in place of the search.
  void _showFilter() {
    final f = widget.library.filterRequest.value;
    if (f == null || !mounted) return;
    widget.library.filterRequest.value = null;
    _setKeys.value = TokenQuery.keysFor(f);
  }

  /// From 浏览's cards: capsules added to what is searched for.
  void _searchRequested() {
    final keys = widget.library.searchRequest.value;
    if (keys == null || !mounted) return;
    widget.library.searchRequest.value = null;
    _setKeys.value = TokenQuery.adding(keys, _query.keys);
  }

  /// The cards' menus here narrow the search further.
  late final _menuHost = CardMenuHost(
    onlyAuthor: (key, display) => _setKeys.value = TokenQuery.adding(TokenQuery.keysFor(FeedFilter(author: key)), _query.keys),
    onlyLabel: (label) => _setKeys.value = TokenQuery.adding(TokenQuery.keysFor(FeedFilter(labels: [label])), _query.keys),
    addTerm: (term) => _addKeys.value = TokenQuery.termKey(term.toLowerCase()),
  );

  @override
  Widget build(BuildContext context) {
    final searched = _query.keys.isNotEmpty;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: CapsuleSearch(
          key: _field,
          inline: true,
          initialKeys: _query.keys,
          addKey: _addKeys,
          setKeys: _setKeys,
          folders: () => [for (final f in widget.library.folders?.folders ?? const <Folder>[]) (name: f.name, count: f.count)],
          onChanged: (q) {
            setState(() => _query = q);
            unawaited(_countResults());
          },
          resultCount: _editing && searched ? _count : null,
          onEditingChanged: (e) => setState(() => _editing = e),
          trailing: (keys) {
            // Material 3: nothing beside the field while editing (its ← and the tonal bar lead to
            // the results); on the results, Export
            if (searched && !_editing) {
              return SearchRoundButton(
                key: const ValueKey('searchExport'),
                tooltip: L('export.search.title'),
                icon: Icons.ios_share,
                dense: true,
                onPressed: () => exportSearchResult(context, _items, terms: _query.terms),
              );
            }
            return const SizedBox.shrink();
          },
          results: searched
              ? FeedCards(key: const ValueKey('searchResults'), library: widget.library, query: _query, menuHost: _menuHost, onItems: (items) => _items = items)
              : null,
        ),
      ),
    );
  }
}
