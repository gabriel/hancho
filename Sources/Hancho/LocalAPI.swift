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

/// Store only key verifiers. The bearer secret leaves the creation sheet once,
/// when the user copies it. Keychain operations run off the main actor.
actor LocalAPIKeys {
    struct Client: Codable, Identifiable, Equatable, Sendable {
        let id: UInt64
        let label: String
        let digest: Data
    }

    private let service: String?
    private var temporary: [Client] = []

    // Test hosts and isolated data directories never read the user's Keychain.
    init(service: String? = nil) {
        self.service = service
    }

    private func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "Local API clients"]
    }

    func load() throws -> [Client] {
        guard let service else { return temporary }
        var request = query(service)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = item as? Data,
              let clients = try? JSONDecoder().decode([Client].self, from: data),
              clients.allSatisfy({ $0.digest.count == SHA256.byteCount }),
              Set(clients.map(\.id)).count == clients.count else {
            throw ChatFailure("Hancho couldn’t read the Local API keys. Check Keychain access and try again.")
        }
        return clients
    }

    func save(_ clients: [Client]) throws {
        guard let service else { temporary = clients; return }
        let request = query(service)
        let data = try JSONEncoder().encode(clients)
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
    let handle: OpaquePointer
    let signal = Signal()
    private var keysLoaded = false
    private var closed = false
    private(set) var changing = false
    private(set) var clients: [Client] = []
    private(set) var port: UInt16
    private(set) var running = false
    private(set) var queued = 0
    private(set) var active: Client?
    private(set) var activeTicket: UInt64?
    var error: String?
    var modelID: String?
    var generation: UInt64?
    var toolCalling = false

    var host: String { "http://127.0.0.1:\(port)" }
    var baseURL: String { "\(host)/v1" }

    init(defaults: UserDefaults? = nil, keys: LocalAPIKeys = LocalAPIKeys(), port: UInt16 = defaultPort) {
        self.defaults = defaults
        self.keys = keys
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
        guard !changing, !closed, !keysLoaded else { return }
        changing = true
        defer { changing = false }
        do { try await load() }
        catch { self.error = error.localizedDescription }
    }

    func enable() async {
        guard !running, !changing, !closed else { return }
        changing = true
        defer { changing = false }
        do {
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
        } catch {
            defaults?.set(false, forKey: "localAPIEnabled")
            self.error = error.localizedDescription
        }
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
        let secret = "hch_" + SymmetricKey(size: .bits256).withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        }
        let client = Client(id: UInt64.random(in: 1...UInt64.max), label: name,
                            digest: Data(SHA256.hash(data: Data(secret.utf8))))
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
