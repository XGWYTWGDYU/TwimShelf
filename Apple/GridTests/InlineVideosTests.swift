import AVFoundation
import XCTest

/// What `InlineVideos` and the grid need of a media (the app's own type comes with the whole core).
struct FeedItem {
    let mediaId: String
    var fileURL = URL(fileURLWithPath: "/dev/null")
    var postId = ""
    var ordinal = 0
    var kind = Kind.video
    let isOffloaded = false
    enum Kind { case photo, video }
}

/// A muted player with a sound track opens the Mac's sound output each time it plays or pauses, and
/// the main thread waits for it: scrolling past videos stood still for seconds. So a card's player
/// has no sound, until the viewer borrows it.
@MainActor
final class InlineVideosTests: XCTestCase {
    private final class Card {}

    private func soundIsOn(_ p: AVPlayer) -> [Bool] {
        (p.currentItem?.tracks ?? []).filter { $0.assetTrack?.mediaType == .audio }.map(\.isEnabled)
    }

    func testACardsVideoHasSoundOnlyInTheViewer() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sound.mp4")
        let item = FeedItem(mediaId: "a", fileURL: file), card = Card()
        var player: AVPlayer?
        let videos = InlineVideos<Card>(attach: { _, p in player = p }, detach: { _, _ in }, frameReady: { _, _ in })
        videos.show([(host: card, item: item, playing: true)])
        for _ in 0..<500 where player == nil { try await Task.sleep(for: .milliseconds(10)) }
        let p = try XCTUnwrap(player)
        XCTAssertEqual(soundIsOn(p), [false], "on the card")
        XCTAssertGreaterThan(p.rate, 0, "and it plays")

        let lent = try XCTUnwrap(videos.lend(for: card, item: item))
        XCTAssertEqual(soundIsOn(lent), [true], "in the viewer")
        videos.giveBack(lent)
        XCTAssertEqual(soundIsOn(lent), [false], "back on the card")
        videos.stopAll()
    }
}
