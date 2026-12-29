import Foundation

// Remember only the registration. Codex owns its defaults and preferences.
struct CodexConnection: Codable, Equatable, Sendable {
    let directory: String
    let command: String
    let port: UInt16
    let provider: String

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

    enum Action: String, Encodable { case plan, connect, check, repair }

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
        let credential: Bool?
        let name: String?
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
