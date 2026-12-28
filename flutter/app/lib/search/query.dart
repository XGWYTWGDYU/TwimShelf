import 'package:characters/characters.dart';
import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import 'marks.dart';

enum SearchField { tags, text, author }

enum SearchKeyword {
  tags('tags', 'f:tags', 'tag'),
  text('text', 'f:text', 'text.quote'),
  author('author', 'f:author', 'person'),
  mine('mine', 's:mine', 'person.crop.circle'),
  ai('ai', 's:ai', 'sparkles'),
  common('common', 's:common', 'checkmark.seal'),
  all('all', 's:both', 'circle.grid.2x2'),
  video('video', 'k:video', 'video'),
  photo('photo', 'k:photo', 'photo'),
  folder('folder', 'p:folder', 'folder'),
  recent('recent', 'r:recent', 'clock.badge.checkmark'),
  external('external', 'x:external', 'square.and.arrow.down'),
  // only media from the photo library; favorited; with / without a tag you added or approved; damaged
  album('album', 'a:album', 'photo.on.rectangle'),
  favorite('favorite', 'fav:favorite', 'star'),
  reviewed('reviewed', 'v:reviewed', 'checkmark.circle'),
  unreviewed('unreviewed', 'v:unreviewed', 'circle.dashed'),
  damaged('damaged', 'b:damaged', 'exclamationmark.triangle');

  const SearchKeyword(this.id, this.key, this.symbol);
  final String id, key, symbol;
  // i18n-keys: search.kw.*
  String _localized(String suffix) {
    final key = 'search.kw.$id.$suffix';
    return L(key);
  }

  String get word => _localized('word');
  List<String> get aliases =>
      _localized('aliases')
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
  String get hint => _localized('hint');
  String get excludeHint => _localized('exclude');
  /// 全部, 相册, 已认可 / 未认可 (each the other's opposite) and 损坏 mean nothing with a minus.
  bool get excludable => !const {all, album, reviewed, unreviewed, damaged}.contains(this);
  bool matchesPrefix(String q) =>
      [word, ...aliases].any((s) => s.toLowerCase().startsWith(q));
  static SearchKeyword? from(String value) {
    final q = value.trim().toLowerCase();
    if (q.isEmpty) return null;
    for (final keyword in values) {
      if ([keyword.word, ...keyword.aliases].any((s) => s.toLowerCase() == q)) {
        return keyword;
      }
    }
    return null;
  }
}

/// What a search asks for: its capsules (only conditions: 标签, 视频, 文件夹 旅行 …) and the
/// words typed beside them, which stay text in the field. [keys] carries both, the words as
/// "t:" keys ([keysWithText]), so a search can be handed around as one list.
/// Encoded capsules are stable across locale changes. Recognition of newly typed
/// condition words uses only the CURRENT catalog, as in SearchQuery.swift.
class TokenQuery {
  TokenQuery({List<String> keys = const []}) : keys = List.unmodifiable(keys) {
    for (var key in keys) {
      final excluded = isExcluded(key);
      if (excluded) key = key.substring(1);
      if (key.startsWith('f:')) {
        for (final f in SearchField.values) {
          if (key == 'f:${f.name}') {
            (excluded ? _excludedFields : _fields).add(f);
          }
        }
      } else if (key.startsWith('s:')) {
        for (final s in SearchScope.values) {
          if (key == 's:${s.wireValue}' &&
              (!excluded || s != SearchScope.both)) {
            (excluded ? _excludedScopes : _scopes).add(s);
          }
        }
      } else if (key.startsWith('t:')) {
        final term = key.substring(2).toLowerCase();
        final target = excluded ? _excludedTerms : _terms;
        if ((!excluded || term.isNotEmpty) && !target.contains(term)) {
          target.add(term);
        }
      } else if (key.startsWith('d:')) {
        final name = key.substring(2);
        if (excluded) {
          if (!_excludedFolders.contains(name)) _excludedFolders.add(name);
        } else {
          _folder = name;
        }
      } else if (key == 'r:recent') {
        if (excluded) {
          _excludeRecent = true;
        } else {
          _recent = true;
        }
      } else if (key == 'x:external') {
        if (excluded) {
          _excludeExternal = true;
        } else {
          _external = true;
        }
      } else if (key.startsWith('k:')) {
        for (final kind in MediaKind.values) {
          if (key == 'k:${kind.wireValue}') {
            (excluded ? _excludedKinds : _kinds).add(kind);
          }
        }
      } else if (!excluded && key == 'a:album') {
        _album = true;
      } else if (key == 'fav:favorite') {
        if (excluded) {
          _excludeFavorite = true;
        } else {
          _favorite = true;
        }
      } else if (!excluded && key == 'v:reviewed') {
        _reviews.add(ReviewFilter.reviewed);
      } else if (!excluded && key == 'v:unreviewed') {
        _reviews.add(ReviewFilter.unreviewed);
      } else if (!excluded && key == 'b:damaged') {
        _damaged = true;
      }
    }
  }

  /// What a filter asks for, as the capsules of the search field (there are no other filters:
  /// "only this author" is "名字 用户", "only this tag" is "标签名 标签", a folder "文件夹 名字").
  static List<String> keysFor(FeedFilter f) {
    final k = <String>[];
    final author = f.author?.trim() ?? '';
    if (author.isNotEmpty) {
      k.addAll([termKey(author.replaceFirst(RegExp('^@+'), '').toLowerCase()), SearchKeyword.author.key]);
    }
    final labels = f.labels.map((l) => l.trim().toLowerCase()).where((l) => l.isNotEmpty).toList();
    if (labels.isNotEmpty) k.addAll([...labels.map(termKey), SearchKeyword.tags.key]);
    if (f.folder != null && f.folder!.isNotEmpty) k.add(folderKey(f.folder!));
    k.addAll(f.exclude_folders.where((n) => n.isNotEmpty).map((n) => '-${folderKey(n)}'));
    if (f.kind != null) k.add(f.kind == MediaKind.video ? SearchKeyword.video.key : SearchKeyword.photo.key);
    if (f.recent_only) k.add(SearchKeyword.recent.key);
    if (f.loose_only) k.add(SearchKeyword.external.key);
    if (f.album_only) k.add(SearchKeyword.album.key);
    if (f.favorite_only) k.add(SearchKeyword.favorite.key);
    if (f.exclude_favorite) k.add('-${SearchKeyword.favorite.key}');
    if (f.review == ReviewFilter.reviewed) k.add(SearchKeyword.reviewed.key);
    if (f.review == ReviewFilter.unreviewed) k.add(SearchKeyword.unreviewed.key);
    if (f.bad_only) k.add(SearchKeyword.damaged.key);
    return k;
  }

  /// [old] with the capsules of [added]: none twice, one folder (and one of 已认可 / 未认可) at a time.
  static List<String> adding(List<String> added, List<String> old) {
    final out = [...old];
    for (final key in added) {
      if (out.contains(key)) continue;
      if (key.startsWith('d:')) out.removeWhere((k) => k.startsWith('d:'));
      if (key.startsWith('v:')) out.removeWhere((k) => k.startsWith('v:'));
      out.add(key);
    }
    return out;
  }
  /// The capsules and the words of [text] beside them.
  factory TokenQuery.withText(List<String> keys, String text) =>
      TokenQuery(keys: keysWithText(keys, text));

  /// A whole typed search (its conditions become capsules, the rest words).
  factory TokenQuery.parse(String text) {
    final s = split('$text ', existing: const []);
    return s == null ? TokenQuery.withText(const [], text) : TokenQuery.withText(s.keys, s.rest);
  }
  final List<String> keys;
  final _fields = <SearchField>{}, _excludedFields = <SearchField>{};
  final _scopes = <SearchScope>{}, _excludedScopes = <SearchScope>{};
  final _kinds = <MediaKind>{}, _excludedKinds = <MediaKind>{};
  final _terms = <String>[],
      _excludedTerms = <String>[],
      _excludedFolders = <String>[];
  String? _folder;
  final _reviews = <ReviewFilter>{};
  bool _album = false, _damaged = false;
  bool _favorite = false, _excludeFavorite = false;
  bool _recent = false,
      _external = false,
      _excludeRecent = false,
      _excludeExternal = false;
  List<String> get terms => List.unmodifiable(_terms);
  bool get recent => _recent;
  bool get favorite => _favorite;
  String? get folder => _folder;
  Set<MediaKind> get allowedKinds =>
      (_kinds.isEmpty ? MediaKind.values.toSet() : _kinds).difference(
        _excludedKinds,
      );
  MediaKind? get kind => allowedKinds.length == 1 ? allowedKinds.single : null;
  SearchScope get scope {
    if (_scopes.contains(SearchScope.common)) return SearchScope.common;
    if (_scopes.containsAll([SearchScope.mine, SearchScope.ai])) {
      return SearchScope.both;
    }
    if (_scopes.contains(SearchScope.mine)) return SearchScope.mine;
    if (_scopes.contains(SearchScope.ai)) return SearchScope.ai;
    return SearchScope.both;
  }

  SearchFields get searchFields {
    final tagsOnly = _scopes.difference({SearchScope.both}).isNotEmpty;
    return SearchFields(
      tags:
          (_fields.isEmpty || _fields.contains(SearchField.tags)) &&
          !_excludedFields.contains(SearchField.tags),
      text:
          (_fields.isEmpty ? !tagsOnly : _fields.contains(SearchField.text)) &&
          !_excludedFields.contains(SearchField.text),
      author:
          (_fields.isEmpty
              ? !tagsOnly
              : _fields.contains(SearchField.author)) &&
          !_excludedFields.contains(SearchField.author),
    );
  }

  /// With no words to find, what the field and tag-origin capsules alone ask for (the core's
  /// `FeedFilter::require`, as in SearchQuery.swift): 标签 / 贴文 / 用户 something in those
  /// fields, 我的 / AI / 共同 / 全部 (also with a minus) a tag that counts. null: nothing of the
  /// kind (the other conditions narrow the media without words anyway).
  SearchFields? get require {
    if (_terms.isNotEmpty) return null;
    if (_fields.isNotEmpty) return searchFields;
    if (_scopes.isNotEmpty || _excludedScopes.isNotEmpty) {
      return SearchFields(tags: !_excludedFields.contains(SearchField.tags), text: false, author: false);
    }
    return null;
  }

  List<int>? get origins {
    if (_excludedScopes.isEmpty) return null;
    final mask = switch (scope) {
      SearchScope.common => 4,
      SearchScope.mine => 1,
      SearchScope.ai => 2,
      SearchScope.both => 3,
    };
    return [1, 2, 3]
        .where(
          (o) =>
              (mask == 4 ? o == 3 : o & mask & 3 != 0) &&
              !(_excludedScopes.contains(SearchScope.mine) && o & 1 != 0) &&
              !(_excludedScopes.contains(SearchScope.ai) && o & 2 != 0) &&
              !(_excludedScopes.contains(SearchScope.common) && o == 3),
        )
        .toList();
  }

  bool get isContradictory {
    final f = searchFields;
    return allowedKinds.isEmpty ||
        _reviews.length > 1 ||
        (_recent && _excludeRecent) ||
        (_external && _excludeExternal) ||
        (_favorite && _excludeFavorite) ||
        (_folder != null && _excludedFolders.contains(_folder)) ||
        (_terms.isNotEmpty && !f.tags && !f.text && !f.author);
  }

  FeedFilter filter({FeedFilter? over}) {
    final json = (over ?? FeedFilter()).toJson();
    if (_album) json['album_only'] = true;
    if (_favorite) json['favorite_only'] = true;
    if (_damaged) json['bad_only'] = true;
    if (_reviews.length == 1) json['review'] = _reviews.single.wireValue;
    if (_folder != null) json['folder'] = _folder;
    if (_recent) json['recent_only'] = true;
    if (_external) json['loose_only'] = true;
    if (kind != null) json['kind'] = kind!.wireValue;
    final fields = searchFields;
    if (fields.tags || fields.text || fields.author) {
      json['exclude_terms'] = _excludedTerms;
    }
    json.addAll({
      'origins': origins,
      'exclude_folders': _excludedFolders,
      'exclude_recent': _excludeRecent,
      'exclude_loose': _excludeExternal,
      'exclude_favorite': _excludeFavorite || (json['exclude_favorite'] == true),
      'require': require?.toJson(),
    });
    return FeedFilter.fromJson(json);
  }

  /// As Swift does, builds the request even for a contradiction. The caller MUST
  /// return an empty result without calling Core.feed when isContradictory.
  FeedRequest request({
    FeedFilter? over,
    int? seed,
    bool newestFirst = false,
    bool wholePosts = false,
  }) => FeedRequest(
    terms: terms,
    scope: scope,
    seed: seed,
    newest_first: newestFirst,
    fields: searchFields,
    filter: filter(over: over),
    whole_posts: wholePosts,
  );
  SearchMarks get marks => SearchMarks(terms: terms, fields: searchFields);
  static const pendingFolder = 'p:folder';
  static const minusSigns = {
    '-',
    '\uFF0D',
    '\u2212',
    '\u2013',
  }; // i18n-exempt: parser input characters, not UI text
  static String termKey(String term) => 't:$term';
  static String folderKey(String name) => 'd:$name';
  static bool isExcluded(String key) => key.startsWith('-');
  static String? negated(String word) =>
      word.length > 1 && minusSigns.contains(word[0])
      ? word.substring(1)
      : null;
  /// The separators between words (half and full width spaces, line breaks, tabs).
  static const separators = {' ', '\u3000', '\n', '\t'};
  /// Quotes keep words together as one ("long hair", -"long hair").
  static const quoteMarks = {'"', '\u201C', '\u201D'};

  /// The words of a text, in order, as written (a quoted one with its quotes and spaces).
  static List<String> words(String text) {
    final out = <String>[];
    var cur = StringBuffer();
    var inQuote = false;
    for (final c in text.characters) {
      if (quoteMarks.contains(c)) {
        inQuote = !inQuote;
        cur.write(c);
        continue;
      }
      if (!inQuote && separators.contains(c)) {
        if (cur.isNotEmpty) out.add(cur.toString());
        cur = StringBuffer();
        continue;
      }
      cur.write(c);
    }
    if (cur.isNotEmpty) out.add(cur.toString());
    return out;
  }

  /// What a written word searches for: without its quotes.
  static String term(String word) => word.characters.where((c) => !quoteMarks.contains(c)).join().trim();

  /// A word as written in the text: in quotes when it has spaces, its minus outside them.
  static String quoted(String w) {
    if (w.characters.any(quoteMarks.contains) || !w.characters.any(separators.contains)) return w;
    final r = negated(w);
    return r != null ? '-"$r"' : '"$w"';
  }

  /// The word being typed: the last word unless a space ended it ('' then); inside an open quote
  /// all of the quoted word so far. Always the end of [text].
  static String typedWord(String text) {
    if (text.isEmpty) return '';
    final openQuote = text.characters.where(quoteMarks.contains).length.isOdd;
    if (separators.contains(text.characters.last) && !openQuote) return '';
    final w = words(text);
    return w.isEmpty ? '' : w.last;
  }

  /// The capsule a finished word becomes: a condition (with a minus, one that can be taken
  /// away), or null for a word to search for, which stays text.
  static String? conditionKey(String word) {
    if (word.characters.any(quoteMarks.contains)) return null;
    final rest = negated(word);
    if (rest != null) {
      final keyword = SearchKeyword.from(rest);
      return keyword != null && keyword.excludable ? '-${keyword.key}' : null;
    }
    return SearchKeyword.from(word)?.key;
  }

  /// Typed text after a space: every finished word that is a condition becomes a capsule (a word
  /// right after "文件夹" / "-文件夹" names the folder); the other words stay in the text, in
  /// order, and so does the word being typed. [existing] are the capsules already there.
  /// null when nothing became a capsule (the text is left as it is).
  static ({List<String> keys, String rest})? split(String text, {required List<String> existing}) {
    final chars = text.characters.toList();
    var last = -1;
    for (var i = chars.length - 1; i >= 0; i--) {
      if (separators.contains(chars[i])) { last = i; break; }
    }
    if (last < 0) return null;
    final done = words(chars.sublist(0, last).join());
    final unfinished = chars.sublist(last + 1).join();
    var keys = [...existing];
    final kept = <String>[];
    var made = false;
    for (final w in done) {
      final p = keys.isEmpty ? null : keys.last;
      if (p == pendingFolder || p == '-$pendingFolder') {
        final name = term(p == pendingFolder ? w : (negated(w) ?? w));
        keys.removeLast();
        keys = adding(['${p == pendingFolder ? '' : '-'}${folderKey(name)}'], keys);
        made = true;
      } else {
        final k = conditionKey(w);
        if (k != null) {
          if (!keys.contains(k)) keys.add(k);
          made = true;
        } else {
          kept.add(w);
        }
      }
    }
    if (!made) return null;
    return (keys: List.unmodifiable(keys), rest: kept.map((w) => '$w ').join() + unfinished);
  }

  /// Keys split into conditions and words ("t:猫" → "猫", "-t:猫" → "-猫").
  static ({List<String> keys, List<String> words}) separate(List<String> keys) {
    final conds = <String>[], ws = <String>[];
    for (final k in keys) {
      if (k.startsWith('t:')) {
        ws.add(k.substring(2));
      } else if (k.startsWith('-t:')) {
        ws.add('-${k.substring(3)}');
      } else {
        conds.add(k);
      }
    }
    return (keys: conds, words: ws);
  }

  /// The search as keys alone: the capsules, then the words of [text] as "t:" keys.
  static List<String> keysWithText(List<String> keys, String text) => [
    ...keys,
    for (final w in words(text))
      if (negated(w) case final r?)
        if (term(r).isNotEmpty) '-${termKey(term(r))}' else ...[]
      else if (!minusSigns.contains(w) && term(w).isNotEmpty)
        termKey(term(w)),
  ];

  /// [text] with [add] at the end as finished words (none twice); the word being typed is kept
  /// before them only when [keepTyped].
  static String appending(List<String> add, String text, {bool keepTyped = true}) {
    final have = words(keepTyped ? text : text.substring(0, text.length - typedWord(text).length));
    for (final w in add.map(quoted)) {
      if (term(w).isEmpty) continue;
      if (have.any((h) => term(h).toLowerCase() == term(w).toLowerCase() && (negated(h) == null) == (negated(w) == null))) continue;
      have.add(w);
    }
    return have.map((w) => '$w ').join();
  }

  /// [text] with the word being typed replaced by [word], finished.
  static String replacingTyped(String text, String word) => appending([word], text, keepTyped: false);

  /// [text] with the word [old] (and "-old") renamed, or null when it is not there.
  static String? renaming(String old, String to, String text) {
    final o = old.toLowerCase();
    var found = false;
    final out = words(text).map((w) {
      final r = negated(w);
      if (r != null && term(r).toLowerCase() == o) { found = true; return quoted('-$to'); }
      if (term(w).toLowerCase() == o) { found = true; return quoted(to); }
      return w;
    }).toList();
    return found ? out.map((w) => '$w ').join() : null;
  }

  static String title(String key) {
    final bare = isExcluded(key) ? key.substring(1) : key;
    if (bare.startsWith('t:')) return bare.substring(2);
    if (bare.startsWith('d:')) {
      return L('search.token.folder', [bare.substring(2)]);
    }
    if (bare == pendingFolder) return L('search.token.folderPending');
    for (final keyword in SearchKeyword.values) {
      if (keyword.key == bare) return keyword.word;
    }
    return bare;
  }

  static String spoken(String key) =>
      isExcluded(key) ? L('search.token.excluded', [title(key)]) : title(key);
}
