import Darwin
import Foundation

/// The command is signed inside the app. Installation creates only a
/// per-user link and refuses to replace an existing file or another app's link.
struct TerminalCommand {
    enum Tool: String { case hancho, memory = "hancho-memory" }
    enum Status { case available, installed, occupied, missing }

    let executable: URL
    let link: URL

    init(_ tool: Tool, bundle: URL = Bundle.main.bundleURL,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        executable = bundle.appending(path: "Contents/Helpers/\(tool.rawValue)")
        link = home.appending(path: ".local/bin/\(tool.rawValue)")
    }

    var status: Status {
        let files = FileManager.default
        if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
            return destination == executable.path ? .installed : .occupied
        }
        if files.fileExists(atPath: link.path) { return .occupied }
        return files.isExecutableFile(atPath: executable.path) ? .available : .missing
    }

    func install() throws {
        let files = FileManager.default
        guard status == .available else { throw CocoaError(.fileWriteFileExists) }
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: executable)
    }

    func uninstall() throws {
        guard status == .installed else { throw CocoaError(.fileNoSuchFile) }
        guard unlink(link.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
