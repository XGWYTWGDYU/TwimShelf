import AppKit
import SwiftUI

/// "导入 TwimShelf" in the Share menu (Photos, Finder, Safari…): the share page
/// (`ShareSheetView`). When it is confirmed the app opens, imports it and records every file's result.
final class ShareViewController: NSViewController {
    private static let width: CGFloat = 420
    private let model = ShareSheetModel()
    private var started = false
    /// The page's height as SwiftUI last measured it. It starts at the height the page will have for
    /// what is shared (several files from Finder take a grid), so it opens at its size: the Share menu
    /// animates every change of size, and nothing here can turn that off.
    private var contentHeight: CGFloat = 0
    /// The Share menu only takes size requests once its window shows (before that it logs
    /// "Status not Editing: ignore preferred content size request"), so a size asked for in
    /// `loadView` or while the page first lays out is dropped and the window stays 0 high: the
    /// host app dims and nothing appears.
    private var showing = false

    /// The page as it will be once everything is here, measured before anything is.
    private func expectedHeight() -> CGFloat {
        let shared = ShareCollector.providers(extensionContext)
        let ready = ShareSheetModel()
        ready.expect(shared)
        let page = NSHostingView(rootView: ShareSheetView(model: ready, close: {}).frame(width: Self.width).fixedSize(horizontal: false, vertical: true))
        let h = page.fittingSize.height
        return h > 0 ? (ready.post ? max(h, ShareSheetView.postHeight) : h) : 269
    }

    override func loadView() {
        contentHeight = expectedHeight()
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

    override func viewDidLoad() {
        super.viewDidLoad()
        // collect while the Share menu brings the window up, so the page is usually ready (and
        // sized) by the time it shows
        startCollecting()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        showing = true
        applySize()
        startCollecting()
    }

    private func startCollecting() {
        guard !started, extensionContext != nil else { return }
        started = true
        model.start(ShareCollector.providers(extensionContext))
    }

    private func setContentHeight(_ h: CGFloat) {
        guard abs(h - contentHeight) > 0.5 else { return }
        contentHeight = h
        if showing { applySize() }
    }

    /// `viewDidAppear` still comes before the Share menu counts its window as showing (until then
    /// it drops size requests), and nothing tells the page when that happens: the extension's own
    /// window is the whole screen. So the size is asked for again for a second and a half, which
    /// covers when the window shows (about 0.4 s in).
    private var sizeTries = 0
    private func applySize() {
        sizeTries = 0
        requestSize()
    }

    private func requestSize() {
        let size = NSSize(width: Self.width, height: contentHeight)
        view.setFrameSize(size)
        // A request equal to the last one is not sent again, so a repeat alternates by less than a
        // pixel (each request is animated: half a point was a visible tremble).
        preferredContentSize = preferredContentSize.height == size.height ? NSSize(width: size.width, height: size.height + 0.05) : size
        guard sizeTries < 30 else { return }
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
