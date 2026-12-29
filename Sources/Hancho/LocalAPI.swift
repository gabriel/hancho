import CryptoKit
import Foundation
import Observation
import Security

// Rust calls this from its HTTP thread. A closure formed inside enable()
// inherits MainActor isolation and traps before it can enqueue the wakeup.
private nonisolated func wakeLocalAPI(_ pointer: UnsafeMutableRawPointer) {
    let signal = Unmanaged<LocalAPI.Signal>.fromOpaque(pointer).takeUnretainedValue()
    Task { @MainActor in signal.onChange?() }
}

/// Manually created keys have only a verifier. The managed Codex client also
/// needs a credential for its command-based authentication, kept in Keychain.
actor LocalAPIKeys {
    struct Client: Codable, Identifiable, Equatable, Sendable {
        let id: UInt64
        let label: String
        let digest: Data
        var codex: CodexConnection?

        init(label: String, token: String) {
            id = UInt64.random(in: 1...UInt64.max)
            self.label = label
            digest = Data(SHA256.hash(data: Data(token.utf8)))
        }
    }

    private struct Store: Codable {
        let clients: [Client]
        let codexToken: String?
    }
    private let service: String?
    private var temporary: Data?

    // Test hosts and isolated data directories never read the user's Keychain.
    init(service: String? = nil) {
        self.service = service
    }

    static var dataID: String {
        Bundle.main.object(forInfoDictionaryKey: "HanchoDataIdentifier") as? String
            ?? Bundle.main.bundleIdentifier ?? "dev.fritz.Hancho"
    }

    static func newSecret() -> String {
        "hch_" + SymmetricKey(size: .bits256).withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "Local API clients"]
    }

    private static func read(_ service: String) throws -> Data? {
        var request = query(service)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw ChatFailure("Hancho couldn’t read the Local API keys. Check Keychain access and try again.")
        }
        return data
    }

    private static func decode(_ data: Data?) throws -> Store {
        guard let data else { return Store(clients: [], codexToken: nil) }
        let decoder = JSONDecoder()
        // Keep the verifier-only array readable for existing installations.
        let store = (try? decoder.decode(Store.self, from: data))
            ?? (try? decoder.decode([Client].self, from: data)).map { Store(clients: $0, codexToken: nil) }
        guard let store, store.clients.allSatisfy({ $0.digest.count == SHA256.byteCount }),
              Set(store.clients.map(\.id)).count == store.clients.count,
              store.clients.filter({ $0.codex != nil }).count <= 1 else {
            throw ChatFailure("Hancho couldn’t read the Local API keys.")
        }
        return store
    }

    private func current() throws -> Store {
        try Self.decode(service.map { try Self.read($0) } ?? temporary)
    }

    func load() throws -> [Client] { try current().clients }

    private static func credential(_ store: Store, for id: UInt64) throws -> String {
        guard let token = store.codexToken, let client = store.clients.first(where: { $0.id == id && $0.codex != nil }),
              Data(SHA256.hash(data: Data(token.utf8))) == client.digest else {
            throw ChatFailure("The Codex key is unavailable. Disconnect and reconnect to Codex.")
        }
        return token
    }

    func credential(for id: UInt64) throws -> String {
        try Self.credential(current(), for: id)
    }

    // Check the provider URL and command again before releasing a credential.
    // A modified or replaced entry must be reviewed in Settings.
    private static func verifiedCredential(_ store: Store, for id: UInt64) throws -> String {
        guard let client = store.clients.first(where: { $0.id == id }), let link = client.codex,
              try link.settings.apply(.check, client: client, port: link.port).connected == true else {
            throw ChatFailure("Codex settings changed. Check the connection in Hancho.")
        }
        return try credential(store, for: id)
    }

    func verifiedCredential(for id: UInt64) throws -> String {
        try Self.verifiedCredential(current(), for: id)
    }

    // Called before SwiftUI startup. Never print a key to a terminal or start
    // the chat database, model runtime, updater or a second listener.
    static func provideCodexKey(_ arguments: [String]) -> Int32 {
        guard arguments.count == 3, arguments[1] == "--codex-key", let id = UInt64(arguments[2]),
              isatty(STDOUT_FILENO) == 0,
              ProcessInfo.processInfo.environment["HANCHO_DATA_DIR"] == nil else { return 1 }
        do {
            let token = try verifiedCredential(decode(read("\(dataID).local-api")), for: id)
            try FileHandle.standardOutput.write(contentsOf: Data(token.utf8))
            return 0
        } catch { return 1 }
    }

    func save(_ clients: [Client], codexToken: String? = nil) throws {
        let data: Data
        if let client = clients.first(where: { $0.codex != nil }) {
            let token = try codexToken ?? credential(for: client.id)
            data = try JSONEncoder().encode(Store(clients: clients, codexToken: token))
        } else {
            data = try JSONEncoder().encode(clients)
        }
        guard let service else { temporary = data; return }
        let request = Self.query(service)
        let change = [kSecValueData as String: data]
        var status = SecItemUpdate(request as CFDictionary, change as CFDictionary)
        if status == errSecItemNotFound {
            var item = request
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw ChatFailure("Hancho couldn’t update the Local API keys. Check Keychain access and try again.")
        }
    }
}

@MainActor @Observable
final class LocalAPI {
    typealias Client = LocalAPIKeys.Client

    @MainActor final class Signal {
        var onChange: (() -> Void)?
    }

    static let defaultPort: UInt16 = 11437
    private let defaults: UserDefaults?
    private let keys: LocalAPIKeys
    private let codex: CodexSettings?
    let handle: OpaquePointer
    let signal = Signal()
    private var keysLoaded = false
    private var closed = false
    private(set) var changing = false
    private(set) var clients: [Client] = []
    var codexClient: Client? { clients.first { $0.codex != nil } }
    private(set) var codexConfigured = false
    private(set) var codexCheck: String?
    private(set) var port: UInt16
    private(set) var running = false
    private(set) var queued = 0
    private(set) var active: Client?
    private(set) var activeTicket: UInt64?
    var error: String?
    var modelID: String? {
        didSet { if oldValue != modelID { codexCheck = nil } }
    }
    var generation: UInt64?
    var toolCalling = false

    var host: String { "http://127.0.0.1:\(port)" }
    var baseURL: String { "\(host)/v1" }

    init(defaults: UserDefaults? = nil, keys: LocalAPIKeys = LocalAPIKeys(), port: UInt16 = defaultPort,
         codex: CodexSettings? = nil) {
        self.defaults = defaults
        self.keys = keys
        self.codex = codex
        let saved = defaults?.integer(forKey: "localAPIPort") ?? 0
        self.port = (1024...65535).contains(saved) ? UInt16(saved) : port
        let name = "localAPIModelNamespace"
        let namespace = defaults?.string(forKey: name).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults?.set(namespace.uuidString, forKey: name)
        handle = withUnsafeBytes(of: namespace.uuid) {
            hancho_api_create($0.bindMemory(to: UInt8.self).baseAddress!)
        }
    }

    isolated deinit {
        hancho_api_destroy(handle)
    }

    func resume() async {
        if defaults?.bool(forKey: "localAPIEnabled") == true { await enable() }
    }

    func setPort(_ value: UInt16) {
        guard !running, !changing, value >= 1024, value != port else { return }
        port = value
        codexCheck = nil
        if codexClient?.codex?.port != value { codexConfigured = false }
        defaults?.set(Int(port), forKey: "localAPIPort")
        error = nil
    }

    private func load() async throws {
        if !keysLoaded {
            clients = try await keys.load()
            keysLoaded = true
        }
    }

    func refreshKeys() async {
        guard !changing, !closed else { return }
        changing = true
        defer { changing = false }
        do {
            try await load()
            if let codex, let client = codexClient {
                codexConfigured = false
                codexConfigured = try await keys.check(codex, client: client, port: port)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func start() async throws {
        try await load()
        guard !closed else { return }
        let bound = hancho_api_start(handle, port, Unmanaged.passUnretained(signal).toOpaque(), wakeLocalAPI)
        guard bound != 0 else {
            throw ChatFailure("Can’t listen on port \(port). Choose another port or close the app using it.")
        }
        port = bound
        for client in clients { authorize(client) }
        running = true
        defaults?.set(true, forKey: "localAPIEnabled")
        error = nil
    }

    func enable() async {
        guard !running, !changing, !closed else { return }
        changing = true
        defer { changing = false }
        do { try await start() }
        catch {
            defaults?.set(false, forKey: "localAPIEnabled")
            self.error = error.localizedDescription
            return
        }
        guard running, let codex, let client = codexClient else { return }
        codexConfigured = false
        do {
            // Update a moved app or a changed port without replacing user edits.
            if client.codex?.port != port || client.codex?.command != codex.command.path {
                try await installCodex(codex)
            } else {
                codexConfigured = try await keys.check(codex, client: client, port: port)
            }
        } catch { self.error = error.localizedDescription }
    }

    func stop(shutdown: Bool = false) {
        if shutdown {
            closed = true
            signal.onChange = nil
        } else {
            defaults?.set(false, forKey: "localAPIEnabled")
        }
        hancho_api_stop(handle)
        running = false
        codexCheck = nil
        queued = 0
        error = nil
    }

    func createKey(label: String) async throws -> String {
        guard !changing, !closed else { throw ChatFailure("Wait for the current change to finish.") }
        changing = true
        defer { changing = false }
        try await load()
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...48).contains(name.count), !clients.contains(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ChatFailure("Use a unique client name of up to 48 characters.")
        }
        let secret = LocalAPIKeys.newSecret()
        let client = Client(label: name, token: secret)
        try await keys.save(clients + [client])
        clients.append(client)
        if running { authorize(client) }
        error = nil
        return secret
    }

    private func authorize(_ client: Client) {
        client.digest.withUnsafeBytes {
            hancho_api_authorize(handle, client.id, $0.bindMemory(to: UInt8.self).baseAddress!)
        }
    }

    private func installCodex(_ settings: CodexSettings) async throws {
        let client = try await keys.connect(settings, port: port, clients: clients)
        clients = clients.filter { $0.id != client.id } + [client]
        if running { authorize(client) }
        codexConfigured = true
        codexCheck = nil
        error = nil
    }

    func connectCodex() async {
        guard !changing, !closed else { return }
        guard let codex else {
            error = "Codex integration is unavailable in an isolated Hancho data directory."
            return
        }
        changing = true
        defer { changing = false }
        let started = !running
        do {
            if started { try await start() }
            guard running, !closed else { return }
            try await installCodex(codex)
        } catch {
            if started && !closed { stop() }
            codexConfigured = false
            self.error = error.localizedDescription
        }
    }

    func testCodex() async {
        guard !changing, running, !closed, let codex, let client = codexClient else { return }
        changing = true
        defer { changing = false }
        codexCheck = nil
        codexConfigured = false
        do {
            codexConfigured = try await keys.check(codex, client: client, port: port)
            guard codexConfigured else { throw ChatFailure("Codex settings changed. Reconnect to repair them.") }
            let token = try await keys.verifiedCredential(for: client.id)
            guard running, !closed, let url = URL(string: "\(baseURL)/codex/catalog") else { return }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = result["models"] as? [[String: Any]] else {
                throw ChatFailure("Codex couldn’t access the local model catalog.")
            }
            error = nil
            codexCheck = models.isEmpty ? "Connected. Load a model with tool calling." : "Connection verified."
        } catch { self.error = error.localizedDescription }
    }

    func revoke(_ client: Client) async {
        guard !changing, !closed, clients.contains(client) else { return }
        changing = true
        defer { changing = false }
        do {
            let remaining = clients.filter { $0.id != client.id }
            try await keys.save(remaining)
            hancho_api_revoke(handle, client.id)
            clients = remaining
            error = nil
            if client.codex != nil {
                codexConfigured = false
                codexCheck = nil
                try await keys.disconnect(client)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refreshQueue() {
        queued = hancho_api_depth(handle)
    }

    func reserve() -> UInt64? {
        guard running, active == nil else { return nil }
        var client: UInt64 = 0
        let ticket = hancho_api_reserve(handle, &client)
        refreshQueue()
        guard ticket != 0 else { return nil }
        activeTicket = ticket
        active = clients.first { $0.id == client }
        return ticket
    }

    func interrupt() {
        if activeTicket != nil { hancho_api_interrupt(handle) }
    }

    func finish(_ ticket: UInt64) {
        hancho_api_finish(handle, ticket)
        active = nil
        activeTicket = nil
        refreshQueue()
    }
}
