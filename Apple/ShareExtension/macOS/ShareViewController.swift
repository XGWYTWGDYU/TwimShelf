import AppKit
import SwiftUI

/// "导入 TwimShelf" in the Share menu (Photos, Finder, Safari…): the share page
/// (`ShareSheetView`). When it is confirmed the app opens, imports it and records every file's result.
final class ShareViewController: NSViewController {
    private static let width: CGFloat = 420
    private let model = ShareSheetModel()
    private var started = false
    /// The page's height as SwiftUI last measured it.
    private var contentHeight: CGFloat = 320
    /// The Share menu only takes size requests once its window shows (before that it logs
    /// "Status not Editing: ignore preferred content size request"), so a size asked for in
    /// `loadView` or while the page first lays out is dropped and the window stays 0 high: the
    /// host app dims and nothing appears.
    private var showing = false

    override func loadView() {
        let host = NSHostingView(rootView: ShareSheetView(model: model, close: { [weak self] in self?.closePage() }, onHeight: { [weak self] h in
            guard h > 0 else { return }
            DispatchQueue.main.async { self?.setContentHeight(h) }
        }).frame(width: Self.width))
        // sized by this controller, never by its SwiftUI content: with the default options the
        // content's size becomes required constraints, which can hold the window at 0 high
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: Self.width, height: contentHeight)
        view = host
        preferredContentSize = host.frame.size
        model.onFinish = { [weak self] in
            // the app's own scheme (debug builds have a separate one, so a test build is never launched instead)
            let scheme = Bundle.main.object(forInfoDictionaryKey: "TLAppURLScheme") as? String ?? "twimshelf"
            if let u = URL(string: "\(scheme)://share") { NSWorkspace.shared.open(u) }
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        showing = true
        applySize()
        guard !started else { return }
        started = true
        model.start(ShareCollector.providers(extensionContext))
    }

    private func setContentHeight(_ h: CGFloat) {
        guard abs(h - contentHeight) > 0.5 else { return }
        contentHeight = h
        if showing { applySize() }
    }

    /// `viewDidAppear` still comes before the Share menu counts its window as showing, so the
    /// size is asked for again on the next turns until the window has taken it (AppKit keeps a
    /// smaller view at the bottom of a taller window: an empty band would stay above the page).
    private var sizeTries = 0
    private func applySize() {
        sizeTries = 0
        requestSize()
    }

    private func requestSize() {
        let size = NSSize(width: Self.width, height: contentHeight)
        view.setFrameSize(size)
        // A request equal to the last one is not sent again, so a repeat alternates by half a point
        // (never through zero: each request is animated, and collapsing it made the window jump).
        preferredContentSize = abs(preferredContentSize.height - size.height) < 0.25 ? NSSize(width: size.width, height: size.height + 0.5) : size
        let fits = view.window.map { w in [w.contentView?.bounds.height ?? 0, w.frame.height].contains { abs($0 - size.height) < 1 } } ?? false
        guard !fits, sizeTries < 40 else { return }   // the window may show only after a few tries
        sizeTries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, abs(self.contentHeight - size.height) < 0.5 else { return }
            self.requestSize()
        }
    }

    private func closePage() {
        model.close()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}
