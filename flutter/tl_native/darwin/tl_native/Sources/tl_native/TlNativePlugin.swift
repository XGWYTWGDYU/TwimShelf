import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import Flutter
import UIKit
#else
import FlutterMacOS
#endif

/// `tl/native`: what Dart would do slowly or cannot do at all (video posters, the MLX engine).
public final class TlNativePlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #else
    let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(name: "tl/native", binaryMessenger: messenger)
    registrar.addMethodCallDelegate(TlNativePlugin(), channel: channel)
    #if os(iOS)
    // the window is there once the app has started
    drop = TlNativeDrop(channel: channel)
    let drag = TlNativeDrag(channel: channel)
    Self.drag = drag
    DispatchQueue.main.async {
      let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
      guard let window = scene?.windows.first else { return }
      if let drop { window.addInteraction(UIDropInteraction(delegate: drop)) }
      let out = UIDragInteraction(delegate: drag)
      out.isEnabled = true  // (on an iPhone it is off unless asked for)
      window.addInteraction(out)
    }
    #endif
  }

  #if os(iOS)
  private static var drop: TlNativeDrop?
  private static var drag: TlNativeDrag?
  #endif

  /// Poster frames decode in parallel, a few at a time (hardware decoders are few).
  private let posters = OperationQueue()

  override init() {
    posters.maxConcurrentOperationCount = 3
    posters.qualityOfService = .userInitiated
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if PlatformInfo.handle(call.method, call.arguments, result) { return }
    if LocalAIBridge.handle(call, args, result) { return }
    switch call.method {
    case "posterFrame":
      guard let path = args["path"] as? String, let out = args["out"] as? String,
            let sides = args["sides"] as? [Int], !sides.isEmpty else {
        return result(FlutterError(code: "arguments", message: nil, details: nil))
      }
      let at = (args["atMs"] as? Int) ?? 500
      posters.addOperation {
        let ok = (args["whole"] as? Bool) == true
          ? Self.wholeFrame(path: path, atMs: at, longSide: sides[0], out: out)
          : Self.posterFrame(path: path, atMs: at, sides: sides, out: out)
        DispatchQueue.main.async { result(ok) }
      }
    #if os(iOS)
    case "dragReady":
      Self.drag?.ready(args)
      result(nil)
    #endif
    case "sharesRoot":
      // the app's own folder for what is dropped on its window
      result(URL.applicationSupportDirectory.appendingPathComponent("Shares", isDirectory: true).path)
    case "appPaths":
      // the app itself (存储空间)
      result([Bundle.main.bundlePath])
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// One frame of the video, decoded once by the system's (hardware) decoder at the size the
  /// largest poster needs, then cropped to a square and written as a JPEG for every size asked
  /// for: `out` with `{side}` replaced. The same as the native apps' grid posters.
  static func posterFrame(path: String, atMs: Int, sides: [Int], out: String) -> Bool {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    let largest = CGFloat(sides.max() ?? 512)
    // the short side must reach the poster's side after the square crop
    gen.maximumSize = CGSize(width: largest * 4, height: largest * 4)
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    let seconds = CMTimeGetSeconds(asset.duration)
    let at = Double(atMs) / 1000
    let time = CMTime(seconds: seconds.isFinite && seconds > 0 ? min(at, seconds * 0.5) : 0, preferredTimescale: 600)
    guard let frame = try? gen.copyCGImage(at: time, actualTime: nil) else { return false }
    let short = min(frame.width, frame.height)
    guard short > 0, let square = frame.cropping(to: CGRect(x: (frame.width - short) / 2, y: (frame.height - short) / 2, width: short, height: short)) else { return false }
    for side in sides {
      guard let scaled = scale(square, to: min(side, short)) ?? (side >= short ? square : nil) else { return false }
      let target = URL(fileURLWithPath: out.replacingOccurrences(of: "{side}", with: String(side)))
      try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      let partial = target.appendingPathExtension("partial")
      guard let dest = CGImageDestinationCreateWithURL(partial as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
      CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
      guard CGImageDestinationFinalize(dest) else { return false }
      _ = try? FileManager.default.removeItem(at: target)
      guard (try? FileManager.default.moveItem(at: partial, to: target)) != nil else { return false }
    }
    return true
  }

  /// One frame in the video's own shape (a card of 浏览 shows it until the video plays), its long
  /// side no longer than asked: `out` with `{side}` replaced.
  static func wholeFrame(path: String, atMs: Int, longSide: Int, out: String) -> Bool {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: longSide, height: longSide)
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    let seconds = CMTimeGetSeconds(asset.duration)
    let at = Double(atMs) / 1000
    let time = CMTime(seconds: seconds.isFinite && seconds > 0 ? min(at, seconds * 0.5) : 0, preferredTimescale: 600)
    guard let frame = try? gen.copyCGImage(at: time, actualTime: nil) else { return false }
    let target = URL(fileURLWithPath: out.replacingOccurrences(of: "{side}", with: String(longSide)))
    try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    let partial = target.appendingPathExtension("partial")
    guard let dest = CGImageDestinationCreateWithURL(partial as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, frame, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return false }
    _ = try? FileManager.default.removeItem(at: target)
    return (try? FileManager.default.moveItem(at: partial, to: target)) != nil
  }

  /// Draws on an opaque white canvas (JPEG has no alpha), at exactly side × side.
  private static func scale(_ image: CGImage, to side: Int) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    return ctx.makeImage()
  }
}

#if os(iOS)
/// Media dragged onto the window: copied to the temporary folder and handed to Dart (`DropImport`).
final class TlNativeDrop: NSObject, UIDropInteractionDelegate {
  private let channel: FlutterMethodChannel
  init(channel: FlutterMethodChannel) { self.channel = channel }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    // (what this app drags itself is in the library already)
    session.localDragSession == nil && session.hasItemsConforming(toTypeIdentifiers: [UTType.image.identifier, UTType.movie.identifier, UTType.folder.identifier])
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    UIDropProposal(operation: .copy)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped-" + UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let group = DispatchGroup()
    let lock = NSLock()
    var paths: [String] = []
    for (i, item) in session.items.enumerated() {
      let p = item.itemProvider
      let type = [UTType.movie, .image, .folder].first { t in p.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: t) == true } }
      guard let type else { continue }
      group.enter()
      p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        defer { group.leave() }
        guard let url else { return }
        let to = dir.appendingPathComponent("\(i)_" + url.lastPathComponent)
        if (try? FileManager.default.copyItem(at: url, to: to)) != nil {
          lock.lock(); paths.append(to.path); lock.unlock()
        }
      }
    }
    group.notify(queue: .main) { [channel] in channel.invokeMethod("dropped", arguments: paths.sorted()) }
  }
}

/// Media dragged out of a grid drawn by Flutter. The system asks at once what a touch lifts, so Dart
/// says it beforehand, when the finger comes down; the files are asked for after the drop.
final class TlNativeDrag: NSObject, UIDragInteractionDelegate {
  private struct Batch { let id: Int, names: [String], place: CGRect, picture: UIImage? }
  private let channel: FlutterMethodChannel
  private var batch: Batch?
  init(channel: FlutterMethodChannel) { self.channel = channel }

  func ready(_ a: [String: Any]) {
    guard let id = a["batch"] as? Int, let names = a["names"] as? [String], !names.isEmpty, let at = a["at"] as? [Double], at.count == 4 else {
      batch = nil
      return
    }
    batch = Batch(id: id, names: names, place: CGRect(x: at[0], y: at[1], width: at[2], height: at[3]),
                  picture: Self.picture((a["pixels"] as? FlutterStandardTypedData)?.data, a["width"] as? Int ?? 0, a["height"] as? Int ?? 0))
  }

  private static func picture(_ data: Data?, _ w: Int, _ h: Int) -> UIImage? {
    guard let data, w > 0, h > 0, data.count >= w * h * 4, let from = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: from, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent).map { UIImage(cgImage: $0) }
  }

  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
    guard let batch, let view = interaction.view, batch.place.contains(session.location(in: view)) else { return [] }
    session.localContext = batch.id
    return batch.names.enumerated().map { i, name in
      let p = NSItemProvider()
      p.suggestedName = (name as NSString).deletingPathExtension
      let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
      p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { [channel] done in
        DispatchQueue.main.async {
          channel.invokeMethod("dragFile", arguments: [batch.id, i]) { path in
            if let path = path as? String { done(URL(fileURLWithPath: path), false, nil) } else { done(nil, false, CocoaError(.fileNoSuchFile)) }
          }
        }
        return nil
      }
      let item = UIDragItem(itemProvider: p)
      // (one picture for the whole batch; the system counts the rest)
      if i == 0 { item.localObject = Lifted(place: batch.place, picture: batch.picture) }
      return item
    }
  }

  private final class Lifted {
    let place: CGRect, picture: UIImage?
    init(place: CGRect, picture: UIImage?) { (self.place, self.picture) = (place, picture) }
  }

  func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: UIDragSession) -> UITargetedDragPreview? {
    guard let lifted = item.localObject as? Lifted, let view = interaction.view else { return nil }
    let iv = UIImageView(image: lifted.picture)
    iv.contentMode = .scaleAspectFill
    iv.clipsToBounds = true
    iv.frame = CGRect(origin: .zero, size: lifted.place.size)
    return UITargetedDragPreview(view: iv, parameters: UIDragPreviewParameters(),
                                 target: UIDragPreviewTarget(container: view, center: CGPoint(x: lifted.place.midX, y: lifted.place.midY)))
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
    channel.invokeMethod("dragBegan", arguments: session.localContext as? Int)
  }
}
#endif
