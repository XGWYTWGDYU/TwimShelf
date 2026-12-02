import UIKit

/// The links that failed (kept in the library until retried or deleted): each with why, what can
/// be done about it (for a private post: the cookie of an account that can see it), the link and
/// the core's own message; retried or deleted one by one or all at once.
final class FailedDownloadsViewController: FormViewController {
    /// Goes to the account cookies (on the download page), where one is added.
    var onAddCookie: (() -> Void)?
    private var failures: [FailedLink] = []
    private var timer: Timer?
    private let dates: DateFormatter = { let f = DateFormatter(); f.dateFormat = L("date.monthDayTimeSeconds"); return f }()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("download.failed.title")
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuild()
        // links retried here fail again (or not) while the page is open
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate(); timer = nil
    }

    private func refresh() {
        let now = Core.downloadFailures()
        if now != failures { rebuild(now) }
    }

    private func rebuild(_ list: [FailedLink]? = nil) {
        failures = list ?? Core.downloadFailures()
        var s: [Section] = []
        if failures.isEmpty {
            s.append(Section(id: "none", rows: [.value(L("download.failed.summary", 0), nil)]))
        } else {
            var rows: [Row] = [
                .button(L("download.failed.retryAll"), icon: .init("arrow.clockwise", .systemBlue), id: "b:retryall") { [weak self] in self?.retry(nil) },
            ]
            if failures.contains(where: \.needsCookie), onAddCookie != nil {
                rows.append(.button(L("download.failed.goToCookies"), icon: .init("key.fill", .systemOrange), id: "b:addcookie") { [weak self] in self?.onAddCookie?() })
            }
            rows.append(.button(L("download.failed.removeAll"), icon: .init("trash", .systemRed), destructive: true, id: "b:removeall") { [weak self] in self?.confirmRemoveAll() })
            s.append(Section(id: "actions", header: L("download.failed.summary", failures.count), footer: L("download.failed.footer"), rows: rows))
            for f in failures {
                s.append(Section(id: "f:\(f.url)", rows: [.custom("f:\(f.url)", card(f))]))
            }
        }
        sections = s
        reloadForm(animated: true)
    }

    /// One failure: why, what to do, the link, the details, and its buttons.
    private func card(_ f: FailedLink) -> UIView {
        let icon = UIImageView(image: UIImage(systemName: f.symbol))
        icon.tintColor = f.needsCookie ? .systemPurple : .systemOrange
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.preferredSymbolConfiguration = .init(textStyle: .headline)

        let title = label(f.title, .headline, .label)
        let head = UIStackView(arrangedSubviews: [icon, title])
        head.spacing = 8
        head.alignment = .firstBaseline

        let link = label(f.url, .footnote, .secondaryLabel)
        link.lineBreakMode = .byTruncatingMiddle
        link.numberOfLines = 2
        let hint = label(f.hint, .subheadline, .label)
        let details = label(L("download.failed.details", f.message) + "\n" + dates.string(from: f.date), .caption1, .secondaryLabel)

        var retry = UIButton.Configuration.tinted()
        retry.title = L("download.failed.retry")
        retry.image = UIImage(systemName: "arrow.clockwise")
        retry.imagePadding = 4
        retry.buttonSize = .small
        let retryButton = UIButton(configuration: retry, primaryAction: UIAction { [weak self] _ in self?.retry([f.url]) })

        var more = UIButton.Configuration.gray()
        more.image = UIImage(systemName: "ellipsis")
        more.buttonSize = .small
        let moreButton = UIButton(configuration: more)
        moreButton.menu = menu(f)
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.accessibilityLabel = L("grid.more")

        let buttons = UIStackView(arrangedSubviews: [retryButton, moreButton, UIView()])
        buttons.spacing = 8

        let stack = UIStackView(arrangedSubviews: [head, link, hint, details, buttons])
        stack.axis = .vertical
        stack.spacing = 6
        stack.setCustomSpacing(10, after: details)
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: 4, leading: 0, bottom: 4, trailing: 0)
        return stack
    }

    private func label(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .preferredFont(forTextStyle: style)
        l.adjustsFontForContentSizeCategory = true
        l.textColor = color
        l.numberOfLines = 0
        return l
    }

    private func menu(_ f: FailedLink) -> UIMenu {
        var items: [UIMenuElement] = []
        if let url = URL(string: f.url), url.scheme?.hasPrefix("http") == true {
            items.append(UIAction(title: L("download.failed.openPost"), image: UIImage(systemName: "safari")) { _ in UIApplication.shared.open(url) })
        }
        items.append(UIAction(title: L("download.failed.copyLink"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = f.url })
        if f.needsCookie, onAddCookie != nil {
            items.append(UIAction(title: L("download.failed.goToCookies"), image: UIImage(systemName: "key")) { [weak self] _ in self?.onAddCookie?() })
        }
        items.append(UIMenu(options: .displayInline, children: [
            UIAction(title: L("download.failed.remove"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.remove([f.url]) },
        ]))
        return UIMenu(children: items)
    }

    private func retry(_ urls: [String]?) {
        do {
            let n = try Core.retryDownloads(urls)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            rebuild()
            if urls == nil || n > 1 { toast(L("download.failed.retried", n)) }
        } catch { alert(L("common.couldNotStartDownload"), error.localizedDescription) }
    }

    private func remove(_ urls: [String]?) {
        do { try Core.forgetDownloads(urls); rebuild() } catch { alert(L("models.error"), error.localizedDescription) }
    }

    private func confirmRemoveAll() {
        let a = UIAlertController(title: L("download.failed.removeAll"), message: L("download.failed.removeAll.confirm", failures.count), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("download.failed.removeAll"), style: .destructive) { [weak self] _ in self?.remove(nil) })
        present(a, animated: true)
    }

    private func toast(_ text: String) {
        let a = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        present(a, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { a.dismiss(animated: true) }
    }
}
