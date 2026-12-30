import SwiftUI

/// The tags of the media on screen, while they are open beside it (the Mac, a wide iPad) or under
/// it (the iPhone, a sheet): adding, approving, removing, and taking the last steps back.
@MainActor
final class ViewerTagsModel: ObservableObject {
    let item: FeedItem
    /// Adds tags, as the picker of the cards does.
    let picker: TagPickerModel
    @Published private(set) var tags: [TagView]
    /// What can be taken back, the latest last.
    @Published private(set) var steps: [Step] = []
    @Published var error: String?
    /// The media's tags are others now.
    var onChange: ([TagView]) -> Void = { _ in }
    private var observer: NSObjectProtocol?

    struct Step: Identifiable {
        let id = UUID()
        let text: String
        let undo: () throws -> Void
    }

    init?(item: FeedItem) {
        guard let scope = try? Core.postScope(item.postId) else { return nil }
        self.item = item
        tags = item.tags
        picker = TagPickerModel(media: item, scope: scope, wholePost: false)
        picker.onChange = { [weak self] in self?.reload() }
        observer = NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    var pending: [TagView] { tags.filter { $0.isAI && !$0.isUser } }
    var mine: [TagView] { tags.filter(\.isUser) }

    private func reload() {
        let known = Dictionary(tags.map { ($0.label, $0.models) }, uniquingKeysWith: { a, _ in a })
        let now = Core.tagViews(of: item.mediaId).map { TagView(label: $0.label, origin: $0.origin, models: known[$0.label] ?? []) }
        guard now != tags else { return }
        tags = now
        picker.refreshScope()
        onChange(now)
    }

    /// Something was written: the cards and the grids follow, and this list.
    private func wrote() {
        reload()
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }

    func add(_ label: String) {
        let name = label.trimmingCharacters(in: .whitespaces).lowercased()
        guard picker.add(label) else {
            // it is there already: nothing to do but to empty the field
            if picker.error == nil { picker.query = "" }
            return
        }
        steps.append(Step(text: L("tag.added", name)) { [weak self] in self?.picker.undoAddition(name) })
    }

    func approve(_ list: [TagView]) {
        do { for t in list { try Core.addTag(t.label, to: item.mediaId) } } catch { self.error = error.localizedDescription }
        wrote()
    }

    func remove(_ t: TagView) {
        let id = item.mediaId
        do { try Core.removeTag(t.label, from: id) } catch { self.error = error.localizedDescription; return }
        steps.append(Step(text: L("tag.deleted", t.label)) {
            if t.isAI { try Core.addTag(t.label, to: id, ai: true) }
            if t.isUser { try Core.addTag(t.label, to: id) }
        })
        wrote()
    }

    func undo() {
        guard let step = steps.popLast() else { return }
        do { try step.undo() } catch { self.error = error.localizedDescription }
        wrote()
    }
}

struct ViewerTagsView: View {
    @ObservedObject var model: ViewerTagsModel
    @ObservedObject private var picker: TagPickerModel
    let onClose: () -> Void
    #if os(macOS)
    /// The menu of a tag (right-click), the one of the cards.
    var menu: (TagView) -> NSMenu? = { _ in nil }
    #endif
    @FocusState private var typing: Bool

    init(model: ViewerTagsModel, onClose: @escaping () -> Void) {
        self.model = model
        picker = model.picker
        self.onClose = onClose
    }

    /// Side margins; the rows are as tall as a finger or a pointer needs.
    #if os(iOS)
    private static let side: CGFloat = 20, row: CGFloat = 44, button: CGFloat = 40
    #else
    private static let side: CGFloat = 16, row: CGFloat = 30, button: CGFloat = 24
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            adder
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !picker.trimmed.isEmpty { suggestions }
                    if !model.pending.isEmpty { section(L("viewer.tags.pending"), model.pending, approving: true) }
                    if !model.mine.isEmpty { section(L("viewer.tags.mine"), model.mine, approving: false) }
                    if model.tags.isEmpty, picker.trimmed.isEmpty {
                        Text(L("viewer.tags.empty")).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 24)
                    }
                }
                .padding(.horizontal, Self.side)
                .padding(.vertical, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            if let last = model.steps.last { undoRow(last) }
        }
        .animation(.snappy(duration: 0.22), value: model.tags)
        .animation(.snappy(duration: 0.22), value: model.steps.last?.id)
        .alert(L("tagPicker.error"), isPresented: Binding(get: { (model.error ?? picker.error) != nil }, set: { if !$0 { model.error = nil; picker.error = nil } })) {
            Button(L("common.ok"), role: .cancel) {}
        } message: { Text(model.error ?? picker.error ?? "") }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewerTags")
    }

    private var header: some View {
        HStack {
            Text(L("viewer.tags")).font(.headline)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: Self.button, height: Self.button).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("viewer.tags.close"))
            .accessibilityIdentifier("viewerTagsClose")
            #if os(macOS)
            .help(L("viewer.tags.close"))
            #endif
        }
        .padding(.leading, Self.side)
        .padding(.trailing, Self.side - 6)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    // MARK: Adding

    private var adder: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(.secondary)
                TextField(L("card.addTag"), text: $picker.query)
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    #else
                    .onExitCommand(perform: onClose)
                    #endif
                    .onSubmit {
                        guard !picker.trimmed.isEmpty else { typing = false; return }
                        model.add(picker.query)
                        typing = true
                    }
                    .accessibilityIdentifier("viewerTagField")
                if !picker.query.isEmpty {
                    Button { picker.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("common.clear"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
            if picker.scope.ids.count > 1, !model.item.isLoose {
                Picker("", selection: $picker.wholePost) {
                    Text(L("tagPicker.thisMedia")).tag(false)
                    Text(L("tagPicker.wholePost", picker.scope.ids.count)).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("viewerTagScope")
            }
        }
        .padding(.horizontal, Self.side)
        .padding(.bottom, 6)
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 0) {
            if picker.canCreate {
                suggestion("plus.circle.fill", L("tagPicker.create", picker.trimmed), nil) { model.add(picker.query) }
                    .accessibilityIdentifier("viewerTagCreate")
            }
            ForEach(picker.suggestions.prefix(8), id: \.label) { t in
                suggestion(t.ai > 0 && t.user == 0 ? "sparkles" : "tag", t.label, picker.wholePost ? picker.taggedText(t) : nil) { model.add(t.label) }
                    .accessibilityIdentifier("viewerTagSuggestion-" + t.label)
            }
        }
    }

    private func suggestion(_ icon: String, _ title: String, _ detail: String?, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 20)
                Text(title).lineLimit(1)
                Spacer(minLength: 8)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
            .frame(minHeight: Self.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: The tags it has

    private func section(_ title: String, _ list: [TagView], approving: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if approving {
                    Button(L("viewer.tags.approveAll")) { model.approve(list) }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("viewerTagsApproveAll")
                }
            }
            .padding(.bottom, 4)
            ForEach(list, id: \.label) { row($0, approving: approving) }
        }
    }

    private func row(_ t: TagView, approving: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(t.isUser && t.isAI ? Color.green : t.isAI ? .purple : .blue).frame(width: 7, height: 7).padding(.trailing, 5)
                .accessibilityHidden(true)
            Text(t.label).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if approving { rowButton("checkmark", L("card.menu.approve"), t, .green) { model.approve([t]) } }
            rowButton("xmark", L("card.menu.deleteTag"), t, .secondary) { model.remove(t) }
        }
        .frame(minHeight: Self.row)
        #if os(macOS)
        .overlay(RightClick { menu(t) })
        .help(t.models.isEmpty ? t.label : L("tag.taggedBy", t.models.map { ModelStore.shared.displayName($0) }.joined(separator: L("list.separator"))))
        #endif
    }

    private func rowButton(_ symbol: String, _ label: String, _ t: TagView, _ tint: Color, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
                .frame(width: Self.button, height: Self.button)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("format.labelValue", label, t.label))
        .accessibilityIdentifier((symbol == "checkmark" ? "viewerTagApprove-" : "viewerTagDelete-") + t.label)
        #if os(macOS)
        .help(label)
        #endif
    }

    private func undoRow(_ last: ViewerTagsModel.Step) -> some View {
        HStack(spacing: 10) {
            Text(last.text).lineLimit(2).font(.callout)
            Spacer(minLength: 8)
            Button(L("common.undo")) { model.undo() }
                .buttonStyle(.plain)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("viewerTagsUndo")
        }
        .padding(.horizontal, Self.side)
        .frame(minHeight: 44)
        .overlay(alignment: .top) { Divider() }
    }
}

#if os(macOS)
/// Takes right-clicks (and nothing else) for a view: a menu made as it opens.
private struct RightClick: NSViewRepresentable {
    let menu: () -> NSMenu?
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) { v.make = menu }

    final class Area: NSView {
        var make: () -> NSMenu? = { nil }
        override func hitTest(_ p: NSPoint) -> NSView? {
            guard let e = NSApp.currentEvent, e.type == .rightMouseDown || (e.type == .leftMouseDown && e.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(p)
        }
        override func menu(for event: NSEvent) -> NSMenu? { make() }
    }
}
#endif
