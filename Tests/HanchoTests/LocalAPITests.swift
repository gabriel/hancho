import XCTest
@testable import Hancho

@MainActor final class LocalAPITests: XCTestCase {
    private func open(api: LocalAPI = LocalAPI(port: 0),
                      pressure: @escaping () -> DispatchSource.MemoryPressureEvent? = { .normal }) throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = try Workspace(database: root.appending(path: "test.sqlite"),
                                      modelStorage: .init(override: root),
                                      runtime: NativeRuntime(api: api), readPressure: pressure)
        addTeardownBlock {
            await workspace.shutdown()
            try FileManager.default.removeItem(at: root)
        }
        return workspace
    }

    private func wait(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !check() {
            guard ContinuousClock.now < deadline else { throw ChatFailure("Timed out waiting for Local API.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func select(_ workspace: Workspace, name: String = "private-name.gguf",
                        toolCalling: Bool = false, context: Int? = nil) async throws -> URL {
        let url = workspace.modelsDirectory.appending(path: name)
        try TinyModel.write(to: url, contextLength: context ?? (toolCalling ? 4096 : 1024), toolCalling: toolCalling)
        workspace.openFile(url, for: workspace.modelTarget)
        try await wait { !workspace.busy }
        XCTAssertEqual(workspace.history.chat.model, url.path)
        return url
    }

    private func request(_ api: LocalAPI, _ path: String, _ key: String, body: [String: Any]? = nil,
                         status: Int = 200) async throws -> String {
        var request = URLRequest(url: try XCTUnwrap(URL(string: api.host + path)))
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status, text)
        XCTAssertFalse(text.contains("private-name"))
        XCTAssertFalse(text.contains(key))
        return text
    }

    func testRealSessionSharesOneLoadAcrossChatAndBothAPIsWithoutSharingHistory() async throws {
        let workspace = try open()
        let api = workspace.api
        XCTAssertFalse(api.running)
        let openai = try await api.createKey(label: "OpenAI client")
        let ollama = try await api.createKey(label: "Ollama client")
        await api.enable()
        XCTAssertTrue(api.running)
        let empty = try await request(api, "/v1/models", openai)
        XCTAssertTrue(empty.contains(#""data":[]"#))
        let url = try await select(workspace)
        let chat = workspace.history.chat
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await wait { !workspace.busy }
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        workspace.editDraft("Still editing", chat: chat.id)
        let before = try workspace.db.history()
        let id = try XCTUnwrap(api.modelID)
        XCTAssertTrue(id.hasPrefix("gguf-"))
        XCTAssertEqual(api.generation, 1)

        // The file is deliberately unavailable from here on. A hidden second
        // load or refit cannot satisfy either client.
        let moved = url.appendingPathExtension("away")
        try FileManager.default.moveItem(at: url, to: moved)
        for path in ["/v1/models", "/v1/models/\(id)", "/api/tags", "/api/ps"] {
            let info = try await request(api, path, openai)
            XCTAssertTrue(info.contains(id))
        }
        let show = try await request(api, "/api/show", ollama, body: ["model": id])
        XCTAssertTrue(show.contains(#""llama.context_length":1024"#))
        XCTAssertFalse(api.toolCalling)
        XCTAssertFalse(show.contains(#""tools""#))
        let messages = [["role": "user", "content": "Hello"]]
        _ = try await request(api, "/api/chat", ollama, body: [
            "model": id, "messages": messages,
            "tools": [["type": "function", "function": ["name": "get_weather"]]]
        ], status: 400)
        let buffered = try await request(api, "/v1/chat/completions", openai, body: [
            "model": id, "messages": messages, "max_completion_tokens": 10
        ])
        XCTAssertTrue(buffered.contains(#""content":"OK""#))
        XCTAssertTrue(buffered.contains(#""completion_tokens":1"#))
        try await wait { !workspace.busy }
        XCTAssertEqual(workspace.status?.lastUsage?.cachedInputTokens, 0)
        XCTAssertNotNil(workspace.lastTiming?.firstText)
        XCTAssertEqual(workspace.memoryAttempt?.operation, "Local API")
        let streamed = try await request(api, "/v1/chat/completions", openai, body: [
            "model": id, "messages": [["role": "user", "content": [["type": "text", "text": "Hello"]]]],
            "stream": true, "stream_options": ["include_usage": true], "max_tokens": 1
        ])
        XCTAssertTrue(streamed.contains(#""role":"assistant""#))
        XCTAssertTrue(streamed.contains(#""content":"OK""#))
        XCTAssertTrue(streamed.contains(#""finish_reason":"length""#))
        XCTAssertTrue(streamed.contains(#""choices":[]"#))
        XCTAssertTrue(streamed.hasSuffix("data: [DONE]\n\n"))

        let ndjson = try await request(api, "/api/chat", ollama, body: [
            "model": id, "messages": messages, "tools": []
        ])
        XCTAssertTrue(ndjson.contains(#""content":"OK""#))
        XCTAssertTrue(ndjson.contains(#""done":true"#))
        XCTAssertTrue(ndjson.contains(#""eval_count":1"#))
        let generated = try await request(api, "/api/generate", ollama, body: [
            "model": id, "prompt": "Hello", "system": "Be concise.", "options": ["num_predict": 10], "stream": false
        ])
        XCTAssertTrue(generated.contains(#""response":"Again""#))
        let overflow = try await request(api, "/v1/chat/completions", openai, body: [
            "model": id, "messages": messages, "stream": true, "max_tokens": 1024
        ], status: 400)
        XCTAssertTrue(overflow.contains("context_length_exceeded") && overflow.contains("1024"))
        XCTAssertFalse(overflow.contains("data: "))
        try await wait { !workspace.busy }
        XCTAssertEqual(api.generation, 1)
        XCTAssertEqual(workspace.status?.memory?.contextTokens, 1024)
        let after = try workspace.db.history()
        XCTAssertEqual(after.chat, before.chat)
        XCTAssertEqual(after.turns, before.turns)
        XCTAssertEqual(after.draft, before.draft)
        XCTAssertTrue(after.archived.isEmpty)

        try FileManager.default.moveItem(at: moved, to: url)
        workspace.send()
        try await wait { !workspace.busy }
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK", "Again"])
        XCTAssertEqual(workspace.status?.lastUsage?.cachedInputTokens, 0)
        XCTAssertEqual(api.generation, 1)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let none = try await request(api, "/api/tags", ollama)
        XCTAssertTrue(none.contains(#""models":[]"#))
        _ = try await request(api, "/api/generate", ollama, body: ["model": id, "prompt": "Hi"], status: 404)
        XCTAssertNil(workspace.status)
    }

    func testIdleResizeKeepsClientIdentityAndUpdatesThePublishedWindow() async throws {
        let workspace = try open()
        let api = workspace.api
        let key = try await api.createKey(label: "Context")
        await api.enable()
        let url = try await select(workspace, toolCalling: true, context: 65_536)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let id = try XCTUnwrap(api.modelID)
        let before = try XCTUnwrap(workspace.status?.memory?.contextTokens)
        let initial = try await request(api, "/api/ps", key)
        XCTAssertTrue(initial.contains("\"context_length\":\(before)"))

        await workspace.checkIdleContext(freeAndCached: 1 << 30)
        await workspace.checkIdleContext(freeAndCached: 1 << 30)
        XCTAssertEqual(workspace.status?.memory?.contextTokens, 4096)
        XCTAssertEqual(api.generation, 1)
        XCTAssertEqual(api.modelID, id)
        XCTAssertTrue(api.toolCalling)
        let ps = try await request(api, "/api/ps", key)
        XCTAssertTrue(ps.contains(#""context_length":4096"#))
        let catalog = try await request(api, "/v1/codex/models", key)
        XCTAssertTrue(catalog.contains(#""context_window":4096"#))
        let show = try await request(api, "/api/show", key, body: ["model": id])
        XCTAssertTrue(show.contains(#""llama.context_length":65536"#))
        let response = try await request(api, "/v1/chat/completions", key, body: [
            "model": id, "messages": [["role": "user", "content": "Hello"]], "max_tokens": 10
        ])
        XCTAssertTrue(response.contains(#""content":"OK""#))
        XCTAssertTrue(workspace.history.turns.isEmpty)
    }

    func testClientToolRoundTripsShareTheLoadedModelAndLeaveChatAlone() async throws {
        let workspace = try open()
        let api = workspace.api
        let key = try await api.createKey(label: "Tools")
        await api.enable()
        let url = try await select(workspace, toolCalling: true)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let id = try XCTUnwrap(api.modelID)
        XCTAssertTrue(api.toolCalling)
        try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("away"))
        let show = try await request(api, "/api/show", key, body: ["model": id])
        XCTAssertTrue(show.contains(#""tools""#))
        let parameters: [String: Any] = [
            "type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]
        ]
        let function: [String: Any] = ["name": "get_weather", "parameters": parameters]
        let tools: [[String: Any]] = [["type": "function", "function": function]]
        let question = ["role": "user", "content": "Weather?"]
        let input: [String: Any] = ["model": id, "messages": [question], "tools": tools, "stream": false]
        for (path, openAI) in [("/v1/chat/completions", true), ("/api/chat", false)] {
            let text = try await request(api, path, key, body: input)
            let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            let choices = json?["choices"] as? [[String: Any]]
            let container = openAI ? choices?.first : json
            let message = try XCTUnwrap(container?["message"] as? [String: Any])
            let calls = try XCTUnwrap(message["tool_calls"] as? [[String: Any]])
            XCTAssertEqual(calls.count, 1)
            let call = try XCTUnwrap(calls.first)
            let invocation = try XCTUnwrap(call["function"] as? [String: Any])
            XCTAssertEqual(invocation["name"] as? String, "get_weather")
            var receipt = ["role": "tool", "content": "Sunny"]
            if openAI {
                XCTAssertEqual(container?["finish_reason"] as? String, "tool_calls")
                XCTAssertEqual(invocation["arguments"] as? String, #"{"city":"Paris"}"#)
                receipt["tool_call_id"] = try XCTUnwrap(call["id"] as? String)
            } else {
                XCTAssertEqual(invocation["arguments"] as? [String: String], ["city": "Paris"])
                receipt["tool_name"] = "get_weather"
            }
            var next = input
            next["messages"] = [question, message, receipt] as [[String: Any]]
            let answer = try await request(api, path, key, body: next)
            XCTAssertTrue(answer.contains(#""content":"OK""#))
            XCTAssertFalse(answer.contains("tool_calls"))
        }
        var short = input
        short["max_tokens"] = 1
        let partial = try await request(api, "/v1/chat/completions", key, body: short)
        XCTAssertTrue(partial.contains(#""finish_reason":"length""#))
        XCTAssertFalse(partial.contains("tool_calls"))
        var forced = input
        forced["tool_choice"] = "required"
        forced["parallel_tool_calls"] = false
        forced["stream"] = true
        let stream = try await request(api, "/v1/chat/completions", key, body: forced)
        XCTAssertTrue(stream.contains(#""finish_reason":"tool_calls""#))
        XCTAssertTrue(stream.contains(#""name":"get_weather""#))
        XCTAssertTrue(stream.hasSuffix("data: [DONE]\n\n"))
        forced["max_tokens"] = 1
        let limited = try await request(api, "/v1/chat/completions", key, body: forced)
        XCTAssertTrue(limited.contains(#""finish_reason":"length""#))
        XCTAssertFalse(limited.contains("tool_calls") || limited.contains("get_weather"))
        try await wait { !workspace.busy }
        XCTAssertEqual(api.generation, 1)
        XCTAssertEqual(workspace.status?.lastUsage?.cachedInputTokens, 0)
        let history = try workspace.db.history()
        XCTAssertTrue(history.turns.isEmpty)
        XCTAssertTrue(history.archived.isEmpty)
    }

    private func codexHome() throws -> CodexSettings {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return CodexSettings(directory: root, command: root.appending(path: "Test Hancho"))
    }

    func testConnectCodexEnablesDiscoveryAndLeavesOtherClientsAndDefaultsAlone() async throws {
        let settings = try codexHome()
        let config = settings.directory.appending(path: "config.toml")
        let original = "# keep my defaults\nmodel = 'other'\nmodel_provider = 'openai'\n"
        try original.write(to: config, atomically: true, encoding: .utf8)
        let keys = LocalAPIKeys()
        let api = LocalAPI(keys: keys, port: 0, codex: settings)
        let workspace = try open(api: api)
        let manual = try await api.createKey(label: "Codex")
        XCTAssertFalse(api.running)
        await api.connectCodex()
        XCTAssertTrue(api.running && api.codexConfigured, api.error ?? "")
        let client = try XCTUnwrap(api.codexClient)
        let link = try XCTUnwrap(client.codex)
        XCTAssertEqual(link.port, api.port)
        XCTAssertEqual(link.cliCommand, "codex --profile hancho --no-daemon")
        XCTAssertEqual(client.label, "Codex 2")
        let key = try await keys.verifiedCredential(for: client.id)
        let profile = settings.directory.appending(path: "hancho.config.toml")
        let contents = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(contents.hasPrefix(original))
        XCTAssertTrue(contents.contains("\(api.baseURL)/codex/catalog"))
        XCTAssertTrue(contents.contains("--codex-key"))
        XCTAssertFalse(contents.contains(key) || contents.contains(manual))
        let route = "model_provider = \"hancho\"\nmodel = \"hancho-current\"\n"
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), route)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(api.clients), as: UTF8.self).contains(key))
        await api.testCodex()
        XCTAssertTrue(api.codexCheck?.contains("Load a model") == true, api.error ?? "")
        let url = try await select(workspace, toolCalling: true)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        XCTAssertNil(api.codexCheck)
        await api.testCodex()
        XCTAssertEqual(api.codexCheck, "Connection verified.", api.error ?? "")
        let result = try await request(api, "/v1/codex/responses", key, body: [
            "model": "hancho-current", "input": "Hello", "reasoning": ["effort": "high"]
        ])
        XCTAssertTrue(result.contains(#""text":"OK""#))
        XCTAssertEqual(api.generation, 1)
        // Codex may switch its default provider, rename the display name
        // and change preferences in either file after the first turn.
        let selected = contents.replacingOccurrences(of: "'openai'", with: "'hancho'")
            .replacingOccurrences(of: "'other'", with: "'hancho-current'")
            .replacingOccurrences(of: "\"Hancho\"", with: "\"My Mac\"")
        let preferences = route + "model_reasoning_effort = 'high'\n[tui]\nfuture_preference = true\n"
        try selected.write(to: config, atomically: true, encoding: .utf8)
        try preferences.write(to: profile, atomically: true, encoding: .utf8)
        await api.testCodex()
        XCTAssertEqual(api.codexCheck, "Connection verified.", api.error ?? "")
        XCTAssertEqual(api.codexProviderName, "My Mac")
        _ = try await api.createKey(label: "Editor")
        await api.connectCodex()
        XCTAssertEqual(api.clients.count, 3)
        let again = try await keys.verifiedCredential(for: client.id)
        XCTAssertEqual(key, again)
        await api.revoke(client)
        XCTAssertNil(api.error)
        XCTAssertNil(api.codexClient)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), preferences)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), selected)
        _ = try await request(api, "/v1/codex/catalog", key, status: 401)
        _ = try await request(api, "/v1/models", manual)
        do {
            _ = try await keys.verifiedCredential(for: client.id)
            XCTFail("Revoked credentials must be unavailable")
        } catch {}

        // The saved registration contains no credential. Reuse both files,
        // even if manual clients changed while Codex was disconnected.
        _ = try await api.createKey(label: "Other")
        await api.connectCodex()
        let fresh = try await keys.verifiedCredential(for: client.id)
        XCTAssertNotEqual(fresh, key)
        XCTAssertEqual(api.codexClient?.codex, link)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), preferences)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), selected)
        _ = try await request(api, "/v1/codex/catalog", fresh)
        _ = try await request(api, "/v1/codex/catalog", key, status: 401)
    }

    func testCodexRestartAndTestWaitForExplicitRepairAfterAppMove() async throws {
        let settings = try codexHome()
        let config = settings.directory.appending(path: "config.toml")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LocalAPIKeys()
        let api = LocalAPI(defaults: defaults, keys: store, port: 0, codex: settings)
        defer { api.stop(shutdown: true) }
        await api.connectCodex()
        let id = try XCTUnwrap(api.codexClient?.id)
        let token = try await store.verifiedCredential(for: id)
        api.stop(shutdown: true)
        let before = try String(contentsOf: config, encoding: .utf8) + "\n[projects.'/work']\ntrust_level = 'trusted'\n"
        try before.write(to: config, atomically: true, encoding: .utf8)

        let moved = CodexSettings(directory: settings.directory, command: settings.directory.appending(path: "Moved"))
        let next = LocalAPI(defaults: defaults, keys: store, port: 0, codex: moved)
        defer { next.stop(shutdown: true) }
        await next.resume()
        XCTAssertTrue(next.running && !next.codexConfigured, next.error ?? "")
        await next.refreshKeys()
        await next.testCodex()
        XCTAssertFalse(next.codexConfigured)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), before)
        await next.repairCodex()
        XCTAssertTrue(next.running && next.codexConfigured, next.error ?? "")
        let client = try XCTUnwrap(next.codexClient)
        XCTAssertEqual(client.id, id)
        let contents = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(contents.contains(moved.command.path) && contents.contains(next.baseURL))
        XCTAssertTrue(contents.contains("trust_level = 'trusted'"))
        _ = try await request(next, "/v1/codex/catalog", token)
        let edited = contents.replacingOccurrences(of: "127.0.0.1", with: "example.invalid")
        try edited.write(to: config, atomically: true, encoding: .utf8)
        do {
            _ = try await store.verifiedCredential(for: id)
            XCTFail("A modified provider must not receive credentials")
        } catch {}
        await next.testCodex()
        XCTAssertFalse(next.codexConfigured)
        await next.repairCodex()
        XCTAssertNotNil(next.error)
        await next.revoke(client)
        XCTAssertNil(next.error)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), edited)
        _ = try await request(next, "/v1/codex/catalog", token, status: 401)
        await next.connectCodex()
        XCTAssertEqual(next.codexClient?.codex?.provider, "hancho-2", next.error ?? "")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).hasPrefix(edited))
        XCTAssertNotEqual(next.codexClient?.id, id)
    }

    func testCodexMissingProfileAndUnreadableSettingsDoNotPreventRevocation() async throws {
        let settings = try codexHome()
        let keys = LocalAPIKeys()
        let api = LocalAPI(keys: keys, port: 0, codex: settings)
        defer { api.stop(shutdown: true) }
        await api.connectCodex()
        let client = try XCTUnwrap(api.codexClient)
        let key = try await keys.verifiedCredential(for: client.id)
        let profile = settings.directory.appending(path: "hancho.config.toml")
        let config = settings.directory.appending(path: "config.toml")
        let original = try Data(contentsOf: config)
        try FileManager.default.removeItem(at: profile)
        api.stop()
        await api.enable()
        await api.refreshKeys()
        XCTAssertFalse(api.codexConfigured)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        let desktop = try await keys.verifiedCredential(for: client.id)
        XCTAssertEqual(desktop, key)
        _ = try await request(api, "/v1/codex/catalog", desktop)
        await api.repairCodex()
        XCTAssertTrue(api.codexConfigured, api.error ?? "")
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.path))

        let malformed = "private = 'unfinished"
        try malformed.write(to: config, atomically: true, encoding: .utf8)
        await api.revoke(client)
        XCTAssertNil(api.codexClient)
        XCTAssertNil(api.error)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), malformed)
        _ = try await request(api, "/v1/codex/catalog", key, status: 401)

        // A broken old CLI profile must not be overwritten or reused.
        try original.write(to: config)
        try malformed.write(to: profile, atomically: true, encoding: .utf8)
        await api.connectCodex()
        XCTAssertEqual(api.codexClient?.codex?.provider, "hancho-2", api.error ?? "")
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), malformed)
    }

    func testCodexFailureLeavesListenerAsItWasAndCreatesNoKey() async throws {
        let settings = try codexHome()
        let config = settings.directory.appending(path: "config.toml")
        try "invalid = 'private".write(to: config, atomically: true, encoding: .utf8)
        let keys = LocalAPIKeys()
        let api = LocalAPI(keys: keys, port: 0, codex: settings)
        defer { api.stop(shutdown: true) }
        for enabled in [false, true] {
            if enabled { await api.enable() }
            await api.connectCodex()
            XCTAssertEqual(api.running, enabled)
            XCTAssertTrue(api.clients.isEmpty)
            XCTAssertFalse(try XCTUnwrap(api.error).contains("private"))
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "invalid = 'private")
        }
        // Fail publication after the key is reserved.
        try "model = 'mine'\n".write(to: config, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: config.path)
        await api.connectCodex()
        let saved = try await keys.load()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertTrue(api.clients.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: settings.directory.appending(path: "hancho.config.toml").path))
    }

    func testKeysPortConflictAndPersistentIdentity() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LocalAPIKeys()
        let api = LocalAPI(defaults: defaults, keys: store, port: 0)
        let workspace = try open(api: api)
        await api.resume()
        XCTAssertFalse(api.running)
        let key = try await api.createKey(label: "First app")
        let other = try await api.createKey(label: "Second app")
        let keys = try await store.load()
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(keys), as: UTF8.self).contains(key))
        await api.enable()
        _ = try await request(api, "/api/ps", "not-a-client", status: 401)
        await api.revoke(keys[0])
        _ = try await request(api, "/api/ps", key, status: 401)
        _ = try await request(api, "/api/ps", other)
        let url = try await select(workspace)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let published = try XCTUnwrap(api.modelID)
        let second = LocalAPI(defaults: defaults, keys: store, port: api.port)
        await second.resume()
        XCTAssertFalse(second.running)
        XCTAssertNotNil(second.error)
        await workspace.shutdown()
        await second.enable()
        XCTAssertTrue(second.running)
        XCTAssertNil(second.error)
        _ = try await request(second, "/api/ps", other)
        _ = try await request(second, "/api/ps", key, status: 401)
        let next = try open(api: second)
        next.openFile(url, for: next.modelTarget)
        try await wait { !next.busy }
        next.toggle(url.path)
        try await wait { !next.busy }
        XCTAssertEqual(second.modelID, published)
        second.stop()
        XCTAssertFalse(second.running)
        await second.resume()
        XCTAssertFalse(second.running)
        XCTAssertNotNil(next.status)
    }

    func testChatTakesTheNextTurnAndCriticalPressureReleasesTheSession() async throws {
        let workspace = try open()
        let api = workspace.api
        let key = try await api.createKey(label: "Test client")
        await api.enable()
        let url = try await select(workspace)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let id = try XCTUnwrap(api.modelID)
        let chat = workspace.history.chat.id
        workspace.editDraft("Local question", chat: chat)
        // Hold admission until both requests are waiting. The real worker can
        // otherwise complete the tiny model before the next main-actor tick.
        api.signal.onChange = { [weak api] in api?.refreshQueue() }
        func submit() -> Task<String, Error> {
            Task { try await request(api, "/api/generate", key, body: ["model": id, "prompt": "Hi"]) }
        }
        let first = submit()
        let second = submit()
        try await wait { api.queued == 2 }
        workspace.processAPIQueue()
        XCTAssertEqual(api.active?.label, "Test client")
        workspace.send()
        XCTAssertTrue(workspace.waitingForAPI)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        _ = try await first.value
        _ = try await second.value
        try await wait { !workspace.busy }
        XCTAssertFalse(workspace.waitingForAPI)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        XCTAssertEqual(workspace.memoryAttempt?.operation, "Local API")
        XCTAssertEqual(api.generation, 1)
        let interrupted = Task {
            try await request(api, "/api/generate", key, body: ["model": id, "prompt": "Test"], status: 503)
        }
        try await wait { api.queued == 1 }
        workspace.processAPIQueue()
        workspace.memoryPressureChanged(.critical)
        _ = try await interrupted.value
        try await wait { !workspace.busy }
        XCTAssertNil(workspace.status)
        XCTAssertNil(api.modelID)
        XCTAssertEqual(workspace.history.turns.count, 1)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Interrupted")
    }

    func testSwitchRequiresConfirmationAndRetiresOldWork() async throws {
        let workspace = try open()
        let api = workspace.api
        let key = try await api.createKey(label: "Test client")
        await api.enable()
        let original = try await select(workspace)
        workspace.toggle(original.path)
        try await wait { !workspace.busy }
        let id = try XCTUnwrap(api.modelID)
        let next = try await select(workspace, name: "another-private-model.gguf")
        workspace.editDraft("Switch?", chat: workspace.history.chat.id)
        workspace.send()
        XCTAssertNotNil(workspace.modelChange)
        workspace.resolveChange(nil)
        XCTAssertEqual(api.modelID, id)
        XCTAssertEqual(workspace.history.draft, "Switch?")
        workspace.toggle(next.path)
        let change = try XCTUnwrap(workspace.modelChange)
        let queued = Task {
            try await request(api, "/api/generate", key, body: ["model": id, "prompt": "Private"], status: 503)
        }
        try await wait { api.queued == 1 }
        workspace.resolveChange(change)
        _ = try await queued.value
        try await wait { !workspace.busy }
        XCTAssertNotEqual(api.modelID, id)
        XCTAssertEqual(api.generation, 2)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        XCTAssertNil(workspace.status?.lastUsage)
        _ = try await request(api, "/api/generate", key, body: ["model": id, "prompt": "Private"], status: 404)
    }

    func testStopIsBoundToOneTicketAndPressureIsCheckedBeforeDispatch() async throws {
        var pressure: DispatchSource.MemoryPressureEvent? = .normal
        let workspace = try open(pressure: { pressure })
        let api = workspace.api
        let key = try await api.createKey(label: "Local client")
        let url = try await select(workspace)
        workspace.toggle(url.path)
        try await wait { !workspace.busy }
        let id = try XCTUnwrap(api.modelID)
        await api.enable()
        api.signal.onChange = { [weak api] in api?.refreshQueue() }
        func submit(status: Int) -> Task<String, Error> {
            Task {
                try await request(api, "/api/generate", key,
                                  body: ["model": id, "prompt": "Hello", "stream": false], status: status)
            }
        }

        let stopped = submit(status: 503)
        try await wait { api.queued == 1 }
        workspace.processAPIQueue()
        let ticket = try XCTUnwrap(api.activeTicket)
        workspace.stopAPIRequest(ticket)
        _ = try await stopped.value
        try await wait { !workspace.busy }
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Stopped")
        XCTAssertNil(workspace.status?.lastUsage)

        let next = submit(status: 200)
        try await wait { api.queued == 1 }
        workspace.processAPIQueue()
        XCTAssertNotEqual(api.activeTicket, ticket)
        workspace.stopAPIRequest(ticket)
        workspace.editDraft("Don’t send yet", chat: workspace.history.chat.id)
        workspace.send()
        workspace.stop()
        let result = try await next.value
        try await wait { !workspace.busy }
        XCTAssertTrue(result.contains(#""response":"OK""#))
        XCTAssertEqual(api.generation, 1)
        XCTAssertEqual(workspace.history.draft, "Don’t send yet")
        XCTAssertTrue(workspace.history.turns.isEmpty)

        let blocked = submit(status: 503)
        try await wait { api.queued == 1 }
        pressure = nil
        workspace.processAPIQueue()
        _ = try await blocked.value
        try await wait { !workspace.busy }
        XCTAssertNil(workspace.status)
        XCTAssertNil(api.modelID)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Pressure unavailable")
    }
}
