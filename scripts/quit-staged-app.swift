import AppKit

let bundle = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory).resolvingSymlinksInPath()
let matches = NSRunningApplication.runningApplications(withBundleIdentifier: CommandLine.arguments[2])
    .filter { $0.bundleURL?.resolvingSymlinksInPath() == bundle }
for app in matches where !app.isTerminated {
    guard app.terminate() else { throw CocoaError(.userCancelled) }
    let deadline = Date().addingTimeInterval(20)
    while !app.isTerminated, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    guard app.isTerminated else {
        FileHandle.standardError.write(Data("The staged Hancho is still running.\n".utf8))
        exit(1)
    }
}
