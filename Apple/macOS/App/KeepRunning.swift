import SwiftUI

/// 关闭窗口后继续运行: TwimShelf goes on without its window (downloads, sync, tagging, links from the
/// browser) and stays in the Dock, where a click brings the window back.
enum KeepRunning {
    private static let key = "app.keepRunning"
    static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Before it had a switch, it came with 开机自启: that is what it starts as, once.
    static func settle() {
        if UserDefaults.standard.object(forKey: key) == nil { isOn = LoginItem.isOn }
    }
}

struct KeepRunningRow: View {
    @State private var on = KeepRunning.isOn
    var body: some View {
        ToggleRow(symbol: "macwindow", color: .indigo, title: L("settings.keepRunning"), detail: L("settings.keepRunning.detail"),
                  isOn: Binding(get: { on }, set: { on = $0; KeepRunning.isOn = $0 }))
            .accessibilityIdentifier("keepRunning")
    }
}
