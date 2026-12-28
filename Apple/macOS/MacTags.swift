import AppKit
import SwiftUI

/// Every tag as a card: its name, how many media carry it, and a bar that
/// splits those media into yours, the AI's and both. The arrow in a card's corner shows only that
/// tag on the home screen; right-click for the rest (put its media into a folder, rename or merge, delete).
struct TagsPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var model = TagsModel()
    var body: some View {
        TagCardsView(model: model)
            .accessibilityIdentifier("tagCards")
            .onAppear { model.window = { [weak env] in env?.window }; model.load() }
    }
}

/// The page's state and the actions behind its menus (alerts and sheets belong to the window).
@MainActor
final class TagsModel: ObservableObject {
    typealias Sort = TagSort
    enum Show: String, CaseIterable {
        case all, mine, ai, both
        var title: String { switch self { case .all: L("search.kw.all.word"); case .mine: L("search.kw.mine.word"); case .ai: L("search.kw.ai.word"); case .both: L("search.kw.common.word") } }
    }

    @Published var all: [TagCount] = []
    @Published var query = ""
    @Published var sort = TagSort.saved { didSet { TagSort.saved = sort } }
    @Published var show = Show.all
    @Published var loaded = false
    var window: () -> NSWindow? = { nil }

    func load() {
        DispatchQueue.global(qos: .userInitiated).async {
            let tags = Core.allTags()
            DispatchQueue.main.async { self.all = tags; self.loaded = true }
        }
    }

    /// Media with both your tag and the AI's: the two overlap by this much.
    static func common(_ t: TagCount) -> Int { max(0, t.user + t.ai - t.count) }

    var shown: [TagCount] {
        let k = query.trimmingCharacters(in: .whitespaces).lowercased()
        var v = k.isEmpty ? all : all.filter { $0.label.contains(k) }
        switch show {
        case .all: break
        case .mine: v = v.filter { $0.user > 0 }
        case .ai: v = v.filter { $0.ai > 0 }
        case .both: v = v.filter { Self.common($0) > 0 }
        }
        return sort.apply(v)
    }

    func showOnHome(_ label: String) { NotificationCenter.default.post(name: MacFeedViewController.showLabelNote, object: label) }

    /// Every AI tag goes; tags I added or endorsed stay.
    func confirmRemoveAI() {
        let n = all.reduce(0) { $0 + $1.ai }
        guard n > 0 else { return macAlert(window(), L("tags.noAI"), "") }
        macChoose(window(), title: L("tags.deleteAI.title", n), message: L("tags.deleteAI.message"), options: [L("tags.deleteAI.confirm")]) { [weak self] _ in
            do {
                try Core.removeAITags()
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.load()
            } catch { macAlert(self?.window(), L("tags.deleteAI.failed"), error.localizedDescription) }
        }
    }

    func rename(_ t: TagCount) {
        macPrompt(window(), title: L("tags.rename.title", t.label), message: L("tags.rename.message"), placeholder: t.label, initial: t.label) { [weak self] to in
            let to = to.trimmingCharacters(in: .whitespaces)
            guard !to.isEmpty, to != t.label else { return }
            _ = try? Core.renameTag(t.label, to: to)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self?.load()
        }
    }

    func delete(_ t: TagCount) {
        macChoose(window(), title: L("tags.delete.title", t.label),
                  message: L("tags.delete.message", t.count),
                  options: [L("card.menu.deleteTag")]) { [weak self] _ in
            do {
                try Core.deleteTag(t.label)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.load()
            } catch { macAlert(self?.window(), L("tags.delete.failed"), error.localizedDescription) }
        }
    }

    func toFolder(_ t: TagCount) {
        macChooseFolder(window(), title: L("tags.toFolder.title", t.label, t.count), suggested: t.label, message: L("tags.toFolder.message")) { [weak self] folder in
            guard let folder else { return }
            do {
                let n = try Core.tagToFolder(t.label, folder: folder)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                macAlert(self?.window(), L("tags.toFolder.done", folder), n == t.count ? L("search.row.mediaCount", n) : L("tags.toFolder.partly", n))
            } catch { macAlert(self?.window(), L("common.notDone"), error.localizedDescription) }
        }
    }
}

private extension Color {
    static let tagMine = Color.blue
    static let tagAI = Color.purple
    static let tagBoth = Color.green
}

struct TagCardsView: View {
    @ObservedObject var model: TagsModel
    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 14, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                toolbar
                let tags = model.shown
                if !model.loaded {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else if tags.isEmpty {
                    emptyState
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(tags, id: \.label) { t in TagCard(tag: t, model: model) }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("tags.filter"), text: $model.query).textFieldStyle(.plain)
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(.quaternary.opacity(0.6), in: Capsule())
                Menu {
                    Picker(L("tags.sort"), selection: $model.sort) { ForEach(TagsModel.Sort.allCases, id: \.self) { Text($0.title).tag($0) } }
                } label: { Label(L("tags.sortBy") + model.sort.title, systemImage: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).fixedSize()
                Menu {
                    Button(L("tags.deleteAIEllipsis"), role: .destructive) { model.confirmRemoveAI() }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            HStack(spacing: 14) {
                Picker("", selection: $model.show) { ForEach(TagsModel.Show.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                Spacer()
                legend
            }
            Text(summary).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        let n = model.shown.count
        return model.all.isEmpty ? "" : L("tags.total", model.all.count) + (n == model.all.count ? "" : L("tags.shown", n)) + L("tags.hint.mac")
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach([(L("search.kw.mine.word"), Color.tagMine), ("AI", Color.tagAI), (L("search.kw.common.word"), Color.tagBoth)], id: \.0) { name, c in
                HStack(spacing: 5) { Circle().fill(c).frame(width: 8, height: 8); Text(name).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: model.all.isEmpty ? "tag" : "magnifyingglass").font(.system(size: 34)).foregroundStyle(.tertiary)
            Text(model.all.isEmpty ? L("tags.none") : L("tags.noMatch")).font(.headline)
            Text(model.all.isEmpty ? L("tags.none.message") : L("tags.noMatch.message")).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }
}

/// One tag: its name, the number of media, and who tagged them (a bar: yours, the AI's, both).
struct TagCard: View {
    let tag: TagCount
    @ObservedObject var model: TagsModel

    private var common: Int { TagsModel.common(tag) }
    private var onlyMine: Int { tag.user - common }
    private var onlyAI: Int { tag.ai - common }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(tag.label).font(.system(size: 16, weight: .semibold)).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                // the only way from here to 浏览: a click on the card itself does nothing
                Button { model.showOnHome(tag.label) } label: {
                    Image(systemName: "arrow.up.right").font(.caption.weight(.bold)).foregroundStyle(.tint)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("tags.onlyInBrowse", tag.label))
                .padding(.trailing, -6)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(tag.count)").font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                Text(L("tags.itemsUnit")).font(.callout).foregroundStyle(.secondary)
            }
            bar
            HStack(spacing: 10) {
                if tag.user > 0 { stat(L("search.kw.mine.word"), tag.user, .tagMine) }
                if tag.ai > 0 { stat("AI", tag.ai, .tagAI) }
                if common > 0 { stat(L("search.kw.common.word"), common, .tagBoth) }
            }
            .font(.caption)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background { cardBackground }
        .contextMenu {
            Button(L("tags.onlyInBrowse", tag.label)) { model.showOnHome(tag.label) }
            Button(L("tags.allToFolder", tag.count)) { model.toFolder(tag) }
            Divider()
            Button(L("tags.renameOrMerge")) { model.rename(tag) }
            Button(L("tags.deleteEllipsis"), role: .destructive) { model.delete(tag) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("tags.cell.spoken", tag.label, tag.count, tag.user, tag.ai))
        .accessibilityAction(named: L("tags.onlyInBrowse", tag.label)) { model.showOnHome(tag.label) }
    }

    /// The settings pages' white content card (not glass).
    private var cardBackground: some View { CardSurface() }

    private func stat(_ name: String, _ n: Int, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(c).frame(width: 7, height: 7)
            Text("\(name) \(n)").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// One capsule split in yours (blue), both (green) and the AI's (purple); wide enough to see
    /// even a tiny share.
    private var bar: some View {
        GeometryReader { g in
            let parts: [(Int, Color)] = [(onlyMine, .tagMine), (common, .tagBoth), (onlyAI, .tagAI)].filter { $0.0 > 0 }
            let sum = parts.reduce(0) { $0 + $1.0 }
            let gaps = CGFloat(max(parts.count - 1, 0)) * 2
            let usable = max(0, g.size.width - gaps)
            let minW = parts.isEmpty ? 0 : min(5, usable / CGFloat(parts.count))
            let extra = max(0, usable - minW * CGFloat(parts.count))
            HStack(spacing: 2) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                    Capsule().fill(p.1.gradient).frame(width: sum > 0 ? minW + extra * CGFloat(p.0) / CGFloat(sum) : 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 8)
        .background(Capsule().fill(.quaternary.opacity(0.5)))
    }
}

/// A plain view filled with a (dynamic) color.
final class MacOpaqueView: NSView {
    private let color: NSColor
    init(color: NSColor) { self.color = color; super.init(frame: .zero); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
}
