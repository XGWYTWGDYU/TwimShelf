import Foundation
import CoreImage
import ImageIO
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A tagging model behind an HTTP API, used exactly like a built-in one: it can be the default,
/// gets its own prompt, and appears in every "AI 重新标记" menu.
///
/// One protocol covers nearly every service: OpenAI-style Chat Completions with an image part
/// (OpenAI, xAI Grok, OpenRouter, Ollama, LM Studio, vLLM, llama.cpp server …).
/// Only a URL → a local server (no key; the model is the server's first one unless named).
/// URL + key + model → a cloud service.
struct ExternalModel: Codable, Hashable, Identifiable {
    /// "ext:" + a random id; the same on every device (the list is synced).
    var id: String
    var name: String
    var url: String
    var model: String

    static func new() -> ExternalModel { ExternalModel(id: "ext:" + UUID().uuidString.lowercased(), name: "", url: "", model: "") }

    /// The API key lives in this device's keychain only; it is never synced. It is bound to the
    /// service it was entered for (scheme, host, port): the list of models does sync, so another
    /// device can change a model's URL, and the key must not follow it to a new address (it reads
    /// as nil there, until it is entered again for the new one).
    var apiKey: String? {
        get {
            guard let key = Keychain.get("ai.key." + id).flatMap({ $0.isEmpty ? nil : $0 }) else { return nil }
            guard let here = origin else { return nil }
            if let bound = Keychain.get("ai.keyorigin." + id), !bound.isEmpty { return bound == here ? key : nil }
            Keychain.set("ai.keyorigin." + id, here)    // a key saved before keys were bound: bound to where it points now
            return key
        }
        nonmutating set {
            let key = (newValue?.isEmpty ?? true) ? nil : newValue
            Keychain.set("ai.key." + id, key)
            Keychain.set("ai.keyorigin." + id, key == nil ? nil : origin)
        }
    }

    /// "scheme://host:port" of its URL, as the core reads it; nil: it cannot be asked there.
    var origin: String? { Core.aiServiceOrigin(self) }
    var isLocal: Bool { apiKey == nil }
    var kindLabel: String { isLocal ? L("models.external.local") : L("models.external.cloud") }
    var title: String { name.isEmpty ? (model.isEmpty ? host : model) : name }
    var host: String { URL(string: url)?.host ?? url }
}

/// The external models: the core's list (core/src/ai/services.rs), the same on every device of the
/// account.
enum ExternalModels {
    static let changed = Notification.Name("ExternalModelsChanged")

    static func isExternal(_ id: String) -> Bool { id.hasPrefix("ext:") }

    static var all: [ExternalModel] { Core.aiServices() }
    static func find(_ id: String) -> ExternalModel? { all.first { $0.id == id } }

    static func save(_ m: ExternalModel) {
        do { try Core.aiServiceSave(m) } catch { AppLog.error("ai", "\(error)") }
        notify()
    }
    static func remove(_ id: String) {
        find(id)?.apiKey = nil
        Core.aiServiceRemove(id)
        notify()
    }
    private static func notify() {
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: ModelStore.changed, object: nil)
    }
}

/// Each model's prompt, kept by the core: shared by every device of the account, whenever a device
/// gets that model. A model that never had one starts from the default.
enum ModelPrompts {
    static let changed = AIEngine.Prompt.changed

    static func prompt(forModel model: String) -> AIEngine.Prompt { Core.aiPrompt(model) ?? AIEngine.Prompt.defaults }

    /// Also when it is the default: this model then stays on it, whatever an old setting says.
    static func save(_ p: AIEngine.Prompt, forModel model: String) {
        Core.aiPromptSave(p, forModel: model)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

/// Services as the core reaches them (core/src/ai/external.rs): the app keeps their list and keys.
enum ExternalAI {
    /// The server's models.
    static func models(_ m: ExternalModel) async throws -> [String] {
        let service: [String: Any] = ["id": m.id, "url": m.url, "model": m.model, "key": m.apiKey as Any]
        return try await Task.detached { try Core.aiServiceModels(service) }.value
    }

    /// Expensive to make and safe to share between threads.
    private static let imageContext = CIContext()

    static func jpeg(_ image: CIImage) -> Data? {
        guard let cg = imageContext.createCGImage(image, from: image.extent) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    /// "测试": the tags for a plain grey picture, or why there are none.
    static func test(_ m: ExternalModel) async throws -> [String] {
        let request: [String: Any] = ["model": ["kind": "external", "id": m.id, "url": m.url, "model": m.model, "key": m.apiKey as Any], "image": ""]
        return try await Task.detached { try Core.aiTag(request) }.value
    }
}
