import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    SystemBackup.excludeAll()
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    try? AVAudioSession.sharedInstance().setActive(true)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}

/// Keeps everything the app stores out of iCloud and computer backups. An app cannot take itself
/// off the system's list; its data can be left out. The mark on a folder covers what is in it, also
/// what comes later. It is set again at every launch: replacing a folder drops it.
enum SystemBackup {
    static func excludeAll() {
        let fm = FileManager.default
        // (not there yet at the very first launch, and the library goes into it)
        try? fm.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        var roots = [URL.libraryDirectory, URL.documentsDirectory]
        if let group = Bundle.main.object(forInfoDictionaryKey: "TLAppGroup") as? String, !group.isEmpty,
            let shared = fm.containerURL(forSecurityApplicationGroupIdentifier: group) { roots += [shared, shared.appendingPathComponent("Library", isDirectory: true)] }
        for root in roots where fm.fileExists(atPath: root.path) {
            // (the folders inside too, so nothing rests on one mark alone)
            let inside = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for url in [root] + inside {
                do { try exclude(url) }
                // folders of the system's own in there refuse it: the one above covers them
                catch { if url == root { NSLog("backup: %@: %@", url.lastPathComponent, error.localizedDescription) } }
            }
        }
    }

    private static func exclude(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
