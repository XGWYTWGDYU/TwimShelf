import Foundation

/// The spring of a picture that opens from its tile and goes back into it: critically damped, so
/// it never passes its place, and long enough to have arrived when it ends. (With less damping it
/// went 2 % too far, was cut off there, and jumped back as the viewer took over.)
struct SettleSpring {
    let stiffness: Double
    let duration: Double
    var damping: Double { 2 * stiffness.squareRoot() }

    static let opening = SettleSpring(stiffness: 576, duration: 0.4)
    static let closing = SettleSpring(stiffness: 784, duration: 0.34)

    /// How far along it is after `t` seconds, 0…1 (mass 1, starting at rest).
    func progress(at t: Double) -> Double {
        let w = stiffness.squareRoot(), z = damping / (2 * w)
        if z >= 1 { return 1 - (1 + w * t) * exp(-w * t) }
        let d = w * (1 - z * z).squareRoot()
        return 1 - exp(-z * w * t) * (cos(d * t) + z * w / d * sin(d * t))
    }
}
