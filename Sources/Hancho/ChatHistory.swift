import Foundation
import FritzChatCore
import FritzState

struct Project: Identifiable, Equatable {
    let id: Int64
    let name: String
    let chats: [Chat]
    let currentChat: Int64?
    let model: String?
}

struct Chat: Identifiable, Equatable {
    let id: Int64
    let title: String
    let model: String?
    let effort: ChatReasoningEffort?
    let updated: Date
    let archived: Bool
}

struct Turn: Identifiable, Equatable {
    enum Outcome: String { case complete, truncated, stopped, interrupted, failed }

    let id: Int64
    let prompt: String
    let response: String
    let outcome: Outcome
    let error: String?

    var messages: [Message] {
        guard outcome == .complete || outcome == .truncated else { return [] }
        return [Message(role: .user, content: prompt), Message(role: .assistant, content: response)]
    }
}

struct ChatHistory {
    let projects: [Project]
    let project: Project?
    let chat: Chat?
    var draft: String
    let turns: [Turn]

    func project(containing chat: Int64) -> Project? {
        projects.first { project in project.chats.contains { $0.id == chat } }
    }
}

struct ModelSettings {
    var quantized = false
    var standardFit: UInt32?
    var quantizedFit: UInt32?
}


/// The sidebar needs titles across projects. Only the open chat loads its full draft and transcript.
/// An unfinished turn is recoverable even if the process exits during inference.
struct ChatDatabase {
    private let db: StateDatabase

    init(url: URL) throws {
        db = try StateDatabase(url: url, migrations: ["""
            CREATE TABLE projects (
                id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE COLLATE NOCASE,
                selected INTEGER NOT NULL DEFAULT 0, current_chat INTEGER, model TEXT
            );
            CREATE TABLE chats (
                id INTEGER PRIMARY KEY AUTOINCREMENT, project INTEGER NOT NULL REFERENCES projects ON DELETE CASCADE,
                title TEXT, draft TEXT NOT NULL DEFAULT '', model TEXT
            );
            CREATE INDEX project_chats ON chats(project, id);
            CREATE TABLE turns (
                id INTEGER PRIMARY KEY AUTOINCREMENT, chat INTEGER NOT NULL REFERENCES chats ON DELETE CASCADE,
                prompt TEXT NOT NULL, response TEXT NOT NULL DEFAULT '', outcome TEXT NOT NULL DEFAULT 'interrupted',
                error TEXT
            );
            CREATE INDEX chat_turns ON turns(chat, id);
            """, """
            ALTER TABLE chats ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE chats ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE chats ADD COLUMN effort TEXT;
            UPDATE chats SET updated_at = unixepoch();
            CREATE TRIGGER chat_updated AFTER UPDATE OF title, draft, model, effort ON chats
                BEGIN UPDATE chats SET updated_at = unixepoch() WHERE id = NEW.id; END;
            CREATE TABLE local_files (
                path TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL,
                context INTEGER NOT NULL, repository TEXT
            );
            CREATE TABLE model_settings (
                id TEXT PRIMARY KEY NOT NULL, quantized INTEGER NOT NULL DEFAULT 0,
                standard_fit INTEGER, quantized_fit INTEGER, last_used INTEGER
            );
            """], schema: [
                "projects": ["id", "name", "selected", "current_chat", "model"],
                "chats": ["id", "project", "title", "draft", "model", "archived", "updated_at", "effort"],
                "local_files": ["path", "name", "size", "context", "repository"],
                "model_settings": ["id", "quantized", "standard_fit", "quantized_fit", "last_used"],
                "turns": ["id", "chat", "prompt", "response", "outcome", "error"],
            ])
    }

    func history() throws -> ChatHistory {
        let chatRows = try db.query("""
            SELECT id, project, title, CASE WHEN title IS NULL THEN substr(draft, 1, 70) END AS preview,
                   model, effort, archived, updated_at
            FROM chats ORDER BY updated_at DESC, id DESC
            """)
        let chats = try Dictionary(grouping: chatRows) { try $0.id("project") }.mapValues { rows in
            try rows.map { row in
                let preview = (row["preview"]?.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return Chat(id: try row.id(), title: row["title"]?.string ?? (preview.isEmpty ? "New Chat" : preview),
                            model: row["model"]?.string,
                            effort: row["effort"]?.string.flatMap(ChatReasoningEffort.init(rawValue:)),
                            updated: Date(timeIntervalSince1970: Double(row["updated_at"]?.integer ?? 0)),
                            archived: row["archived"]?.integer == 1)
            }
        }
        let rows = try db.query("SELECT id, name, selected, current_chat, model FROM projects ORDER BY id")
        let projects = try rows.map { row in
            let id = try row.id()
            return Project(id: id, name: try row.text("name"), chats: chats[id] ?? [],
                           currentChat: row["current_chat"]?.integer, model: row["model"]?.string)
        }
        let selected = rows.firstIndex { $0["selected"]?.integer == 1 }
        let project = selected.map { projects[$0] } ?? projects.first
        guard let project else {
            return ChatHistory(projects: [], project: nil, chat: nil, draft: "", turns: [])
        }
        if project.currentChat == nil && !project.chats.contains(where: { !$0.archived }) {
            return ChatHistory(projects: projects, project: project, chat: nil, draft: "", turns: [])
        }
        guard let chat = project.chats.first(where: { $0.id == project.currentChat && !$0.archived }) else {
            throw StateDatabaseError("This project has no chat.")
        }
        let draft = try db.query("SELECT draft FROM chats WHERE id = ?", [.integer(chat.id)]).first?.text("draft") ?? ""
        let turns = try db.query("SELECT * FROM turns WHERE chat = ? ORDER BY id", [.integer(chat.id)]).map { row in
            guard let outcome = Turn.Outcome(rawValue: try row.text("outcome")) else {
                throw StateDatabaseError("This chat contains an unsupported response.")
            }
            return Turn(id: try row.id(), prompt: try row.text("prompt"), response: try row.text("response"),
                        outcome: outcome, error: row["error"]?.string)
        }
        return ChatHistory(projects: projects, project: project, chat: chat, draft: draft, turns: turns)
    }

    func change(_ edit: () throws -> Void) throws -> ChatHistory {
        try db.transaction {
            try edit()
            return try history()
        }
    }

    func createProject(_ name: String, model: String? = nil) throws {
        let row = try db.query("INSERT INTO projects(name, model) VALUES (?, ?) RETURNING id",
                               [.text(name), model.map(SQLValue.text) ?? .null])
        guard let id = try row.first?.id() else { throw StateDatabaseError("Could not create this project.") }
        try selectProject(id)
        try newChat(in: id)
    }

    func selectProject(_ id: Int64) throws {
        try db.execute("UPDATE projects SET selected = (id = ?)", [.integer(id)])
    }

    func editProject(_ id: Int64, name: String, model: String?) throws {
        try db.execute("UPDATE projects SET name = ?, model = ? WHERE id = ?",
                       [.text(name), model.map(SQLValue.text) ?? .null, .integer(id)])
    }

    func deleteProject(_ id: Int64) throws {
        try db.execute("DELETE FROM projects WHERE id = ?", [.integer(id)])
    }

    func newChat(in project: Int64) throws {
        let rows = try db.query("INSERT INTO chats(project, model, updated_at) SELECT id, model, unixepoch() FROM projects WHERE id = ? RETURNING id",
                                [.integer(project)])
        guard let id = try rows.first?.id() else { throw StateDatabaseError("Could not create this chat.") }
        try selectChat(id, in: project)
    }

    func selectChat(_ id: Int64, in project: Int64) throws {
        try db.execute("""
            UPDATE projects SET current_chat = ? WHERE id = ? AND EXISTS (
                SELECT 1 FROM chats WHERE id = ? AND project = ? AND archived = 0
            )
            """, [.integer(id), .integer(project), .integer(id), .integer(project)])
    }

    func renameChat(_ id: Int64, title: String) throws {
        try db.execute("UPDATE chats SET title = ? WHERE id = ?", [.text(title), .integer(id)])
    }

    func updateChat(_ id: Int64, in project: Int64, action: ChatHistoryAction) throws {
        let change = switch action {
        case .archive: "UPDATE chats SET archived = 1"
        case .restore: "UPDATE chats SET archived = 0"
        case .delete: "DELETE FROM chats"
        }
        try db.execute("\(change) WHERE id = ? AND project = ?", [.integer(id), .integer(project)])
        if action == .restore {
            try db.execute("""
                UPDATE projects SET current_chat = ? WHERE id = ? AND current_chat IS NULL
                """, [.integer(id), .integer(project)])
            return
        }
        guard try db.query("SELECT id FROM projects WHERE id = ? AND current_chat = ?",
                           [.integer(project), .integer(id)]).first != nil else { return }
        if let next = try db.query("SELECT id FROM chats WHERE project = ? AND archived = 0 ORDER BY updated_at DESC, id DESC LIMIT 1",
                                   [.integer(project)]).first?.id() {
            try selectChat(next, in: project)
        } else if action == .archive {
            try newChat(in: project)
        } else {
            try db.execute("UPDATE projects SET current_chat = NULL WHERE id = ?", [.integer(project)])
        }
    }

    func selectModel(_ model: String, chat: Int64, project: Int64) throws {
        try db.execute("UPDATE chats SET model = ?, effort = NULL WHERE id = ? AND project = ?",
                       [.text(model), .integer(chat), .integer(project)])
        try db.execute("UPDATE projects SET model = ? WHERE id = ?", [.text(model), .integer(project)])
    }

    func saveEffort(_ effort: ChatReasoningEffort, chat: Int64) throws {
        try db.execute("UPDATE chats SET effort = ? WHERE id = ?", [.text(effort.rawValue), .integer(chat)])
    }

    func saveDraft(_ text: String, chat: Int64) throws {
        try db.execute("UPDATE chats SET draft = ? WHERE id = ?", [.text(text), .integer(chat)])
    }

    func begin(_ prompt: String, chat: Int64) throws {
        let title = String(prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(70))
        try db.execute("UPDATE chats SET draft = '', title = COALESCE(title, ?) WHERE id = ?", [.text(title), .integer(chat)])
        try db.execute("INSERT INTO turns(chat, prompt) VALUES (?, ?)", [.integer(chat), .text(prompt)])
    }

    /// Preserve a draft typed during generation. If there is no new draft,
    /// restore the unsent prompt instead of leaving an empty exchange.
    func restoreDraft(_ draft: String, chat: Int64, turn: Int64) throws -> Bool {
        guard try db.query("UPDATE chats SET draft = ? WHERE id = ? AND draft = '' RETURNING id",
                           [.text(draft), .integer(chat)]).first != nil else { return false }
        try db.execute("DELETE FROM turns WHERE id = ? AND chat = ?", [.integer(turn), .integer(chat)])
        return true
    }

    func register(_ file: LocalFile) throws {
        try db.execute("""
            INSERT INTO local_files(path, name, size, context, repository) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET name = excluded.name, size = excluded.size,
                context = excluded.context, repository = excluded.repository
            """, [.text(file.path), .text(file.name), .integer(Int64(clamping: file.size)),
                  .integer(Int64(file.context)), file.repository.map(SQLValue.text) ?? .null])
    }

    func localFiles() throws -> [LocalFile] {
        try db.query("SELECT * FROM local_files ORDER BY name").map { row in
            guard let bytes = row["size"]?.integer, bytes >= 0, let context = row["context"]?.integer,
                  let tokens = UInt32(exactly: context) else { throw StateDatabaseError("Invalid GGUF metadata.") }
            return LocalFile(path: try row.text("path"), name: try row.text("name"), size: UInt64(bytes),
                             context: tokens, repository: row["repository"]?.string)
        }
    }

    func modelSettings() throws -> [String: ModelSettings] {
        var result: [String: ModelSettings] = [:]
        for row in try db.query("SELECT * FROM model_settings") {
            result[try row.text("id")] = ModelSettings(
                quantized: row["quantized"]?.integer == 1,
                standardFit: row["standard_fit"]?.integer.flatMap(UInt32.init(exactly:)),
                quantizedFit: row["quantized_fit"]?.integer.flatMap(UInt32.init(exactly:))
            )
        }
        return result
    }

    func saveSettings(_ settings: ModelSettings, for id: String) throws {
        try db.execute("""
            INSERT INTO model_settings(id, quantized, standard_fit, quantized_fit) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET quantized = excluded.quantized, standard_fit = excluded.standard_fit,
                quantized_fit = excluded.quantized_fit
            """, [.text(id), .integer(settings.quantized ? 1 : 0),
                  settings.standardFit.map { .integer(Int64($0)) } ?? .null,
                  settings.quantizedFit.map { .integer(Int64($0)) } ?? .null])
    }

    func recordSelection(_ id: String) throws {
        try db.execute("""
            INSERT INTO model_settings(id, last_used) VALUES (?, (SELECT coalesce(max(last_used), 0) + 1 FROM model_settings))
            ON CONFLICT(id) DO UPDATE SET last_used = excluded.last_used
            """, [.text(id)])
    }

    func recentModels() throws -> [String] {
        try db.query("SELECT id FROM model_settings WHERE last_used IS NOT NULL ORDER BY last_used DESC LIMIT 6")
            .map { try $0.text("id") }
    }

    func finish(_ id: Int64, response: String, outcome: Turn.Outcome, error: String?) throws {
        try db.execute("UPDATE turns SET response = ?, outcome = ?, error = ? WHERE id = ?",
                       [.text(response), .text(outcome.rawValue), error.map(SQLValue.text) ?? .null, .integer(id)])
    }
}

private extension Dictionary where Key == String, Value == SQLValue {
    func id(_ column: String = "id") throws -> Int64 {
        guard let id = self[column]?.integer else { throw StateDatabaseError("Missing record ID.") }
        return id
    }

    func text(_ column: String) throws -> String {
        guard let value = self[column]?.string else { throw StateDatabaseError("Missing \(column) in chat history.") }
        return value
    }
}
