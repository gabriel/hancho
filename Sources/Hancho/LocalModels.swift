import Foundation
import FritzChatCore

enum ModelFormat: String, CaseIterable, Decodable, Sendable {
    case gguf = "GGUF"
    case mlx = "MLX"
    case safetensors = "Safetensors"

    /// Opened folders have no catalog ID. MLX affine checkpoints carry
    /// quantization metadata in the same config used by the native loader.
    static func opened(_ path: String) -> Self {
        let url = URL(filePath: path)
        guard url.pathExtension.lowercased() != "gguf" else { return .gguf }
        let config = url.appending(path: "config.json")
        guard let size = try? config.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 << 20,
              let data = try? Data(contentsOf: config),
              let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .safetensors }
        return metadata["quantization"] is [String: Any] || metadata["quantization_config"] is [String: Any]
            ? .mlx : .safetensors
    }
}

/// Files explicitly opened or imported by the user. Chat references use the
/// absolute path so a missing file cannot silently select a different model.
struct LocalFile: Decodable, Sendable {
    let path: String
    let name: String
    let size: UInt64
    let context: UInt32
    let repository: String?
}

/// Adapt the pinned native catalog and the user's local files to the same rows.
struct LocalModel: LocalModelMetadata, Identifiable, Decodable {
    let id: String
    let name: String
    let file: String
    let family: String
    let size: UInt64
    let memoryGB: Int
    let contextTokens: UInt32
    let repository: String?
    private struct Shard: Decodable, Sendable {
        let file: String
        let size: UInt64
    }
    private var checkpointFormat: ModelFormat?
    var format: ModelFormat { checkpointFormat ?? .gguf }
    private var shards: [Shard]?
    private var catalogDisplayName: String?
    private var description: String?
    private var capabilities: [String]?
    private var tests: [String: Bool]?
    private var abliterated: Bool?
    private var archived: Bool?
    private var diskBackedBytes: UInt64?
    private var reasoning: [ModelGuidance.Option]?
    private(set) var modelSpecs: LocalModelSpecs?
    private(set) var modelSHA256: String?
    private(set) var quantization: String?
    private(set) var releaseDate: String?
    private(set) var runtimeVerified: Bool?
    private(set) var localEvaluation: LocalModelEvaluation?
    private(set) var hardwareVerifications: [LocalModelVerification]?
    private(set) var kvCacheEstimate: KVCacheEstimate?

    private enum CodingKeys: String, CodingKey {
        case id, name, file, size, shards, family, repository, description, capabilities, abliterated, archived
        case checkpointFormat = "format"
        case catalogDisplayName = "display_name"
        case memoryGB = "memory_gb"
        case contextTokens = "context"
        case tests = "capability_tests"
        case diskBackedBytes = "disk_backed_weight_bytes"
        case reasoning = "reasoning_options"
        case modelSpecs = "model_specs"
        case modelSHA256 = "sha256"
        case quantization
        case releaseDate = "release_date"
        case runtimeVerified = "runtime_verified"
        case localEvaluation = "local_evaluation"
        case hardwareVerifications = "hardware_verifications"
        case kvCacheEstimate = "kv_cache_estimate"
    }

    init(file: LocalFile) {
        id = file.path
        checkpointFormat = .opened(file.path)
        name = file.name
        self.file = URL(filePath: file.path).lastPathComponent
        family = LocalModelComparison.importedFamily(name: file.name, file: self.file, repository: file.repository)
        repository = file.repository
        size = file.size
        memoryGB = Int(ceil(Double(file.size) / 1_073_741_824)) + 4
        contextTokens = file.context
    }

    var displayName: String {
        if let label = catalogDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        // Strip the download suffix from older catalog labels. Leave imported filenames alone.
        guard !isFile else { return name }
        return name.replacing(#/ \(\d+(?:\.\d+)?B-[\w-]+\)$/#, with: "")
    }

    var modelFilename: String? { file }
    var searchTerms: [String] { [file, repository].compactMap { $0 } }
    var isFile: Bool { id.hasPrefix("/") }
    var requiresMetal: Bool { true }
    var isArchived: Bool { archived == true }
    var isAbliterated: Bool { abliterated == true }
    var residentWeightBytes: UInt64 { size - min(size, diskBackedBytes ?? 0) }
    var downloadSource: String? { repository == nil ? nil : "Hugging Face" }
    var context: ModelContext? { ModelContext(windowTokens: contextTokens, source: .catalog) }
    var catalogCapabilities: [String] {
        LocalModelCapabilities.tags(capabilities, tests: tests, runtimeVerified: runtimeVerified)
    }

    // The runtime measures both modes at load. A RAM tier alone cannot tell
    // whether switching cache precision will help on this Mac.
    func recommendsQuantizedKVCache(on hardware: LocalModelHardware) -> Bool { false }

    var guidance: ModelGuidance {
        let option = reasoning?.first { $0.default != nil }
        // This Qwen4 IQ1_M build can spend the entire reply thinking. Scope
        // the chat default to these weights, including in refreshed catalogs.
        if modelSHA256 == "0c243c91b96f7c62ec0e8a6ba09934475bdc58155a577ca4f19fbc04f7c503d8",
           let option, option.choices.contains(.none) {
            let warning = "This build can repeat itself or run out of space before answering. Try IQ3_XXS for more reliable replies."
            return ModelGuidance(description: [description, warning].compactMap { $0 }.joined(separator: " "),
                                 efforts: option.choices, defaultEffort: ChatReasoningEffort.none, reasons: true)
        }
        return ModelGuidance(description: description, efforts: option?.choices ?? [], defaultEffort: option?.default,
                             reasons: capabilities?.contains("Reasoning") == true)
    }

    func isInstalled(in directory: URL) -> Bool {
        let manager = FileManager.default
        guard let shards else { return manager.isReadableFile(atPath: url(in: directory).path) }
        if format != .gguf {
            guard let info = try? manager.attributesOfItem(atPath: url(in: directory).path),
                  info[.type] as? FileAttributeType == .typeDirectory else { return false }
        }
        return !shards.isEmpty && shards.allSatisfy { part in
            let path = directory.appending(path: part.file).path
            guard let info = try? manager.attributesOfItem(atPath: path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  (info[.size] as? NSNumber)?.uint64Value == part.size else { return false }
            return manager.isReadableFile(atPath: path)
        }
    }

    func url(in directory: URL) -> URL {
        isFile ? URL(filePath: id) : directory.appending(path: file)
    }
}

struct Message: Codable, Equatable, Sendable {
    enum Role: String, Codable { case user, assistant }
    let role: Role
    let content: String
}

struct ModelRequest: Encodable, Sendable {
    enum Operation: String, Encodable { case download, lookup, `import`, inspect, load, unload, resize, chat, serve }
    let operation: Operation
    var grow: Bool?
    var directory: String?
    var model: String?
    var messages: [Message]?
    var effort: ChatReasoningEffort?
    var ticket: UInt64?
    var repository: String?
    var revision: String?
    var file: String?
}

struct ChatFailure: LocalizedError {
    let errorDescription: String?
    let memoryFailure: LocalMemoryFailure?

    init(_ message: String, memoryFailure: LocalMemoryFailure? = nil) {
        errorDescription = message
        self.memoryFailure = memoryFailure
    }
}
