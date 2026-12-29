"""Compile the production value types without loading the app or a user's library."""
from pathlib import Path
import json, subprocess, tempfile, os
root = Path(__file__).resolve().parents[3]
activity = (root / 'Apple/Shared/Services/ActivityCenter.swift').read_text()
core = (root / 'Apple/Shared/Core/Core.swift').read_text()
tagger = (root / 'Apple/Shared/AI/AutoTagger.swift').read_text()
sync = (root / 'Apple/Shared/Services/SyncService.swift').read_text()
def section(s, start, end): return s[s.index(start):s.index(end, s.index(start))]
source = 'import Foundation\n' + section(activity, 'struct CoreActivity:', '/// Polls every source')
# stand-ins for what the cards ask of the rest of the app
source += '''
enum ActivityCenter { static func bytes(_ b: UInt64) -> String { "\\(b)" } }
enum ModelCatalog { struct Model { let displayName: String }; static func find(_ repo: String) -> Model? { nil } }
@MainActor final class AutoTagger { static let shared = AutoTagger(); var lastError: String? }
@MainActor final class SyncService { static let shared = SyncService(); var stateText = "等待连接其他设备" }
'''
source += 'enum Core {\n' + section(core, '    struct MediaScope:', '    static func postScope(') + '\n}\n'
source += '''struct SyncFixture {
 struct Peer { var lastSync: UInt64; var lastError: String? }
 struct Status { var syncing = 0; var failed: [String:String]? = nil; var peers: [Peer] = [] }
 var hasAccount = true
 var localNetworkDenied = false
 var status: Status? = nil
'''+section(sync, '    var stateText:', '    static var deviceName:')+'\n}\n'
source += '''
enum TaggingStep { case stop, pause, resume, cancel }
extension Core { nonisolated(unsafe) static var paused = false; static func taggingControl(_ s: TaggingStep) { paused = s == .pause } }
final class TaggerFixture {
 var paused = false
 func post() {}
 func follow() {}
'''+section(tagger, '    /// The person\'s stop:', '    private func start(')+'\n}\n'
source += r'''
func card(_ kind: String, _ state: String, _ progress: Double, _ more: String = "") -> Activity {
 let json = "{\"kind\":\"\(kind)\",\"state\":\"\(state)\",\"progress\":\(progress),\"previewIsVideo\":false,\"done\":2,\"total\":10\(more)}"
 return MainActor.assumeIsolated { Activity(try! JSONDecoder().decode(CoreActivity.self, from: Data(json.utf8)))! }
}
for outcome in ["cancelled", "paused", "failed", "partial", "unknown"] {
 let ended = card("download", outcome, 0.2)
 precondition(ended.progress == 0.2 && !ended.title.contains("已完成"), outcome)
}
let succeeded = card("download", "succeeded", 1)
precondition(succeeded.progress == 1 && succeeded.title.contains("已完成"))
precondition(card("model", "failed", 0.3, ",\"error\":\"网络错误\"").detail == "网络错误")
precondition(card("sync", "succeeded", 1).title == "等待连接其他设备")
print("PASS: cancellation/failure/unknown outcomes never fabricate completion")
var scope = Core.MediaScope(ids: ["a", "b", "pending"], pendingCount: 1, userTags: ["a": ["cat"]])
precondition(scope.commonTags(["a"]).contains("cat"))
precondition(!scope.commonTags(scope.ids).contains("cat"))
precondition(scope.taggedCount("cat", ids: scope.ids) == 1)
for id in scope.ids { scope.userTags[id] = ["cat"] }
precondition(scope.commonTags(scope.ids).contains("cat"))
precondition(scope.commonTags([]).isEmpty)
print("PASS: switching from one media to the whole post allows missing tags to be filled")
var sync = SyncFixture()
precondition(sync.stateText == "正在读取同步状态")
sync.status = .init()
precondition(sync.stateText == "等待连接其他设备")
sync.status?.failed = ["peer": "offline"]
precondition(sync.stateText.contains("失败"))
sync.status?.failed = nil
sync.status?.peers = [.init(lastSync: 1000, lastError: nil)]
precondition(sync.stateText.hasPrefix("上次同步成功于"))
print("PASS: idle/missing/error sync states never claim synchronized")
let tagger = TaggerFixture()
for step in [tagger.stop, tagger.resume, tagger.interrupt] {
 tagger.pause()
 precondition(tagger.paused && Core.paused)
 step()
 precondition(tagger.paused == Core.paused, "the app and the core disagree about the pause")
}
tagger.pause(); tagger.interruptForMemory()
precondition(tagger.paused && Core.paused, "a pause outlives a lack of memory")
print("PASS: the app and the core agree whether tagging is paused")
'''
catalog = json.loads((root / 'Apple/Resources/Localizable.xcstrings').read_text())['strings']
table = {k: v['localizations']['zh-Hans']['stringUnit']['value'] for k, v in catalog.items() if 'zh-Hans' in v.get('localizations', {}) and 'stringUnit' in v['localizations']['zh-Hans']}
strings = 'import Foundation\nlet tlStrings: [String: String] = try! JSONDecoder().decode([String: String].self, from: Data(#"""\n' + json.dumps(table, ensure_ascii=False) + '\n"""#.utf8))\nfunc L(_ key: String, _ args: Any...) -> String { String(format: (tlStrings[key] ?? key).replacingOccurrences(of: "%lld", with: "%@"), arguments: args.map { String(describing: $0) as NSString }) }\n'
with tempfile.TemporaryDirectory(prefix='tl-swift-contracts-') as out:
 p=Path(out); (p/'main.swift').write_text(source)
 # the catalog's own Chinese text, as the app shows it: the checks read what the person would
 (p/'strings.swift').write_text(strings)
 subprocess.run(['swiftc','-module-cache-path',str(p/'cache'),str(p/'main.swift'),str(p/'strings.swift'),'-o',str(p/'checks')],check=True)
 subprocess.run([str(p/'checks')],check=True)
