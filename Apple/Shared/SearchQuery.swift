import Foundation
import SwiftUI

/// A condition word of the search field, as the core lists it for the app's language
/// (core/src/search.rs).
struct SearchKeyword: Decodable, Hashable {
    let id: String
    /// The key of its capsule.
    let key: String
    /// Whether it means something with a minus.
    let excludable: Bool
    let word: String
    let aliases: [String]

    static let all: [SearchKeyword] = Core.search(.init(ask: "conditions")) ?? []
    static let recent = "r:recent", favorite = "fav:favorite"

    // i18n-keys: search.kw.*
    var hint: String { L("search.kw." + id + ".hint") }
    var excludeHint: String { L("search.kw." + id + ".exclude") }

    var symbol: String {
        switch id {
        case "tags": "tag"
        case "text": "text.quote"
        case "author": "person"
        case "mine": "person.crop.circle"
        case "ai": "sparkles"
        case "common": "checkmark.seal"
        case "all": "circle.grid.2x2"
        case "video": "video"
        case "photo": "photo"
        case "folder": "folder"
        case "recent": "clock.badge.checkmark"
        case "external": "square.and.arrow.down"
        case "album": "photo.on.rectangle"
        case "favorite": "star"
        case "unreviewed": "circle.dashed"
        case "reviewed": "checkmark.circle"
        case "damaged": "exclamationmark.triangle"
        default: "magnifyingglass"
        }
    }
}

/// A question about a search for the core (`Question` in core/src/search.rs).
struct SearchQuestion: Encodable {
    let ask: String
    var keys: [String]?
    var text: String?
    var base: FeedFilter?
    var add: [String]?
    var keepTyped: Bool?
    var to: [String]?
    var old: String?
    var new: String?
    var filter: FeedFilter?
}

/// What a token search field asks for: its capsules (only conditions: 标签, 视频, 文件夹 旅行 …)
/// and the words typed beside them. What they mean is decided by the core, the same for every app
/// (core/src/search.rs); this is its answer.
struct TokenQuery: Equatable {
    /// One word of the text: as written, what it searches for, whether it has a minus.
    struct Word: Decodable, Equatable { var written = "", term = "", negated = false }
    struct Reading: Decodable, Equatable {
        /// The whole search as keys: the capsules, then the words as "t:" keys.
        var keys: [String] = []
        /// The finished words of the text, and the one being typed.
        var words: [Word] = [], typed = Word()
        var terms: [String] = []
        var scope = SearchScope.both
        var fields = SearchFields(tags: true, text: true, author: true)
        var filter = FeedFilter()
        var kind: MediaKind?
        var contradictory = false, empty = true
    }
    private var reading = Reading()

    init() {}
    /// Reads the capsules and the text beside them.
    init(keys: [String], text: String = "") {
        reading = Core.search(.init(ask: "read", keys: keys, text: text)) ?? Reading()
    }

    var keys: [String] { reading.keys }
    var words: [Word] { reading.words }
    var typed: Word { reading.typed }
    var terms: [String] { reading.terms }
    var scope: SearchScope { reading.scope }
    /// Where the words are looked for.
    var searchFields: SearchFields { reading.fields }
    /// The one kind of media searched, or nil for both.
    var kind: MediaKind? { reading.kind }
    var recent: Bool { reading.filter.recentOnly }
    var favorite: Bool { reading.filter.favoriteOnly }
    /// It asks for something and its opposite: nothing can match.
    var isContradictory: Bool { reading.contradictory }
    /// Nothing is asked for (at most a "文件夹" without its name yet).
    var isEmpty: Bool { reading.empty }

    /// The conditions of the capsules on top of a page's own filter (a grid's folder or kind).
    func filter(over base: FeedFilter) -> FeedFilter {
        base == FeedFilter() ? reading.filter : (Core.search(.init(ask: "read", keys: keys, base: base)) as Reading?)?.filter ?? base
    }

    /// What the cards highlight: the words, only in the fields searched.
    var marks: SearchMarks { SearchMarks(terms: terms, fields: searchFields) }

    // MARK: capsule keys

    static let pendingFolder = "p:folder"
    /// The prefix of a capsule written with a minus: "-f:author", "-d:旅行".
    static let minus = "-"
    static func termKey(_ t: String) -> String { "t:" + t }
    static func folderKey(_ name: String) -> String { "d:" + name }
    static func isExcluded(_ key: String) -> Bool { key.hasPrefix(minus) }
    /// "文件夹" (or "-文件夹") still waiting for its name.
    static func isPendingFolder(_ key: String?) -> Bool { key == pendingFolder || key == minus + pendingFolder }

    /// What a filter asks for, as keys (there are no other filters: "only this author" is
    /// "名字 用户", "only this tag" is "标签名 标签", a folder is "文件夹 名字").
    static func keys(for f: FeedFilter) -> [String] { Core.search(.init(ask: "keys_for", filter: f)) ?? [] }

    /// `old` with the capsules of `new` added: none twice, and one folder at a time.
    static func adding(_ new: [String], to old: [String]) -> [String] { Core.search(.init(ask: "add", keys: new, to: old)) ?? old }

    /// Keys split into conditions and words: words given as keys (a filter's author or tags, an
    /// older search) go into the text.
    static func separate(_ keys: [String]) -> (keys: [String], words: [String]) {
        struct Parts: Decodable { let keys: [String], words: [String] }
        guard let p: Parts = Core.search(.init(ask: "separate", keys: keys)) else { return (keys, []) }
        return (p.keys, p.words)
    }

    // MARK: the text beside the capsules

    /// Typed text after a space: every finished word that is a condition becomes a capsule (a word
    /// right after "文件夹" / "-文件夹" names the folder); the other words stay in the text, in
    /// order, and so does the word being typed. nil when nothing became a capsule.
    static func split(_ text: String, existing: [String]) -> (keys: [String], rest: String)? {
        struct Split: Decodable { let keys: [String], rest: String }
        guard let s: Split = Core.search(.init(ask: "split", keys: existing, text: text)) else { return nil }
        return (s.keys, s.rest)
    }

    /// The text with `words` added at the end as finished words, none twice; the word being typed
    /// is kept before them only when `keepTyped`.
    static func appending(_ add: [String], to text: String, keepTyped: Bool = true) -> String {
        Core.search(.init(ask: "append", text: text, add: add, keepTyped: keepTyped)) ?? text
    }

    /// The text with the word `old` (and "-old") renamed, or nil when it is not there.
    static func renaming(_ old: String, to new: String, in text: String) -> String? {
        Core.search(.init(ask: "rename", text: text, old: old, new: new))
    }

    // MARK: how a capsule looks

    /// What a capsule reads ("猫", "用户", "文件夹：旅行"); a minus capsule reads the same with its
    /// minus shown by `isExcluded`.
    static func title(_ key: String) -> String {
        let k = isExcluded(key) ? String(key.dropFirst()) : key
        if k.hasPrefix("t:") { return String(k.dropFirst(2)) }
        if k.hasPrefix("d:") { return L("search.token.folder", String(k.dropFirst(2))) }
        if k == pendingFolder { return L("search.token.folderPending") }
        return SearchKeyword.all.first { $0.key == k }?.word ?? k
    }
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
        let words = SearchKeyword.all.map { L("search.guide.quoted", $0.word) }.joined(separator: L("search.guide.separator"))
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
        let search = TokenQuery(keys: keys, text: text), typed = search.typed.term
        let present = Set(keys)
        // the words searched already (beside the one being typed)
        let terms = search.words.filter { !$0.negated }.map { $0.term.lowercased() }
        let negative = search.typed.negated
        let q = typed.lowercased()
        // 损坏 is offered with the maintenance rows of 关于 (typed, it always works)
        func matches(_ kw: SearchKeyword) -> Bool { (kw.id != "damaged" || LibraryPrefs.aboutExtras) && (q.isEmpty || ([kw.word] + kw.aliases).contains { $0.lowercased().hasPrefix(q) }) }
        // right after "文件夹" / "-文件夹": the folders (matching what is typed)
        if let last = keys.last, TokenQuery.isPendingFolder(last) {
            let excluded = TokenQuery.isExcluded(last)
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
                    SearchSuggestion(id: "kw-minus-" + kw.id, title: "−" + kw.word, subtitle: kw.excludeHint, symbol: "minus.circle", tint: .exclude, action: .key(TokenQuery.minus + kw.key))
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
                SearchSuggestion(id: "kw-" + kw.id, title: kw.word, subtitle: kw.hint, symbol: kw.symbol, action: .key(kw.key))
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
