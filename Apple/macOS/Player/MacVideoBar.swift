import SwiftUI

/// Play, how far, speed, sound: one glass capsule at the bottom of the viewer. Held, it grows to
/// the time alone, and the video follows the mouse.
struct MacVideoBar: View {
    @ObservedObject var video: MacPlayback
    @State private var from: Double?

    static let height: CGFloat = 48, grown: CGFloat = 66

    var body: some View {
        let big = video.scrubbing
        ZStack {
            HStack(spacing: 0) {
                button(video.playing ? "pause.fill" : "play.fill", L(video.playing ? "viewer.pause" : "viewer.play"), "videoPlay") {
                    if video.playing { video.pause() } else { video.play() }
                }
                Spacer()
                speed
                button(video.silent ? "speaker.slash.fill" : "speaker.wave.2.fill", L(video.silent ? "player.unmute" : "player.mute"), "videoMute") { video.toggleSound() }
            }
            .padding(.horizontal, 6)
            .opacity(big ? 0 : 1)
            .scaleEffect(big ? 0.9 : 1)
            .allowsHitTesting(!big)
            VStack(spacing: 7) {
                if big {
                    HStack {
                        Text(Self.exact(video.time)).accessibilityIdentifier("videoTime")
                        Spacer()
                        Text("−" + Self.short(video.duration - video.time))
                    }
                    .font(.callout.weight(.semibold)).monospacedDigit()
                    .transition(.opacity.combined(with: .offset(y: 6)))
                }
                track(big)
            }
            .padding(.leading, big ? 20 : 54)
            .padding(.trailing, big ? 20 : 98)
        }
        .disabled(video.pending)
        .opacity(video.pending ? 0.6 : 1)
        .frame(height: big ? Self.grown : Self.height)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.spring(duration: 0.32, bounce: 0.15), value: big)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("videoBar")
    }

    private var speed: some View {
        Menu {
            Picker(L("player.speed"), selection: $video.speed) {
                ForEach(MacPlayback.speeds, id: \.self) { Text(MacPlayback.speedText($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(MacPlayback.speedText(video.speed)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 44)
        .help(L("player.speed"))
        .accessibilityLabel(L("player.speed"))
        .accessibilityValue(MacPlayback.speedText(video.speed))
        .accessibilityIdentifier("playerSpeed")
    }

    private func button(_ symbol: String, _ label: String, _ id: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func track(_ big: Bool) -> some View {
        GeometryReader { g in
            let done = video.duration > 0 ? min(1, max(0, video.time / video.duration)) : 0
            Rectangle().fill(.primary.opacity(0.14))
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(big ? 0.6 : 0.5)).frame(width: g.size.width * done) }
                .clipShape(Capsule())
                .frame(height: big ? 14 : 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { d in
                    if from == nil {
                        // a click goes there, and the drag on from it
                        let x = d.startLocation.x - g.frame(in: .global).minX
                        from = video.duration * Double(min(1, max(0, x / max(1, g.size.width))))
                        video.beginScrub()
                    }
                    video.scrub(to: (from ?? 0) + Double(d.translation.width / max(1, g.size.width)) * video.duration)
                }.onEnded { _ in from = nil; video.endScrub() })
        }
        .frame(height: big ? 18 : 40)
        .accessibilityElement()
        .accessibilityLabel(L("player.position"))
        .accessibilityValue(Self.short(video.time) + " / " + Self.short(video.duration))
        .accessibilityAdjustableAction { d in
            video.beginScrub()
            video.scrub(to: video.time + (d == .increment ? 5 : -5))
            video.endScrub()
        }
        .accessibilityIdentifier("videoTrack")
    }

    /// 00:10.79
    static func exact(_ t: Double) -> String { let c = Int((max(0, t) * 100).rounded(.down)); return clock(c / 100) + String(format: ".%02d", c % 100) }
    /// 00:40
    static func short(_ t: Double) -> String { clock(Int(max(0, t).rounded())) }
    private static func clock(_ s: Int) -> String { s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60) }
}
