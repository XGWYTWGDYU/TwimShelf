import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import 'marks.dart';

Object? _ask(String question, [Map<String, Object?> what = const {}]) =>
    Core.search({'ask': question, ...what}, L10n.languageTag);

List<String> _strings(Object? list) => [for (final s in list as List) s as String];

/// A condition word of the search field, as the core lists it for the app's language
/// (core/src/search.rs).
class SearchKeyword {
  SearchKeyword._(Map<String, dynamic> j)
      : id = j['id'] as String,
        key = j['key'] as String,
        excludable = j['excludable'] as bool,
        word = j['word'] as String,
        aliases = _strings(j['aliases']);

  /// [key]: that of its capsule.
  final String id, key, word;
  final List<String> aliases;

  /// Whether it means something with a minus.
  final bool excludable;

  static List<SearchKeyword> _values = const [];
  static String? _language;
  static List<SearchKeyword> get values {
    if (_language != L10n.languageTag) {
      _values = [for (final k in _ask('conditions') as List) SearchKeyword._(k as Map<String, dynamic>)];
      _language = L10n.languageTag;
    }
    return _values;
  }

  // i18n-keys: search.kw.*
  String get hint => L('search.kw.$id.hint');
  String get excludeHint => L('search.kw.$id.exclude');

  String get symbol => switch (id) {
        'tags' => 'tag',
        'text' => 'text.quote',
        'author' => 'person',
        'mine' => 'person.crop.circle',
        'ai' => 'sparkles',
        'common' => 'checkmark.seal',
        'all' => 'circle.grid.2x2',
        'video' => 'video',
        'photo' => 'photo',
        'folder' => 'folder',
        'recent' => 'clock.badge.checkmark',
        'external' => 'square.and.arrow.down',
        'album' => 'photo.on.rectangle',
        'favorite' => 'star',
        'reviewed' => 'checkmark.circle',
        'unreviewed' => 'circle.dashed',
        'damaged' => 'exclamationmark.triangle',
        _ => 'magnifyingglass',
      };

  bool matchesPrefix(String q) => [word, ...aliases].any((s) => s.toLowerCase().startsWith(q));
}

/// One word of the text: as written, what it searches for, whether it has a minus.
typedef SearchWord = ({String written, String term, bool negated});

/// What a search asks for: its capsules (only conditions: 标签, 视频, 文件夹 旅行 …) and the
/// words typed beside them, which stay text in the field. What they mean is decided by the core,
/// the same for every app (core/src/search.rs); this is its answer.
class TokenQuery {
  factory TokenQuery({List<String> keys = const [], String text = ''}) =>
      keys.isEmpty && text.isEmpty ? _nothing : TokenQuery._(_ask('read', {'keys': keys, 'text': text}) as Map<String, dynamic>);

  /// A whole typed search (its conditions become capsules, the rest words).
  factory TokenQuery.parse(String text) => TokenQuery._(_ask('parse', {'text': text}) as Map<String, dynamic>);

  TokenQuery._(Map<String, dynamic> j)
      : keys = List.unmodifiable(_strings(j['keys'])),
        words = [for (final w in j['words'] as List) _word(w)],
        typed = _word(j['typed']),
        terms = List.unmodifiable(_strings(j['terms'])),
        scope = SearchScope.values.firstWhere((s) => s.wireValue == j['scope']),
        searchFields = SearchFields.fromJson(j['fields'] as Map<String, dynamic>),
        _filter = FeedFilter.fromJson(j['filter'] as Map<String, dynamic>),
        isContradictory = j['contradictory'] as bool;

  static final _nothing = TokenQuery._({
    'keys': <String>[],
    'words': <Object>[],
    'typed': {'written': '', 'term': '', 'negated': false},
    'terms': <String>[],
    'scope': 'both',
    'fields': {'tags': true, 'text': true, 'author': true},
    'filter': <String, dynamic>{},
    'contradictory': false,
  });

  static SearchWord _word(Object? w) {
    final j = w as Map<String, dynamic>;
    return (written: j['written'] as String, term: j['term'] as String, negated: j['negated'] as bool);
  }

  /// The whole search as keys: the capsules, then the words as "t:" keys, so a search can be
  /// handed around as one list.
  final List<String> keys;

  /// The finished words of the text, and the one being typed ('' when a space ended it).
  final List<SearchWord> words;
  final SearchWord typed;
  final List<String> terms;
  final SearchScope scope;
  final SearchFields searchFields;
  final FeedFilter _filter;

  /// It asks for something and its opposite: nothing can match, no need to ask.
  final bool isContradictory;

  bool get recent => _filter.recent_only;
  bool get favorite => _filter.favorite_only;

  /// The conditions on top of a page's own filter.
  FeedFilter filter({FeedFilter? over}) => over == null
      ? _filter
      : FeedFilter.fromJson((_ask('read', {'keys': keys, 'base': over.toJson()}) as Map<String, dynamic>)['filter'] as Map<String, dynamic>);

  /// Built even for a contradiction. The caller MUST return an empty result without calling
  /// Core.feed when isContradictory.
  FeedRequest request({FeedFilter? over, int? seed, bool newestFirst = false, bool wholePosts = false}) => FeedRequest(
        terms: terms,
        scope: scope,
        seed: seed,
        newest_first: newestFirst,
        fields: searchFields,
        filter: filter(over: over),
        whole_posts: wholePosts,
      );

  SearchMarks get marks => SearchMarks(terms: terms, fields: searchFields);

  /// What a filter asks for, as the capsules of the search field (there are no other filters:
  /// "only this author" is "名字 用户", "only this tag" is "标签名 标签", a folder "文件夹 名字").
  static List<String> keysFor(FeedFilter f) => _strings(_ask('keys_for', {'filter': f.toJson()}));

  /// [old] with the capsules of [added]: none twice, one folder (and one of 已认可 / 未认可) at a time.
  static List<String> adding(List<String> added, List<String> old) => _strings(_ask('add', {'keys': added, 'to': old}));

  static const pendingFolder = 'p:folder';
  static String termKey(String term) => 't:$term';
  static String folderKey(String name) => 'd:$name';
  static bool isExcluded(String key) => key.startsWith('-');

  /// "文件夹" (or "-文件夹") still waiting for its name.
  static bool isPendingFolder(String? key) => key == pendingFolder || key == '-$pendingFolder';

  /// Typed text after a space: every finished word that is a condition becomes a capsule (a word
  /// right after "文件夹" / "-文件夹" names the folder); the other words stay in the text, in
  /// order, and so does the word being typed. [existing] are the capsules already there.
  /// null when nothing became a capsule (the text is left as it is).
  static ({List<String> keys, String rest})? split(String text, {required List<String> existing}) {
    final s = _ask('split', {'keys': existing, 'text': text}) as Map<String, dynamic>?;
    return s == null ? null : (keys: _strings(s['keys']), rest: s['rest'] as String);
  }

  /// Keys split into conditions and words ("t:猫" → "猫", "-t:猫" → "-猫").
  static ({List<String> keys, List<String> words}) separate(List<String> keys) {
    if (keys.isEmpty) return (keys: const [], words: const []);
    final s = _ask('separate', {'keys': keys}) as Map<String, dynamic>;
    return (keys: _strings(s['keys']), words: _strings(s['words']));
  }

  /// [text] with [add] at the end as finished words (none twice); the word being typed is kept
  /// before them only when [keepTyped].
  static String appending(List<String> add, String text, {bool keepTyped = true}) =>
      add.isEmpty && text.isEmpty ? '' : _ask('append', {'add': add, 'text': text, 'keep_typed': keepTyped}) as String;

  /// The search written out as one would type it (for the history).
  static String written(List<String> keys, String text) => (_ask('write', {'keys': keys, 'text': text}) as String).trim();

  static String title(String key) {
    final bare = isExcluded(key) ? key.substring(1) : key;
    if (bare.startsWith('t:')) return bare.substring(2);
    if (bare.startsWith('d:')) return L('search.token.folder', [bare.substring(2)]);
    if (bare == pendingFolder) return L('search.token.folderPending');
    return SearchKeyword.values.where((k) => k.key == bare).firstOrNull?.word ?? bare;
  }

  static String spoken(String key) =>
      isExcluded(key) ? L('search.token.excluded', [title(key)]) : title(key);
}
