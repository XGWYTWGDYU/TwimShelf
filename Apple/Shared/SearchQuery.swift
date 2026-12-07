import Foundation
import SwiftUI

/// One part of a post a search term can match.
enum SearchField: String, CaseIterable { case tags, text, author }

/// A condition word of the token style.
enum SearchKeyword: Hashable {
    case field(SearchField)
    case scope(SearchScope)
    /// Only "最近添加" posts.
    case recent
    /// Only media imported from outside (散装: loose ZIPs and the share extension).
    case external
    /// "文件夹": the next word is a folder's name (until then a pending capsule).
    case folder
    /// "视频" / "照片": only that kind of media.
    case media(MediaKind)
    /// "相册": only media brought in from the photo library (the share extension's 从相册导入).
    case album
    /// "收藏": only favorited media.
    case favorite
    /// "已认可" / "未认可": media with / without a tag you added or approved.
    case review(ReviewFilter)
    /// "损坏": only damaged or missing media.
    case damaged

    struct Info { let word: String; let aliases: [String]; let symbol: String; let hint: String; let excludeHint: String }

    static let all: [SearchKeyword] = [.field(.tags), .field(.text), .field(.author), .scope(.mine), .scope(.ai), .scope(.common), .scope(.both), .media(.video), .media(.photo), .folder, .recent, .external, .album, .favorite, .review(.reviewed), .review(.unreviewed), .damaged]

    /// The catalog name of the keyword ("search.kw.<id>.word", ".aliases", ".hint", ".exclude").
    var id: String {
        switch self {
        case .field(let f): f.rawValue
        case .scope(let s): s == .both ? "all" : s.rawValue
        case .recent: "recent"
        case .external: "external"
        case .folder: "folder"
        case .media(let k): k.rawValue
        case .album: "album"
        case .favorite: "favorite"
        case .review(let r): r.rawValue
        case .damaged: "damaged"
        }
    }

    var symbol: String {
        switch self {
        case .field(.tags): "tag"
        case .field(.text): "text.quote"
        case .field(.author): "person"
        case .scope(.mine): "person.crop.circle"
        case .scope(.ai): "sparkles"
        case .scope(.common): "checkmark.seal"
        case .scope(.both): "circle.grid.2x2"
        case .media(.video): "video"
        case .media(.photo): "photo"
        case .folder: "folder"
        case .recent: "clock.badge.checkmark"
        case .external: "square.and.arrow.down"
        case .album: "photo.on.rectangle"
        case .favorite: "star"
        case .review(.unreviewed): "circle.dashed"
        case .review: "checkmark.circle"
        case .damaged: "exclamationmark.triangle"
        }
    }

    // i18n-keys: search.kw.*
    var info: Info {
        let base = "search.kw." + id
        let aliases = L(base + ".aliases").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return Info(word: L(base + ".word"), aliases: aliases, symbol: symbol, hint: L(base + ".hint"), excludeHint: L(base + ".exclude"))
    }

    /// "全部" means nothing with a minus; neither do 相册, 已认可 / 未认可 (the other one is the
    /// opposite) and 损坏. The other conditions do.
    var excludable: Bool {
        switch self {
        case .scope(.both), .album, .review, .damaged: false
        default: true
        }
    }

    /// The keyword a typed word stands for (its word or an alias in the app's language, any case).
    static func from(_ word: String) -> SearchKeyword? {
        let w = word.trimmingCharacters(in: .whitespaces).lowercased()
        guard !w.isEmpty else { return nil }
        return all.first { kw in let i = kw.info; return ([i.word] + i.aliases).contains { $0.lowercased() == w } }
    }

    /// Stored in a token's representedObject.
    var key: String {
        switch self {
        case .field(let f): "f:" + f.rawValue
        case .scope(let s): "s:" + s.rawValue
        case .recent: "r:recent"
        case .external: "x:external"
        case .folder: TokenQuery.pendingFolder
        case .media(let k): "k:" + k.rawValue
        case .album: "a:album"
        case .favorite: "fav:favorite"
        case .review(let r): "v:" + r.rawValue
        case .damaged: "b:damaged"
        }
    }
}

/// What a token search field asks for: its capsules (only conditions: 标签, 视频, 文件夹 旅行 …)
/// and the words typed beside them. Conditions apply to the whole search; every word must match
/// (as with several search terms). Written with a minus, a condition capsule ("-用户",
/// "-文件夹 旅行") excludes what it stands for, a word ("-猫") the media containing it (see
/// `searchFields`, `origins`, `kind`). Words stay text in the field; older searches may still
/// carry them as "t:" keys, which read the same.
struct TokenQuery: Equatable {
    var fields: Set<SearchField> = []
    var scopes: Set<SearchScope> = []
    var terms: [String] = []
    var folder: String?
    var recent = false
    var external = false
    /// 视频 / 照片 capsules: one of them narrows to that kind; both (or none) mean no limit.
    var kinds: Set<MediaKind> = []
    // written with a minus
    var excludedTerms: [String] = []
    var excludedFields: Set<SearchField> = []
    var excludedScopes: Set<SearchScope> = []
    var excludedKinds: Set<MediaKind> = []
    var excludedFolders: [String] = []
    var excludeRecent = false
    var excludeExternal = false
    var album = false
    var favorite = false
    var excludeFavorite = false
    /// 已认可 / 未认可 (both: nothing can match).
    var reviews: Set<ReviewFilter> = []
    var damaged = false

    static let pendingFolder = "p:folder"
    /// The prefix of a capsule written with a minus: "-t:猫", "-f:author", "-d:旅行".
    static let minus = "-"
    static func termKey(_ t: String) -> String { "t:" + t }
    static func folderKey(_ name: String) -> String { "d:" + name }
    /// The minus signs a word may start with (a full-width one from a Chinese keyboard too).
    static let minusSigns: Set<Character> = ["-", "－", "−", "–"]   // i18n-exempt: characters the parser recognizes, not text

    /// The kinds of media searched: one, or nil for both. (Empty `allowedKinds` = none.)
    var allowedKinds: Set<MediaKind> { (kinds.isEmpty ? [.photo, .video] : kinds).subtracting(excludedKinds) }
    var kind: MediaKind? { allowedKinds.count == 1 ? allowedKinds.first : nil }

    /// Where the words are looked for. No field capsule = everywhere (tags, post text, authors);
    /// a field capsule (标签 / 贴文 / 用户) limits it to those. 我的 / AI / 共同 are about who
    /// added a tag, so with only those it is tags. 文件夹 / 最近 / 外部导入 only narrow which
    /// posts are searched (as do 视频 / 照片, which narrow the kind of media) and keep the default.
    /// A field with a minus ("-用户") is taken away from whichever of these applies.
    var searchFields: SearchFields {
        var f: SearchFields
        if fields.isEmpty {
            f = scopes.subtracting([.both]).isEmpty ? SearchFields(tags: true, text: true, author: true) : SearchFields(tags: true, text: false, author: false)
        } else {
            f = SearchFields(tags: fields.contains(.tags), text: fields.contains(.text), author: fields.contains(.author))
        }
        if excludedFields.contains(.tags) { f.tags = false }
        if excludedFields.contains(.text) { f.text = false }
        if excludedFields.contains(.author) { f.author = false }
        return f
    }

    /// With no words to find, what the field and tag-origin capsules alone ask for (the core's
    /// `FeedFilter::require`): 标签 / 贴文 / 用户 something in those fields, 我的 / AI / 共同 /
    /// 全部 (also with a minus) a tag that counts. nil: nothing of the kind (the other conditions
    /// narrow the media without words anyway).
    var require: SearchFields? {
        guard terms.isEmpty else { return nil }
        if !fields.isEmpty { return searchFields }
        if !scopes.isEmpty || !excludedScopes.isEmpty { return SearchFields(tags: !excludedFields.contains(.tags), text: false, author: false) }
        return nil
    }

    /// "共同" wins (the narrowest); "我的" with "AI" is either; none = either.
    var scope: SearchScope {
        if scopes.contains(.common) { return .common }
        if scopes.contains(.mine) && scopes.contains(.ai) { return .both }
        if scopes.contains(.mine) { return .mine }
        if scopes.contains(.ai) { return .ai }
        return .both
    }

    /// Which tag origins count when a scope has a minus (`rules::origins_for` in the core):
    /// 1 = only mine, 2 = only the AI's, 3 = both together. nil: the scope decides alone.
    var origins: [UInt8]? {
        guard !excludedScopes.isEmpty else { return nil }
        let mask: UInt8 = scope == .common ? 4 : scope == .mine ? 1 : scope == .ai ? 2 : 3
        return [UInt8(1), 2, 3].filter { o in
            let allowed = mask == 4 ? o == 3 : (o & mask & 3) != 0
            return allowed && !(excludedScopes.contains(.mine) && o & 1 != 0) && !(excludedScopes.contains(.ai) && o & 2 != 0) && !(excludedScopes.contains(.common) && o == 3)
        }
    }

    /// The search asks for something and its opposite (视频 -视频, 最近 -最近, a folder and the
    /// same folder with a minus, words to find with every field taken away): nothing can match.
    var isContradictory: Bool {
        let f = searchFields
        return allowedKinds.isEmpty || (recent && excludeRecent) || (external && excludeExternal) || (favorite && excludeFavorite) || reviews.count > 1
            || (folder.map { excludedFolders.contains($0) } ?? false)
            || (!terms.isEmpty && !f.tags && !f.text && !f.author)
    }

    /// The conditions of the capsules on top of a page's own filter (a grid's folder or kind).
    func filter(over base: FeedFilter) -> FeedFilter {
        var f = base
        if album { f.albumOnly = true }
        if favorite { f.favoriteOnly = true }
        if damaged { f.badOnly = true }
        if reviews.count == 1, let r = reviews.first { f.review = r }
        if let d = folder { f.folder = d }
        if recent { f.recentOnly = true }
        if external { f.looseOnly = true }
        if let k = kind { f.kind = k }
        let fl = searchFields
        // a minus-word with every field taken away has nowhere to be found: it excludes nothing
        if fl.tags || fl.text || fl.author { f.excludeTerms = excludedTerms }
        f.origins = origins
        f.excludeFolders = excludedFolders
        f.excludeRecent = excludeRecent
        f.excludeLoose = excludeExternal
        if excludeFavorite { f.excludeFavorite = true }
        f.require = require
        return f
    }

    /// What the cards highlight: the words, only in the fields searched.
    var marks: SearchMarks { SearchMarks(terms: terms, fields: searchFields) }

    /// Reads the capsules of a field.
    init(keys: [String]) {
        for k in keys {
            if k.hasPrefix(Self.minus) { exclude(String(k.dropFirst())); continue }
            if k.hasPrefix("f:"), let f = SearchField(rawValue: String(k.dropFirst(2))) { fields.insert(f) }
            else if k.hasPrefix("s:"), let s = SearchScope(rawValue: String(k.dropFirst(2))) { scopes.insert(s) }
            else if k.hasPrefix("t:") { let t = String(k.dropFirst(2)).lowercased(); if !terms.contains(t) { terms.append(t) } }
            else if k.hasPrefix("d:") { folder = String(k.dropFirst(2)) }
            else if k == "r:recent" { recent = true }
            else if k == "x:external" { external = true }
            else if k.hasPrefix("k:"), let m = MediaKind(rawValue: String(k.dropFirst(2))) { kinds.insert(m) }
            else if k == "a:album" { album = true }
            else if k == "fav:favorite" { favorite = true }
            else if k.hasPrefix("v:"), let r = ReviewFilter(rawValue: String(k.dropFirst(2))), r != .any { reviews.insert(r) }
            else if k == "b:damaged" { damaged = true }
        }
    }
    init() {}

    /// Reads the capsules and the text beside them (each word one to find, "-猫" one to leave out).
    init(keys: [String], text: String) {
        self.init(keys: keys)
        for w in Self.words(text) {
            if let rest = Self.negated(w) { let t = Self.term(rest); if !t.isEmpty { exclude(Self.termKey(t)) } }
            else if !(w.count == 1 && Self.minusSigns.contains(w.first!)) {
                let t = Self.term(w).lowercased()
                if !t.isEmpty, !terms.contains(t) { terms.append(t) }
            }
        }
    }

    /// What a filter asks for, as the capsules of the search field (there are no other filters:
    /// "only this author" is "名字 用户", "only this tag" is "标签名 标签", a folder is "文件夹 名字").
    static func keys(for f: FeedFilter) -> [String] {
        var k: [String] = []
        if let a = f.author?.trimmingCharacters(in: .whitespaces), !a.isEmpty {
            k += [termKey(String(a.drop { $0 == "@" }).lowercased()), SearchKeyword.field(.author).key]
        }
        let labels = f.labels.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if !labels.isEmpty { k += labels.map(termKey) + [SearchKeyword.field(.tags).key] }
        if let d = f.folder, !d.isEmpty { k.append(folderKey(d)) }
        k += f.excludeFolders.filter { !$0.isEmpty }.map { minus + folderKey($0) }
        if let m = f.kind { k.append(SearchKeyword.media(m).key) }
        if f.recentOnly { k.append(SearchKeyword.recent.key) }
        if f.looseOnly { k.append(SearchKeyword.external.key) }
        if f.albumOnly { k.append(SearchKeyword.album.key) }
        if f.favoriteOnly { k.append(SearchKeyword.favorite.key) }
        if f.excludeFavorite { k.append(minus + SearchKeyword.favorite.key) }
        if f.review != .any { k.append(SearchKeyword.review(f.review).key) }
        if f.badOnly { k.append(SearchKeyword.damaged.key) }
        return k
    }

    /// `old` with the capsules of `new` added: none twice, and one folder at a time (a new folder
    /// takes the place of the one searched).
    static func adding(_ new: [String], to old: [String]) -> [String] {
        var out = old
        for key in new where !out.contains(key) {
            if key.hasPrefix("d:") { out.removeAll { $0.hasPrefix("d:") } }
            if key.hasPrefix("v:") { out.removeAll { $0.hasPrefix("v:") } }
            out.append(key)
        }
        return out
    }

    private mutating func exclude(_ k: String) {
        if k.hasPrefix("f:"), let f = SearchField(rawValue: String(k.dropFirst(2))) { excludedFields.insert(f) }
        else if k.hasPrefix("s:"), let s = SearchScope(rawValue: String(k.dropFirst(2))), s != .both { excludedScopes.insert(s) }
        else if k.hasPrefix("t:") { let t = String(k.dropFirst(2)).lowercased(); if !t.isEmpty, !excludedTerms.contains(t) { excludedTerms.append(t) } }
        else if k.hasPrefix("d:") { let n = String(k.dropFirst(2)); if !excludedFolders.contains(n) { excludedFolders.append(n) } }
        else if k == "r:recent" { excludeRecent = true }
        else if k == "x:external" { excludeExternal = true }
        else if k == "fav:favorite" { excludeFavorite = true }
        else if k.hasPrefix("k:"), let m = MediaKind(rawValue: String(k.dropFirst(2))) { excludedKinds.insert(m) }
    }

    /// The word without its minus, when it is written with one ("-猫" → "猫"; a lone "-" is a word).
    static func negated(_ w: String) -> String? {
        guard let c = w.first, minusSigns.contains(c), w.count > 1 else { return nil }
        return String(w.dropFirst())
    }

    /// The capsule key of one finished word: a condition, a word to search for, either with a
    /// minus. `after` is the key before it (a word right after "文件夹" names the folder).
    static func key(for word: String, after previous: String?) -> String {
        if previous == pendingFolder { return folderKey(word) }
        if previous == minus + pendingFolder { return minus + folderKey(negated(word) ?? word) }
        if let rest = negated(word) {
            if let kw = SearchKeyword.from(rest), kw.excludable { return minus + kw.key }
            return minus + termKey(rest.lowercased())
        }
        return SearchKeyword.from(word)?.key ?? termKey(word)
    }

    /// The separators between words (half and full width spaces, line breaks, tabs).
    static let separators: Set<Character> = [" ", "\u{3000}", "\n", "\t"]

    /// Quotes keep words together as one ("long hair", -"long hair").
    static let quoteMarks: Set<Character> = ["\"", "\u{201C}", "\u{201D}"]

    /// The words of a text, in order, as written (a quoted one with its quotes and spaces).
    static func words(_ text: String) -> [String] {
        var out: [String] = [], cur = "", inQuote = false
        for c in text {
            if quoteMarks.contains(c) { inQuote.toggle(); cur.append(c); continue }
            if !inQuote && separators.contains(c) { if !cur.isEmpty { out.append(cur); cur = "" }; continue }
            cur.append(c)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// What a written word searches for: without its quotes.
    static func term(_ word: String) -> String { String(word.filter { !quoteMarks.contains($0) }).trimmingCharacters(in: .whitespaces) }

    /// A word as it is written in the text: in quotes when it has spaces (a tag such as
    /// "long hair"), with its minus outside them.
    static func quoted(_ w: String) -> String {
        guard !w.contains(where: quoteMarks.contains), w.contains(where: separators.contains) else { return w }
        if let r = negated(w) { return "-\"" + r + "\"" }
        return "\"" + w + "\""
    }

    /// The word being typed: the last word, unless a space ended it ("" then); inside an open
    /// quote all of the quoted word so far. Always the end of `text`.
    static func typedWord(_ text: String) -> String {
        guard let end = text.last else { return "" }
        let openQuote = text.filter { quoteMarks.contains($0) }.count % 2 == 1
        if separators.contains(end) && !openQuote { return "" }
        return words(text).last ?? ""
    }

    /// The capsule a finished word becomes: a condition (with a minus, one that can be taken
    /// away), or nil for a word to search for, which stays text.
    static func conditionKey(_ word: String) -> String? {
        if word.contains(where: quoteMarks.contains) { return nil }   // quoted: always words
        if let rest = negated(word) {
            if let kw = SearchKeyword.from(rest), kw.excludable { return minus + kw.key }
            return nil
        }
        return SearchKeyword.from(word)?.key
    }

    /// Typed text after a space: every finished word that is a condition becomes a capsule (a word
    /// right after "文件夹" / "-文件夹" names the folder); the other words stay in the text, in
    /// order, and so does the word being typed. `existing` are the capsules already there.
    /// Returns nil when nothing became a capsule (the text is left as it is).
    static func split(_ text: String, existing: [String]) -> (keys: [String], rest: String)? {
        guard let last = text.lastIndex(where: { separators.contains($0) }) else { return nil }
        let done = words(String(text[..<last]))
        let unfinished = String(text[text.index(after: last)...])
        var keys = existing
        var kept: [String] = []
        var made = false
        for w in done {
            if let p = keys.last, p == pendingFolder || p == minus + pendingFolder {
                let name = term(p == pendingFolder ? w : (negated(w) ?? w))
                keys.removeLast()
                keys = adding([(p == pendingFolder ? "" : minus) + folderKey(name)], to: keys)
                made = true
            } else if let k = conditionKey(w) {
                if !keys.contains(k) { keys.append(k) }
                made = true
            } else {
                kept.append(w)
            }
        }
        guard made else { return nil }
        return (keys, kept.map { $0 + " " }.joined() + unfinished)
    }

    /// Capsule keys split into conditions and words ("t:猫" → "猫", "-t:猫" → "-猫"): words given
    /// as keys (a filter's author or tags, an older search) go into the text.
    static func separate(_ keys: [String]) -> (keys: [String], words: [String]) {
        var conds: [String] = [], words: [String] = []
        for k in keys {
            if k.hasPrefix("t:") { words.append(String(k.dropFirst(2))) }
            else if k.hasPrefix(minus + "t:") { words.append("-" + String(k.dropFirst(3))) }
            else { conds.append(k) }
        }
        return (conds, words)
    }

    /// The search as keys alone (conditions, then the words as "t:" keys), to carry it elsewhere.
    static func keys(_ keys: [String], text: String) -> [String] {
        keys + words(text).compactMap { w in
            if let r = negated(w) { return term(r).isEmpty ? nil : minus + termKey(term(r)) }
            return w.count == 1 && minusSigns.contains(w.first!) || term(w).isEmpty ? nil : termKey(term(w))
        }
    }

    /// The text with `words` added at the end as finished words (those already there are not
    /// added twice); the word being typed is kept before them only when `keepTyped`.
    static func appending(_ add: [String], to text: String, keepTyped: Bool = true) -> String {
        var have = words(keepTyped ? text : String(text.dropLast(typedWord(text).count)))
        for w in add.map(quoted) where !term(w).isEmpty && !have.contains(where: { term($0).lowercased() == term(w).lowercased() && negated($0) == negated(w) }) { have.append(w) }
        return have.map { $0 + " " }.joined()
    }

    /// The text with the word being typed replaced by `word`, finished (a space after it).
    static func replacingTyped(_ text: String, with word: String) -> String {
        appending([word], to: text, keepTyped: false)
    }

    /// The text with the word `old` (and "-old") renamed, or nil when it is not there.
    static func renaming(_ old: String, to new: String, in text: String) -> String? {
        let o = old.lowercased()
        var found = false
        let out = words(text).map { w -> String in
            if let r = negated(w), term(r).lowercased() == o { found = true; return quoted("-" + new) }
            if term(w).lowercased() == o { found = true; return quoted(new) }
            return w
        }
        return found ? out.map { $0 + " " }.joined() : nil
    }

    /// What a capsule reads ("猫", "用户", "文件夹：旅行"); a minus capsule reads the same with its
    /// minus shown by `isExcluded`.
    static func title(_ key: String) -> String {
        let k = isExcluded(key) ? String(key.dropFirst()) : key
        if k.hasPrefix("t:") { return String(k.dropFirst(2)) }
        if k.hasPrefix("d:") { return L("search.token.folder", String(k.dropFirst(2))) }
        if k == pendingFolder { return L("search.token.folderPending") }
        return SearchKeyword.all.first { $0.key == k }?.info.word ?? k
    }
    static func isExcluded(_ key: String) -> Bool { key.hasPrefix(minus) }
    /// The symbol of a capsule (nil: a plain word).
    static func symbol(_ key: String) -> String? {
        if isExcluded(key) { return "minus.circle" }
        if key.hasPrefix("d:") || key == pendingFolder { return "folder" }
        return SearchKeyword.all.first { $0.key == key }?.symbol
    }
    /// What VoiceOver says for a capsule.
    static func spoken(_ key: String) -> String { isExcluded(key) ? L("search.token.excluded", title(key)) : title(key) }
}

/// What the cards of a search highlight: the words, in the fields that were searched (a search
/// in 用户 never marks the same word in a post's text or tags).
struct SearchMarks: Equatable {
    var terms: [String] = []
    var fields = SearchFields(tags: true, text: true, author: true)
    static let none = SearchMarks()
    /// As the core reads them: with neither text nor authors, the tags are searched.
    var tags: [String] { fields.tags || (!fields.text && !fields.author) ? terms : [] }
    var text: [String] { fields.text ? terms : [] }
    var author: [String] { fields.author ? terms : [] }
}

/// Recent search terms (this device only; cleared with the library).
enum SearchHistory {
    private static let key = "search.history"
    static var items: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func add(_ t: String) {
        let t = t.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        UserDefaults.standard.set(Array(([t] + items.filter { $0 != t }).prefix(12)), forKey: key)
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// Where the searched words occur in a shown text (case- and width-insensitive), so every match
/// can be highlighted in the results.
enum SearchHighlight {
    static func ranges(of terms: [String], in text: String) -> [NSRange] {
        let ns = text as NSString
        var out: [NSRange] = []
        for t in Set(terms.map { $0.trimmingCharacters(in: .whitespaces) }) where !t.isEmpty {
            var from = 0
            while from < ns.length {
                let r = ns.range(of: t, options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                out.append(r)
                from = r.location + max(r.length, 1)
            }
        }
        return out
    }

    /// Marks every match in `s` with the given attributes.
    static func apply(_ terms: [String], to s: NSMutableAttributedString, _ attrs: [NSAttributedString.Key: Any]) {
        guard !terms.isEmpty else { return }
        for r in ranges(of: terms, in: s.string) { s.addAttributes(attrs, range: r) }
    }

    /// The guide under the suggestions: how capsules, conditions and minus-words work.
    static var guide: String {
        let words = SearchKeyword.all.map { L("search.guide.quoted", $0.info.word) }.joined(separator: L("search.guide.separator"))
        return L("search.guide", words)
    }
}

/// One row of the list under the search field (iOS and Mac draw the same rows).
struct SearchSuggestion {
    /// `key`: a condition capsule; `word`: a word into the text, in place of the one being typed.
    enum Action { case key(String), word(String), folder(String, excluded: Bool), clearHistory }
    enum Tint { case accent, folder, secondary, exclude }
    var id: String
    var title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Tint = .accent
    var destructive = false
    var action: Action? = nil
}
struct SearchSuggestionSection { var title: String?; var rows: [SearchSuggestion] }

/// The list under the search field: the conditions still available (completing what is typed),
/// what to search for, matching tags and folders, recent searches. Typed with a minus ("-", "-猫"),
/// the same as exclusions: conditions to take away, the word to leave out, folders to leave out.
enum SearchSuggestions {
    /// `text` is all the text beside the capsules; the suggestions are for its word being typed.
    static func sections(text: String, keys: [String], tags: [TagCount], folders: [(name: String, count: Int)]) -> [SearchSuggestionSection] {
        let typed = TokenQuery.term(TokenQuery.typedWord(text))
        let present = Set(keys)
        // the words searched already (beside the one being typed)
        let terms = TokenQuery.words(String(text.dropLast(TokenQuery.typedWord(text).count))).map { TokenQuery.term($0).lowercased() }
        let lone = typed.count == 1 && typed.first.map { TokenQuery.minusSigns.contains($0) } == true
        let negative = lone || TokenQuery.negated(typed) != nil
        let q = (lone ? "" : TokenQuery.negated(typed) ?? typed).lowercased()
        // 损坏 is offered with the maintenance rows of 关于 (typed, it always works)
        func matches(_ kw: SearchKeyword) -> Bool { (kw != .damaged || LibraryPrefs.aboutExtras) && (q.isEmpty || ([kw.info.word] + kw.info.aliases).contains { $0.lowercased().hasPrefix(q) }) }
        // right after "文件夹" / "-文件夹": the folders (matching what is typed)
        if let last = keys.last, last == TokenQuery.pendingFolder || last == TokenQuery.minus + TokenQuery.pendingFolder {
            let excluded = last != TokenQuery.pendingFolder
            let shown = q.isEmpty ? folders : folders.filter { $0.name.lowercased().contains(q) }
            let rows = shown.isEmpty
                ? [SearchSuggestion(id: "noFolder", title: folders.isEmpty ? L("search.noFolders") : L("search.noMatchingFolders"), symbol: "folder")]
                : shown.map { f in SearchSuggestion(id: "folder-" + f.name, title: f.name, subtitle: L("search.row.mediaCount", f.count), symbol: excluded ? "minus.circle" : "folder", tint: excluded ? .exclude : .folder, action: .folder(f.name, excluded: excluded)) }
            return [SearchSuggestionSection(title: excluded ? L("search.section.pickExcludedFolder") : L("search.section.pickFolder"), rows: rows)]
        }
        var out: [SearchSuggestionSection] = []
        if negative {
            let kws = SearchKeyword.all.filter { $0.excludable && !present.contains(TokenQuery.minus + $0.key) && matches($0) }
            if !kws.isEmpty {
                out.append(.init(title: L("search.section.exclude"), rows: kws.map { kw in
                    SearchSuggestion(id: "kw-minus-" + kw.id, title: "−" + kw.info.word, subtitle: kw.info.excludeHint, symbol: "minus.circle", tint: .exclude, action: .key(TokenQuery.minus + kw.key))
                }))
            }
            if !q.isEmpty {
                var rows = [SearchSuggestion(id: "term-minus", title: L("search.row.exclude", q), symbol: "minus.circle", tint: .exclude, action: .word("-" + q))]
                rows += tags.filter { $0.label.lowercased().contains(q) && $0.label != q }.sorted { $0.count > $1.count }.prefix(6).map { t in
                    SearchSuggestion(id: "tag-minus-" + t.label, title: L("search.row.excludeTag", t.label), subtitle: L("search.row.mediaCount", t.count), symbol: "tag", tint: .exclude, action: .word("-" + t.label.lowercased()))
                }
                out.append(.init(title: L("search.section.content"), rows: rows))
                let fs = folders.filter { $0.name.lowercased().contains(q) && !present.contains(TokenQuery.minus + TokenQuery.folderKey($0.name)) }
                if !fs.isEmpty {
                    out.append(.init(title: L("search.section.folders"), rows: fs.map { f in
                        SearchSuggestion(id: "folder-minus-" + f.name, title: f.name, subtitle: L("search.row.mediaCount", f.count), symbol: "minus.circle", tint: .exclude, action: .folder(f.name, excluded: true))
                    }))
                }
            }
            return out
        }
        let kws = SearchKeyword.all.filter { !present.contains($0.key) && matches($0) }
        if !kws.isEmpty {
            out.append(.init(title: L("search.section.conditions"), rows: kws.map { kw in
                SearchSuggestion(id: "kw-" + kw.id, title: kw.info.word, subtitle: kw.info.hint, symbol: kw.info.symbol, action: .key(kw.key))
            }))
        }
        if !typed.isEmpty {
            var rows = [SearchSuggestion(id: "term", title: L("search.row.searchFor", typed), symbol: "magnifyingglass", action: .word(q))]
            rows += tags.filter { $0.label.lowercased().contains(q) && !terms.contains($0.label) }.sorted { $0.count > $1.count }.prefix(8).map { t in
                SearchSuggestion(id: "tag-" + t.label, title: t.label, subtitle: L("search.row.mediaCount", t.count), symbol: "tag", action: .word(t.label.lowercased()))
            }
            out.append(.init(title: L("search.section.content"), rows: rows))
            let fs = folders.filter { $0.name.lowercased().contains(q) }
            if !fs.isEmpty {
                out.append(.init(title: L("search.section.folders"), rows: fs.map { f in
                    SearchSuggestion(id: "folder-" + f.name, title: f.name, subtitle: L("search.row.onlyFolder", f.count), symbol: "folder", tint: .folder, action: .folder(f.name, excluded: false))
                }))
            }
        } else {
            let recent = SearchHistory.items.filter { !terms.contains($0) }.prefix(6)
            if !recent.isEmpty {
                out.append(.init(title: L("search.section.recent"), rows: recent.map { t in
                    SearchSuggestion(id: "recent-" + t, title: t, symbol: "clock.arrow.circlepath", tint: .secondary, action: .word(t))
                } + [SearchSuggestion(id: "clearHistory", title: L("search.clearHistory"), destructive: true, action: .clearHistory)]))
            }
        }
        return out
    }
}

extension Array where Element == TagCount {
    /// Tags someone added by hand first, then tags only AI gave; each group by popularity.
    var userFirst: [TagCount] {
        let mine = filter { $0.user > 0 }, ai = filter { $0.user == 0 }
        return mine.sorted { $0.count > $1.count } + ai.sorted { $0.count > $1.count }
    }
}


// MARK: - Exporting a search result

/// The two switches of the export popover, remembered between exports.
enum SearchExportPrefs {
    static var tags: Bool {
        get { UserDefaults.standard.object(forKey: "export.tags") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "export.tags") }
    }
    static var folders: Bool {
        get { UserDefaults.standard.object(forKey: "export.folders") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "export.folders") }
    }
    /// A plain zip of the media only: no tags, no folders (those switches are off and locked then).
    static var mediaOnly: Bool {
        get { UserDefaults.standard.bool(forKey: "export.mediaOnly") }
        set { UserDefaults.standard.set(newValue, forKey: "export.mediaOnly") }
    }
    static var options: ExportOptions {
        mediaOnly ? ExportOptions(tags: false, folders: false, mediaOnly: true) : ExportOptions(tags: tags, folders: folders, mediaOnly: false)
    }

    /// "<app> 猫咪搜索结果.zip": only the words searched for, not conditions or words left out; what
    /// no system accepts in a file name goes.
    static func fileName(terms: [String]) -> String {
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)
        let words = terms.map { $0.components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        return (words.isEmpty ? L("export.search.fileNameAll") : L("export.search.fileName", words)) + "." + (mediaOnly ? "zip" : "tlpack")
    }
}

/// What the export button next to the search field opens (a small popover on Mac and iPhone):
/// the media of the current search result are exported, and the only choices are whether tags
/// and folder memberships come along.
/// A double click in the links field brings in the post links on the clipboard, without a word
/// about it. iOS may ask each time and be told no; it is simply asked again the next time.
private struct PasteOnDoubleClick: ViewModifier {
    @Binding var links: String
    #if os(macOS)
    @State private var monitor: Any?
    #endif

    private func paste() {
        #if os(macOS)
        let text = NSPasteboard.general.string(forType: .string)
        #else
        let text = UIPasteboard.general.string
        #endif
        guard let text else { return }
        let have = links.split(whereSeparator: \.isWhitespace).map(String.init)
        let fresh = text.split(whereSeparator: \.isWhitespace).map(String.init).filter { Core.fxAPIURL(for: $0) != nil && !have.contains($0) }
        guard !fresh.isEmpty else { return }
        links = (have + fresh).joined(separator: "\n")
    }

    func body(content: Content) -> some View {
        #if os(macOS)
        // the text view takes the clicks before a gesture would see them
        content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
                    if event.clickCount == 2, let text = event.window?.contentView?.hitTest(event.locationInWindow) as? NSTextView, text.isEditable, !text.isFieldEditor {
                        DispatchQueue.main.async { paste() }
                    }
                    return event
                }
            }
            .onDisappear { monitor.map(NSEvent.removeMonitor); monitor = nil }
        #else
        content.simultaneousGesture(TapGesture(count: 2).onEnded { paste() })
        #endif
    }
}

/// The quick download button's card: links, one per line, and the way to the full download page.
struct QuickDownloadCard: View {
    @Binding var links: String
    let width: CGFloat
    let openSettings: () -> Void
    let download: () -> Void

    /// The text box against the card behind it.
    private static var fieldFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .textBackgroundColor)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("common.downloadPosts")).font(.headline)
                Text(L("mac.quick.footer"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $links)
                .modifier(PasteOnDoubleClick(links: $links))
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 140)
                .background(Self.fieldFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if links.isEmpty {
                        Text(L("mac.quick.placeholder"))
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            #if os(macOS)
                            .padding(.top, 6)
                            #else
                            .padding(.top, 14)
                            #endif
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(L("mac.quick.placeholder"))
                .accessibilityIdentifier("quickDownloadLinks")
            HStack {
                Button(L("mac.quick.settings"), action: openSettings)
                    .font(.subheadline)
                Spacer()
                Button(L("common.download"), action: download)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(links.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: width)
    }
}

struct SearchExportView: View {
    let count: Int
    let onExport: () -> Void
    @State private var tags = SearchExportPrefs.tags
    @State private var folders = SearchExportPrefs.folders
    @State private var mediaOnly = SearchExportPrefs.mediaOnly

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("export.search.title")).font(.headline)
                Text(count == 0 ? L("export.search.none") : mediaOnly ? L("export.search.countMedia", count) : L("export.search.countWithPosts", count)).font(.footnote).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 14) {
                // with 以纯媒体导出 on, these two show as off and cannot be changed; what they were
                // before comes back when it is turned off
                row(L("export.option.tags"), L("export.option.tags.detail"),
                    Binding(get: { tags && !mediaOnly }, set: { tags = $0; SearchExportPrefs.tags = $0 }), locked: mediaOnly)
                row(L("export.option.folders"), L("export.option.folders.detail"),
                    Binding(get: { folders && !mediaOnly }, set: { folders = $0; SearchExportPrefs.folders = $0 }), locked: mediaOnly)
                Divider()
                row(L("export.option.mediaOnly"), L("export.option.mediaOnly.detail"),
                    $mediaOnly, locked: false)
                    .onChange(of: mediaOnly) { _, v in SearchExportPrefs.mediaOnly = v }
            }
            Button(action: onExport) { Text(L("export.go")).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(count == 0)
                .accessibilityIdentifier("searchExportGo")
        }
        .padding(20)
        .frame(width: 340)
    }

    /// A title and a note on the left, the switch at the trailing edge.
    private func row(_ title: String, _ detail: String, _ on: Binding<Bool>, locked: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: on).labelsHidden().toggleStyle(.switch).disabled(locked)
                .accessibilityLabel(title)
        }
        .opacity(locked ? 0.55 : 1)
    }
}
