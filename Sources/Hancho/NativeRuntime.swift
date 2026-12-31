import Foundation
import FritzChatCore
import OSLog
import Synchronization

/// The serial queue exclusively owns the Rust session, including destruction.
/// Joining a cancelled native worker never blocks the main actor.
final class NativeRuntime: @unchecked Sendable {
    struct Catalog: Sendable {
        let models: [LocalModel]
        let checkpoints: [LocalModel]
        let release: NativeCatalogRelease?
        var version: Int { release?.version ?? Int(hancho_bundled_catalog_version()) }

        private typealias Feed = NativeChatInventory<LocalModel>

        static func models(from data: Data) throws -> [LocalModel] {
            let models = try JSONDecoder().decode(Feed.self, from: data).models
            guard !models.isEmpty, Set(models.map(\.id)).count == models.count,
                  models.allSatisfy({ !$0.isFile && !$0.id.isEmpty }) else {
                throw URLError(.cannotParseResponse)
            }
            return models.sorted { $0.size < $1.size }
        }

        private struct DirectoryModels: Decodable {
            let checkpoints: [LocalModel]
        }

        static func checkpoints(from data: Data, alongside models: [LocalModel]) throws -> [LocalModel] {
            let pins = try JSONDecoder().decode(DirectoryModels.self, from: data).checkpoints
            guard pins.allSatisfy({ !$0.isFile && $0.format != .gguf && !$0.id.isEmpty }),
                  Set((models + pins).map(\.id)).count == models.count + pins.count else {
                throw URLError(.cannotParseResponse)
            }
            return pins
        }

        fileprivate static func install(_ release: NativeCatalogRelease, session: OpaquePointer) throws -> Catalog {
            let models = try models(from: release.data)
            let checkpoints = try checkpoints(from: release.data, alongside: models)
            let accepted = release.signedData.withUnsafeBytes { buffer in
                hancho_apply_catalog(session, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
            }
            guard accepted == release.version else { throw URLError(.cannotParseResponse) }
            return Catalog(models: models, checkpoints: checkpoints, release: release)
        }
    }

    static let catalogLog = Logger(subsystem: "dev.fritz.Hancho", category: "Catalog")
    let initialCatalog: Catalog
    let updates: NativeCatalogUpdates?
    let api: LocalAPI
    private let queue = DispatchQueue(label: "dev.fritz.Hancho.inference", qos: .userInitiated)
    private var session: OpaquePointer?

    @MainActor
    init(catalogURL: URL? = nil, api: LocalAPI = LocalAPI()) throws {
        let checkpoints = try JSONDecoder().decode([LocalModel].self, from: Data(String(cString: hancho_checkpoints()).utf8))
        let data = Data(String(cString: hancho_catalog()).utf8)
        let bundled = try JSONDecoder().decode([LocalModel].self, from: data).sorted { $0.size < $1.size }
        self.api = api
        let session = hancho_create(api.handle)
        self.session = session
        updates = catalogURL.map { NativeCatalogUpdates(app: .hancho, cacheURL: $0) }
        do {
            if let release = try updates?.cached(after: Int(hancho_bundled_catalog_version())) {
                initialCatalog = try Catalog.install(release, session: session)
                return
            }
        } catch {
            Self.catalogLog.error("Ignoring saved model catalog. \(error.localizedDescription, privacy: .private)")
        }
        initialCatalog = Catalog(models: bundled, checkpoints: checkpoints, release: nil)
    }

    /// A download or chat already using a pin finishes before the session
    /// changes. No second engine is created and the model stays warm.
    func installCatalog(_ release: NativeCatalogRelease) async throws -> Catalog {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard let session else { throw CancellationError() }
                    continuation.resume(returning: try Catalog.install(release, session: session))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    deinit {
        // Requests retain self through the end of the synchronous call.
        if let session { hancho_destroy(session) }
    }

    private final class Context: Sendable {
        let continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation
        let cancelled = Mutex(false)

        init(_ continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation) {
            self.continuation = continuation
        }

        func receive(_ data: Data) {
            do {
                let event = try JSONDecoder().decode(ModelEvent.self, from: data)
                if let error = event.error { throw error }
                continuation.yield(event)
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    @MainActor
    func run(_ request: ModelRequest, receive: (ModelEvent) throws -> Void) async throws {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<ModelEvent, Error>.makeStream()
        let context = Context(continuation)
        defer { context.cancelled.withLock { $0 = true } }
        try await withTaskCancellationHandler {
            enqueue(request, context: context)
            for try await event in stream {
                try Task.checkCancellation()
                try receive(event)
            }
            try Task.checkCancellation()
        } onCancel: {
            context.cancelled.withLock { $0 = true }
        }
    }

    private func enqueue(_ request: ModelRequest, context: Context) {
        queue.async { [self] in
            do {
                guard let session else { throw CancellationError() }
                let data = try JSONEncoder().encode(request)
                data.withUnsafeBytes { buffer in
                    hancho_request(
                        session, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count,
                        Unmanaged.passUnretained(context).toOpaque(),
                        { pointer, bytes, count in
                            let context = Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue()
                            context.receive(Data(bytes: bytes, count: count))
                        },
                        { pointer in
                            Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue().cancelled.withLock { $0 }
                        }
                    )
                }
                context.continuation.finish()
            } catch {
                context.continuation.finish(throwing: error)
            }
        }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func shutdown() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let session { hancho_destroy(session) }
                session = nil
                continuation.resume()
            }
        }
    }
}
