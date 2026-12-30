import CoreGraphics
import Foundation

/// 仅在空闲时标记: automatic tagging with a model on this Mac waits until nobody has touched the keyboard
/// and the mouse for five minutes, and makes way as soon as someone does. What waits is the core's
/// rule (`hold` in core/src/tagging/mod.rs).
@MainActor
final class IdleTagging {
    static let shared = IdleTagging()
    static let after: TimeInterval = 300
    private static let key = "ai.idleOnly"
    private var timer: Timer?
    private var held = false

    var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: Self.key) }
        set { UserDefaults.standard.set(newValue, forKey: Self.key); check() }
    }

    /// Before tagging starts, whenever the switches change, and every two seconds while it is on.
    func check() {
        let on = isOn && ModelStore.shared.autoTag
        if on, timer == nil {
            let t = Timer(timeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { IdleTagging.shared.check() } }
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !on { timer?.invalidate(); timer = nil }
        let wait = on && Self.idleSeconds < Self.after
        guard wait != held else { return }
        held = wait
        AutoTagger.shared.hold(wait)
    }

    /// Since the last key, click, scroll or movement, in any app.
    private static var idleSeconds: TimeInterval {
        CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? 0
    }
}
