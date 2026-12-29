import Foundation

// Only the dedicated client's ID is passed to the configuration writer.
// Keep the receipt in Keychain so a subsequent edit can be distinguished
// from an entry that still belongs to this installation.
struct CodexConnection: Codable, Equatable, Sendable {
    let directory: String
    let command: String
    let port: UInt16
    let provider: String
    let previousProvider: String?
    let previousModel: String?
    let createdConfig: Bool

    var name: String { provider.replacingOccurrences(of: "-", with: " ").capitalized }
    // Profiles use Codex's embedded server. Select it explicitly so the
    // interactive CLI doesn't warn about falling back at startup.
    var cliCommand: String { "codex --profile \(provider) --no-daemon" }

    var settings: CodexSettings {
        CodexSettings(directory: URL(filePath: directory), command: URL(filePath: command))
    }
}

struct CodexSettings: Sendable {
    let directory: URL
    let command: URL

    static var system: Self? {
        guard let command = Bundle.main.executableURL else { return nil }
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
            $0.isEmpty ? nil : URL(filePath: ($0 as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
        return Self(directory: home, command: command)
    }

    enum Action: String, Encodable { case connect, check, disconnect }

    private struct Request: Encodable {
        let action: Action
        let client: UInt64
        let directory: String
        let command: String
        let port: UInt16
        let connection: CodexConnection?
    }

    struct Result: Decodable {
        let connection: CodexConnection?
        let connected: Bool?
        let retained: Bool?
        let error: String?
    }

    func apply(_ action: Action, client: LocalAPIKeys.Client, port: UInt16) throws -> Result {
        let request = Request(action: action, client: client.id, directory: directory.path,
                              command: command.path, port: port, connection: client.codex)
        var reply = Data()
        let data = try JSONEncoder().encode(request)
        withUnsafeMutablePointer(to: &reply) { output in
            data.withUnsafeBytes { bytes in
                hancho_codex_config(bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count, output) {
                    context, buffer, count in
                    context.assumingMemoryBound(to: Data.self).pointee = Data(bytes: buffer, count: count)
                }
            }
        }
        let result = try JSONDecoder().decode(Result.self, from: reply)
        if let error = result.error { throw ChatFailure(error) }
        return result
    }
}

extension LocalAPIKeys {
    func connect(_ settings: CodexSettings, port: UInt16, clients: [Client]) throws -> Client {
        let previous = clients.first { $0.codex != nil }
        let token = try previous.map { try credential(for: $0.id) } ?? Self.newSecret()
        var name = "Codex"
        var index = 1
        while clients.contains(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame }) {
            index += 1
            name = "Codex \(index)"
        }
        var client = previous ?? Client(label: name, token: token)
        guard let link = try settings.apply(.connect, client: client, port: port).connection else {
            throw ChatFailure("Couldn’t register Hancho with Codex.")
        }
        client.codex = link
        if previous == client { return client }
        do {
            try save(clients.filter { $0.id != client.id } + [client], codexToken: token)
        } catch {
            if let old = previous?.codex {
                _ = try old.settings.apply(.connect, client: client, port: old.port)
            } else {
                _ = try settings.apply(.disconnect, client: client, port: port)
            }
            throw error
        }
        return client
    }

    func check(_ settings: CodexSettings, client: Client, port: UInt16) throws -> Bool {
        try settings.apply(.check, client: client, port: port).connected == true
    }

    func disconnect(_ client: Client) throws {
        guard let link = client.codex else { return }
        let result: CodexSettings.Result
        do {
            result = try link.settings.apply(.disconnect, client: client, port: link.port)
        } catch {
            throw ChatFailure("Codex access revoked. \(error.localizedDescription)")
        }
        if result.retained == true {
            throw ChatFailure("Codex access revoked. Hancho kept settings edited outside the app.")
        }
    }
}
