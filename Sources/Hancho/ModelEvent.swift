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
    var usage: LocalModelUsage?
    var timing: ReplyTiming?
    var repository: HuggingFaceRepository?
    var file: LocalFile?

    var progress: LocalModelInstallState {
        guard status == "downloading", let downloaded, let total else { return .checking }
        return .downloading(downloaded: downloaded, total: total, bytesPerSecond: bytesPerSecond)
    }
}

/// Monotonic native timings, starting just before prompt processing.
struct ReplyTiming: Decodable, Sendable {
    let elapsed: Double
    let firstText: Double?
}
