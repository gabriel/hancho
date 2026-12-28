import Foundation
import FritzChatCore
import FritzState

struct Chat: Identifiable, Equatable {
    let id: Int64
    let title: String
    let model: String?
    let effort: ChatReasoningEffort?
}

struct ArchivedChat: Identifiable, Equatable {
    let id: Int64
    let title: String
    let model: String?
    let archivedAt: Date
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
    let chat: Chat
    var draft: String
    let turns: [Turn]
    let archived: [ArchivedChat]
    let retentionDays: Int

    func expiredCount(after days: Int, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        return archived.filter { $0.archivedAt < cutoff }.count
    }
}

struct ModelContextFits {
    var standard: UInt32?
    var quantized: UInt32?
}

/// Only the active chat loads its draft and transcript. Archive rows are summaries.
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
            """, """
            -- Keep legacy project names and foreign keys intact. The project is
            -- now only a storage parent. The app always has one active chat.
            INSERT INTO projects(name, selected) SELECT 'Hancho', 1 WHERE NOT EXISTS (SELECT 1 FROM projects);
            ALTER TABLE chats ADD COLUMN archived_at INTEGER;
            -- Older versions recorded edits but not archive dates. Start the
            -- retention period at upgrade, even for previously archived chats.
            UPDATE chats SET archived_at = unixepoch()
            WHERE archived = 1 OR id IS NOT (
                SELECT current_chat FROM projects ORDER BY selected DESC, id LIMIT 1
            );
            ALTER TABLE chats DROP COLUMN archived;
            INSERT INTO chats(project, model, draft, updated_at)
                SELECT id, model, '', unixepoch() FROM projects
                WHERE NOT EXISTS (SELECT 1 FROM chats WHERE archived_at IS NULL)
                ORDER BY selected DESC, id LIMIT 1;
            CREATE UNIQUE INDEX active_chat ON chats((1)) WHERE archived_at IS NULL;
            CREATE INDEX archive_dates ON chats(archived_at);
            CREATE TABLE chat_settings (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                retention_days INTEGER NOT NULL CHECK (retention_days BETWEEN 1 AND 3650)
            );
            INSERT INTO chat_settings VALUES (1, 30);
            """], schema: [
                "projects": ["id", "name", "selected", "current_chat", "model"],
                "chats": ["id", "project", "title", "draft", "model", "archived_at", "updated_at", "effort"],
                "chat_settings": ["id", "retention_days"],
                "local_files": ["path", "name", "size", "context", "repository"],
                "model_settings": ["id", "quantized", "standard_fit", "quantized_fit", "last_used"],
                "turns": ["id", "chat", "prompt", "response", "outcome", "error"],
            ])
    }

    func history() throws -> ChatHistory {
        guard let row = try db.query("SELECT id, title, draft, model, effort FROM chats WHERE archived_at IS NULL").first,
              let days = try db.query("SELECT retention_days FROM chat_settings").first?["retention_days"]?.integer else {
            throw StateDatabaseError("Couldn’t open the current chat.")
        }
        let draft = try row.text("draft")
        let chat = Chat(id: try row.id(), title: row["title"]?.string ?? Self.preview(draft),
                        model: row["model"]?.string,
                        effort: row["effort"]?.string.flatMap(ChatReasoningEffort.init(rawValue:)))
        let archived = try db.query("""
            SELECT id, title, CASE WHEN title IS NULL THEN substr(draft, 1, 70) END AS preview, model, archived_at
            FROM chats WHERE archived_at IS NOT NULL ORDER BY archived_at DESC, updated_at DESC, id DESC
            """).map { row in
                ArchivedChat(id: try row.id(), title: row["title"]?.string ?? Self.preview(row["preview"]?.string ?? ""),
                             model: row["model"]?.string,
                             archivedAt: Date(timeIntervalSince1970: Double(try row.id("archived_at"))))
            }
        let turns = try db.query("SELECT * FROM turns WHERE chat = ? ORDER BY id", [.integer(chat.id)]).map { row in
            guard let outcome = Turn.Outcome(rawValue: try row.text("outcome")) else {
                throw StateDatabaseError("This chat contains an unsupported response.")
            }
            return Turn(id: try row.id(), prompt: try row.text("prompt"), response: try row.text("response"),
                        outcome: outcome, error: row["error"]?.string)
        }
        return ChatHistory(chat: chat, draft: draft, turns: turns, archived: archived, retentionDays: Int(days))
    }

    private static func preview(_ text: String) -> String {
        let preview = text.prefix(70).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return preview.isEmpty ? "New Chat" : preview
    }

    func change(_ edit: () throws -> Void) throws -> ChatHistory {
        try db.transaction {
            try edit()
            return try history()
        }
    }

    /// Swap chats in the same transaction as loading the replacement. A missing
    /// restore target or an unreadable transcript rolls the entire swap back.
    func replaceChat(_ current: Int64, restoring target: Int64? = nil, delete: Bool = false,
                     now: Date = .now) throws -> ChatHistory {
        try change {
            let timestamp = SQLValue.integer(Int64(now.timeIntervalSince1970))
            guard let old = try db.query("""
                UPDATE chats SET archived_at = ? WHERE id = ? AND archived_at IS NULL
                RETURNING project, model, effort
                """, [timestamp, .integer(current)]).first else {
                throw StateDatabaseError("The current chat changed.")
            }
            if let target {
                guard target != current, try db.query("""
                    UPDATE chats SET archived_at = NULL WHERE id = ? AND archived_at IS NOT NULL RETURNING id
                    """, [.integer(target)]).first != nil else {
                    throw StateDatabaseError("This chat is no longer in the archive.")
                }
            } else {
                try db.execute("INSERT INTO chats(project, model, effort, draft, updated_at) VALUES (?, ?, ?, '', ?)",
                               [.integer(try old.id("project")), old["model"] ?? .null, old["effort"] ?? .null, timestamp])
            }
            if delete {
                try deleteArchivedChat(current)
            } else {
                // Do not accumulate empty rows when repeatedly starting fresh.
                try db.execute("""
                    DELETE FROM chats WHERE id = ? AND title IS NULL AND draft = ''
                    AND NOT EXISTS (SELECT 1 FROM turns WHERE chat = chats.id)
                    """, [.integer(current)])
            }
        }
    }

    func renameChat(_ id: Int64, title: String) throws {
        try db.execute("UPDATE chats SET title = ? WHERE id = ? AND archived_at IS NULL", [.text(title), .integer(id)])
    }

    func deleteArchivedChat(_ id: Int64) throws {
        try db.execute("DELETE FROM chats WHERE id = ? AND archived_at IS NOT NULL", [.integer(id)])
    }

    func pruneArchive(now: Date, retentionDays: Int? = nil) throws {
        if let retentionDays {
            try db.execute("UPDATE chat_settings SET retention_days = ?", [.integer(Int64(retentionDays))])
        }
        try db.execute("""
            DELETE FROM chats WHERE archived_at < ? - (SELECT retention_days * 86400 FROM chat_settings)
            """, [.real(now.timeIntervalSince1970)])
    }

    func selectModel(_ model: String, chat: Int64) throws {
        try db.execute("UPDATE chats SET model = ?, effort = NULL WHERE id = ?",
                       [.text(model), .integer(chat)])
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

    // The legacy quantized flag is intentionally ignored. A previous load
    // describes what fit then and must never force the next cache mode.
    func contextFits() throws -> [String: ModelContextFits] {
        var result: [String: ModelContextFits] = [:]
        for row in try db.query("SELECT id, standard_fit, quantized_fit FROM model_settings") {
            result[try row.text("id")] = ModelContextFits(
                standard: row["standard_fit"]?.integer.flatMap(UInt32.init(exactly:)),
                quantized: row["quantized_fit"]?.integer.flatMap(UInt32.init(exactly:))
            )
        }
        return result
    }

    func saveContextFits(_ fits: ModelContextFits, for id: String) throws {
        try db.execute("""
            INSERT INTO model_settings(id, standard_fit, quantized_fit) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET standard_fit = excluded.standard_fit, quantized_fit = excluded.quantized_fit
            """, [.text(id), fits.standard.map { .integer(Int64($0)) } ?? .null,
                  fits.quantized.map { .integer(Int64($0)) } ?? .null])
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
