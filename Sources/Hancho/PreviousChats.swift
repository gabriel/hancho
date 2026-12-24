import Foundation
import SQLite3

/// Take one consistent snapshot on first launch. The previous app can still
/// have a live WAL. Keep the source and all of its sidecar files in place.
enum PreviousChats {
    static func database(in support: URL, bundleID: String) throws -> URL {
        let manager = FileManager.default
        let folder = support.appending(path: "Hancho")
        let destination = folder.appending(path: "\(bundleID).sqlite")
        guard !manager.fileExists(atPath: destination.path) else { return destination }

        let legacy = support.appending(path: "Hondo")
        guard manager.fileExists(atPath: legacy.path) else { return destination }
        let source: URL
        if bundleID == "dev.fritz.Hancho" {
            source = legacy.appending(path: "dev.fritz.Hondo.sqlite")
        } else if bundleID.hasPrefix("dev.fritz.Hancho.debug.") {
            // Renaming the checkout changes its debug suffix. Only seed the
            // first debug checkout and only from an unambiguous old profile.
            if manager.fileExists(atPath: folder.path) {
                let existing = try manager.contentsOfDirectory(atPath: folder.path)
                guard !existing.contains(where: { $0.hasPrefix("dev.fritz.Hancho.debug.") && $0.hasSuffix(".sqlite") })
                    else { return destination }
            }
            let candidates = try manager.contentsOfDirectory(atPath: legacy.path)
                .filter { $0.hasPrefix("dev.fritz.Hondo.debug.") && $0.hasSuffix(".sqlite") }
            guard candidates.count == 1, let name = candidates.first else { return destination }
            source = legacy.appending(path: name)
        } else {
            return destination
        }
        guard manager.fileExists(atPath: source.path) else { return destination }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".\(UUID().uuidString).sqlite")
        defer { try? manager.removeItem(at: temporary) }
        try snapshot(source, to: temporary)
        try manager.moveItem(at: temporary, to: destination)
        return destination
    }

    private static func snapshot(_ source: URL, to destination: URL) throws {
        let failure = ChatFailure("Couldn’t copy your previous chats. Close the previous app and reopen Hancho. The original chats are unchanged.")
        var input: OpaquePointer?
        var output: OpaquePointer?
        defer {
            sqlite3_close(output)
            sqlite3_close(input)
        }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              sqlite3_open_v2(source.path, &input, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let copy = sqlite3_backup_init(output, "main", input, "main") else { throw failure }
        let result = sqlite3_backup_step(copy, -1)
        let finished = sqlite3_backup_finish(copy)
        guard result == SQLITE_DONE && finished == SQLITE_OK else { throw failure }
    }
}
