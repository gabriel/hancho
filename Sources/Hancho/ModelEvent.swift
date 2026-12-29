import FritzChatCore
import FritzChatUI

struct ModelEvent: Decodable, Sendable {
    enum Kind: String, Decodable {
        case progress, loading, loaded, unloaded, generating, delta, complete, error, repository, imported
    }
    let type: Kind
    var text: String?
    var message: String?
    var truncated: Bool?
    var fraction: Double?
    var downloaded: UInt64?
    var total: UInt64?
    var bytesPerSecond: UInt64?
    var status: String?
    var modelMemory: LocalModelMemory?
    var modelID: String?
    var generation: UInt64?
    var toolCalling: Bool?
    var memoryFailure: LocalMemoryFailure?
    var usage: LocalModelUsage?
    var timing: LocalModelTiming?
    var repository: HuggingFaceRepository?
    var file: LocalFile?

    var error: ChatFailure? {
        guard type == .error else { return nil }
        return ChatFailure(message ?? "Local inference failed.", memoryFailure: memoryFailure)
    }

    var progress: LocalModelInstallState {
        guard status == "downloading", let downloaded, let total else { return .checking }
        return .downloading(downloaded: downloaded, total: total, bytesPerSecond: bytesPerSecond)
    }
}
