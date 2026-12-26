import AppKit
import Darwin

// Usage: staged-app.swift APP BUNDLE_ID [DATA_ID --quit|--open SOURCE|--smoke SOURCE|--test SOURCE COMMAND ...]
// The two-argument form only quits the release build at the exact checkout path.
let arguments = CommandLine.arguments
guard arguments.count == 3 || (arguments.count == 5 && arguments[4] == "--quit") ||
        (arguments.count == 6 && ["--open", "--smoke"].contains(arguments[4])) ||
        (arguments.count >= 7 && arguments[4] == "--test") else {
    exit(EX_USAGE)
}
let bundle = URL(filePath: arguments[1], directoryHint: .isDirectory)
let bundleID = arguments[2]
let owner = arguments.count > 3 ? arguments[3] : nil
let action = arguments.count > 4 ? arguments[4] : "--quit"
let files = FileManager.default

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func processExists(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 { return true }
    return errno != ESRCH
}

@MainActor func runningApps() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { !$0.isTerminated }
}

@MainActor func isTestHost(_ app: NSRunningApplication) -> Bool {
    guard let url = app.bundleURL else { return false }
    return files.fileExists(atPath: url.appending(path: "Contents/PlugIns/HanchoTests.xctest").path)
}

@MainActor func quit(_ app: NSRunningApplication) throws {
    // The app may finish its smoke launch and exit on its own before we send
    // the quit request. AppKit can cache isTerminated, so verify the captured
    // process ID directly and only treat ESRCH for this process as a stop.
    let pid = app.processIdentifier
    if processExists(pid), !app.terminate(), processExists(pid) {
        throw Failure("Hancho declined to quit.")
    }
    let deadline = Date().addingTimeInterval(20)
    while processExists(pid), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    guard !processExists(pid) else { throw Failure("The staged Hancho is still running.") }
}

@MainActor func prepare() throws {
    var running = runningApps()
    // Xcode and older checkouts can already be testing outside our lock.
    // Give a hosted run time to finish without closing anyone's interactive app.
    if action != "--quit", !running.isEmpty, running.allSatisfy(isTestHost) {
        FileHandle.standardError.write(Data("Waiting for an existing Hancho test run to finish…\n".utf8))
        let deadline = Date().addingTimeInterval(120)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            running = runningApps()
        } while !running.isEmpty && running.allSatisfy(isTestHost) && Date() < deadline
    }
    guard !running.isEmpty else { return }
    let dataID = Bundle(url: bundle)?.object(forInfoDictionaryKey: "HanchoDataIdentifier") as? String
    let ours = running.filter {
        $0.bundleURL?.resolvingSymlinksInPath() == bundle.resolvingSymlinksInPath() &&
            (owner == nil || dataID == owner)
    }
    if action == "--test" || (action != "--quit" && ours.count != running.count) {
        let location = running.first?.bundleURL.map { " at " + $0.path } ?? ""
        throw Failure("Hancho Debug is running\(location). Wait for tests to finish or quit it before continuing.")
    }
    for app in ours { try quit(app) }
}

@MainActor func run() async throws -> Int32 {
    let parent = bundle.deletingLastPathComponent()
    // Opening with O_EXLOCK waits for other checkouts. Keep the file in place
    // so every contender locks the same inode, including during XCTest.
    var lock: Int32 = -1
    if owner != nil {
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        lock = open(parent.appending(path: "session.lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    defer { if lock >= 0 { close(lock) } }
    if action == "--quit" {
        try prepare()
        return 0
    }

    let source = URL(filePath: arguments[5], directoryHint: .isDirectory)
    guard Bundle(url: source)?.bundleIdentifier == bundleID else {
        throw Failure("Expected \(bundleID) at \(source.path).")
    }
    let hadApp = files.fileExists(atPath: bundle.path)
    if hadApp, Bundle(url: bundle)?.bundleIdentifier != bundleID {
        throw Failure("Refusing to replace an unrelated app at \(bundle.path).")
    }
    let stage = parent.appending(path: ".stage-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(at: stage, withIntermediateDirectories: false)
    let copy = stage.appending(path: "Hancho.app", directoryHint: .isDirectory)
    var keepBackup = false
    defer { if !keepBackup { try? files.removeItem(at: stage) } }
    try files.copyItem(at: source, to: copy)
    try prepare()

    // Swap on the same volume. Never merge test plug-ins into the interactive app.
    func swap() throws {
        guard renamex_np(copy.path, bundle.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    if hadApp { try swap() }
    else { try files.moveItem(at: copy, to: bundle) }

    if action == "--test" {
        let test = Process()
        test.executableURL = URL(filePath: "/usr/bin/env")
        test.arguments = Array(arguments.dropFirst(6))
        let result = Result {
            try test.run()
            test.waitUntilExit()
            return test.terminationStatus
        }
        if hadApp {
            do { try swap() } catch {
                keepBackup = true
                throw Failure("Couldn’t restore Hancho Debug. The previous app is at \(copy.path).")
            }
        } else {
            try files.removeItem(at: bundle)
        }
        return try result.get()
    }

    let config = NSWorkspace.OpenConfiguration()
    if action == "--smoke" {
        // Start the ordinary app with a fresh database before swapping in the XCTest host.
        config.environment = ["HANCHO_DATA_DIR": stage.path, "HANCHO_MODELS_DIR": stage.appending(path: "Models").path]
    } else {
        config.environment = ProcessInfo.processInfo.environment.filter {
            ["HANCHO_DATA_DIR", "HANCHO_MODELS_DIR"].contains($0.key) && !$0.value.isEmpty
        }
    }
    // Wait for Launch Services to register this instance before releasing the lock.
    let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
    guard app.bundleURL?.resolvingSymlinksInPath() == bundle.resolvingSymlinksInPath(),
          app.bundleIdentifier == bundleID else {
        throw Failure("Launch Services opened a different copy of Hancho.")
    }
    print("Opened \(bundle.path)")
    if action == "--smoke", let owner {
        let pid = app.processIdentifier
        let database = stage.appending(path: "\(owner).sqlite")
        let deadline = Date().addingTimeInterval(30)
        while processExists(pid), !app.isFinishedLaunching || !files.fileExists(atPath: database.path),
              Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard processExists(pid) else { throw Failure("Hancho exited during launch.") }
        let ready = app.isFinishedLaunching && files.fileExists(atPath: database.path)
        try quit(app)
        guard ready else { throw Failure("Hancho did not finish opening its test database.") }
        print("Hancho finished launching and quit cleanly.")
    }
    return 0
}

do {
    exit(try await run())
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
