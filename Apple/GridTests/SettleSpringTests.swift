import XCTest

final class SettleSpringTests: XCTestCase {
    /// A picture 2000 points wide stops where it belongs: it never passes its place, and each of
    /// its edges is less than a point away when the animation ends.
    func testAPictureArrivesWithoutABounce() {
        for s in [SettleSpring.opening, .closing] {
            var before = 0.0
            for i in 0...400 {
                let p = s.progress(at: s.duration * Double(i) / 400)
                XCTAssertLessThanOrEqual(p, 1)
                XCTAssertGreaterThanOrEqual(p, before)
                before = p
            }
            XCTAssertLessThan((1 - before) * 1000, 1)
        }
    }
}
