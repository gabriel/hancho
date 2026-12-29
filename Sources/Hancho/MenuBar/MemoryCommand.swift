import Foundation

/// The command is signed inside the app. Installation creates only a
/// per-user link and refuses to replace an existing file or another app's link.
struct MemoryCommand {
    enum Status { case available, installed, occupied, missing }

    var executable = Bundle.main.bundleURL.appending(path: "Contents/Helpers/hancho-memory")
    var link = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/hancho-memory")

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
        try FileManager.default.removeItem(at: link)
    }
}
