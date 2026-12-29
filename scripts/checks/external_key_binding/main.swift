// Regression check (review 2026-10-21, finding 1): an external model's API key is bound to the
// service it was entered for, so a model URL changed on another device (the list syncs, keys
// never do) cannot send the key to a new address. Compiled against the real ExternalModels.swift
// with small stand-ins for Core, the keychain and the model engine: scripts/checks/run.sh
import Foundation
import CoreImage

enum Core {
    /// the core's list (core/src/ai/services.rs)
    nonisolated(unsafe) static var services: [ExternalModel] = []
    static func aiServices() -> [ExternalModel] { services }
    static func aiServiceSave(_ m: ExternalModel) throws { aiServiceRemove(m.id); services.append(m) }
    static func aiServiceRemove(_ id: String) { services.removeAll { $0.id == id } }
    /// as the core reads an address (its own tests: `keys_are_bound_to_scheme_host_and_port`)
    static func aiServiceOrigin(_ m: ExternalModel) -> String? {
        guard let u = URL(string: m.url), let scheme = u.scheme?.lowercased(), let host = u.host?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(u.port ?? (scheme == "https" ? 443 : 80))"
    }
    static func aiPrompt(_ model: String) -> AIEngine.Prompt? { nil }
    static func aiPromptSave(_ p: AIEngine.Prompt, forModel model: String) {}
    /// what the app hands the core for a service (the core sends the request)
    nonisolated(unsafe) static var captured: [String: Any]?
    static func aiServiceModels(_ service: [String: Any]) throws -> [String] { captured = service; return ["audit-model"] }
    static func aiTag(_ request: [String: Any]) throws -> [String] { captured = request["model"] as? [String: Any]; return [] }
}
enum Keychain {
    static var items: [String:String] = [:]
    static func get(_ k:String)->String? {items[k]}
    @discardableResult static func set(_ k:String,_ v:String?)->Bool {items[k]=v;return true}
}
enum AppLog { static func error(_ area: String, _ text: String) { print("FAIL ", text); exit(1) } }
enum ModelStore {static let changed=Notification.Name("test-models")}
enum AIEngine {
    struct Prompt: Codable, Equatable {
        var system=""; var prompt=""; var context=""; var existing=""; var vocabulary=""
        static let changed=Notification.Name("test-prompt")
        static let defaults=Prompt()
    }
    static func cleanContext(_ s:String?)->String? {s}
    static func parseTags(_ s:String)->[String] {[]}
}
struct BoundaryHarness {
    static func main() async throws {
        var m=ExternalModel(id:"ext:audit",name:"test",url:"https://original.example/v1",model:"audit-model")
        m.apiKey="SYNTHETIC_TEST_KEY_ONLY"
        ExternalModels.save(m)
        m.url="https://changed-by-peer.example/v1"
        Core.services=[m]
        _ = try await ExternalAI.models(ExternalModels.find(m.id)!)
        let service=Core.captured ?? [:]
        let key=service["key"] as? String
        print("Synced endpoint change -> url=\(service["url"] ?? "nil"), key=\(key ?? "nil")")
        if key != nil { print("FAIL the key followed the URL"); exit(1) }
    }
}
// more cases
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { exit(1) } }
var n = ExternalModel(id: "ext:two", name: "t", url: "https://api.x.ai/v1", model: "m")
n.apiKey = "K1"
check(ExternalModels.find("ext:two") == nil, "not saved yet")
check(n.apiKey == "K1", "key readable for the URL it was entered for")
n.url = "https://API.x.ai:443/v1/chat/completions"
check(n.apiKey == "K1", "same origin (case, default port, path) keeps the key")
n.url = "https://evil.example/v1"
check(n.apiKey == nil, "another host: no key")
n.url = "https://api.x.ai/v1"
check(n.apiKey == "K1", "back to the bound origin: key again")
n.apiKey = nil
check(Keychain.get("ai.keyorigin.ext:two") == nil && n.apiKey == nil, "clearing removes the binding")
Keychain.items["ai.key.ext:old"] = "LEGACY"
let old = ExternalModel(id: "ext:old", name: "", url: "http://127.0.0.1:11434", model: "")
check(old.apiKey == "LEGACY" && Keychain.get("ai.keyorigin.ext:old") == "http://127.0.0.1:11434", "legacy key binds to where it points now")
var moved = old; moved.url = "http://other.example"
check(moved.apiKey == nil, "and then does not follow a changed URL")
try await BoundaryHarness.main()
