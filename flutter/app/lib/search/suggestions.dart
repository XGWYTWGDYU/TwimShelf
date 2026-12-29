import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import 'query.dart';

enum SuggestionKind { keyword, term, tag, folder, history, clearHistory, empty }

enum SuggestionTint { accent, folder, secondary, exclude }

/// One row under the search field: the core says which there are, in which order, and what the
/// field holds once one is chosen (core/src/search/suggest.rs); the words are the app's.
class SearchSuggestion {
  const SearchSuggestion({
    required this.id,
    required this.kind,
    required this.name,
    required this.label,
    this.detail,
    this.symbol,
    this.tint = SuggestionTint.accent,
    this.excluded = false,
    this.then,
  });

  factory SearchSuggestion._(Map<String, dynamic> j, String section) {
    final name = j['name'] as String;
    final excluded = j['excluded'] as bool;
    final then = j['then'] as Map<String, dynamic>?;
    final count = L('search.row.mediaCount', [j['count'] ?? 0]);
    final keyword = SearchKeyword.values.where((k) => j['kind'] == 'keyword' && k.id == name).firstOrNull;
    final (kind, label, detail, symbol, tint) = switch (j['kind']) {
      'keyword' => (
          SuggestionKind.keyword,
          excluded ? '−${keyword?.word}' : keyword?.word ?? name,
          excluded ? keyword?.excludeHint : keyword?.hint,
          keyword?.symbol,
          SuggestionTint.accent,
        ),
      'term' => (SuggestionKind.term, L(excluded ? 'search.row.exclude' : 'search.row.searchFor', [name]), null, 'magnifyingglass', SuggestionTint.accent),
      'tag' => (SuggestionKind.tag, excluded ? L('search.row.excludeTag', [name]) : name, count, 'tag', SuggestionTint.accent),
      'folder' => (
          SuggestionKind.folder,
          name,
          section == 'folders' && !excluded ? L('search.row.onlyFolder', [j['count']]) : count,
          'folder',
          SuggestionTint.folder,
        ),
      'history' => (SuggestionKind.history, name, null, 'clock.arrow.circlepath', SuggestionTint.secondary),
      'clear_history' => (SuggestionKind.clearHistory, L('search.clearHistory'), null, null, SuggestionTint.accent),
      'no_folders' => (SuggestionKind.empty, L('search.noFolders'), null, 'folder', SuggestionTint.accent),
      _ => (SuggestionKind.empty, L('search.noMatchingFolders'), null, 'folder', SuggestionTint.accent),
    };
    final minus = excluded && kind != SuggestionKind.empty;
    return SearchSuggestion(
      id: j['id'] as String,
      kind: kind,
      name: name,
      label: label,
      detail: detail,
      symbol: minus && kind != SuggestionKind.tag ? 'minus.circle' : symbol,
      tint: minus ? SuggestionTint.exclude : tint,
      excluded: excluded,
      then: then == null ? null : (keys: [for (final k in then['keys'] as List) k as String], text: then['text'] as String),
    );
  }

  final String id, label;

  /// The tag, folder or recent search it is about.
  final String name;
  final SuggestionKind kind;
  final String? detail, symbol;
  final SuggestionTint tint;
  final bool excluded;

  /// The field once this is chosen: its capsules and its text.
  final ({List<String> keys, String text})? then;
  bool get destructive => kind == SuggestionKind.clearHistory;
}

class SearchSuggestionSection {
  SearchSuggestionSection(this.id, List<SearchSuggestion> rows) : rows = List.unmodifiable(rows);
  final String id;
  String get title => switch (id) {
        'conditions' => L('search.section.conditions'),
        'exclude' => L('search.section.exclude'),
        'content' => L('search.section.content'),
        'folders' => L('search.section.folders'),
        'recent' => L('search.section.recent'),
        'pick_folder' => L('search.section.pickFolder'),
        _ => L('search.section.pickExcludedFolder'),
      };
  final List<SearchSuggestion> rows;
}

typedef SearchFolder = ({String name, int count});

/// [text] is all the text beside the capsules; the suggestions are for its word being typed.
List<SearchSuggestionSection> suggestionSections(String text, List<String> keys, {List<String> history = const []}) => [
      for (final s in Core.searchSuggest({'keys': keys, 'text': text, 'history': history}, L10n.languageTag))
        SearchSuggestionSection(s['id'] as String, [for (final r in s['rows'] as List) SearchSuggestion._(r as Map<String, dynamic>, s['id'] as String)]),
    ];

/// The library's tags and folders, read again for the suggestions (as the field opens).
Future<void> reloadSuggestions() async {
  final language = L10n.languageTag;
  await coreRunAsync(() => Core.searchSuggest({'reload': true}, language));
}
