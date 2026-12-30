// Minimal host for the release library. Use Hancho's normal load command and
// authenticated Local API without starting the app or reading its preferences.
import CryptoKit
import Foundation

if CommandLine.arguments.dropFirst().first == "--catalog" {
    print(#"{"version":\#(hancho_bundled_catalog_version()),"models":\#(String(cString: hancho_catalog()))}"#)
    exit(0)
}

let ready = DispatchSemaphore(value: 0)
let context = Unmanaged.passUnretained(ready).toOpaque()
let api = withUnsafeBytes(of: UUID().uuid) { hancho_api_create(Array($0)) }
let session = hancho_create(api)
defer {
    hancho_api_stop(api)
    hancho_destroy(session)
    hancho_api_destroy(api)
}

func request(_ command: String) {
    let input = Array(command.utf8)
    hancho_request(session, input, input.count, context, { _, bytes, size in
        print(String(decoding: UnsafeBufferPointer(start: bytes, count: size), as: UTF8.self))
        fflush(stdout)
    }, { _ in false })
}

guard let key = readLine(), !key.isEmpty else { fatalError("Missing key") }
hancho_api_authorize(api, 1, Array(SHA256.hash(data: Data(key.utf8))))
let port = hancho_api_start(api, 0, context) { context in
    Unmanaged<DispatchSemaphore>.fromOpaque(context).takeUnretainedValue().signal()
}
guard port != 0 else { fatalError("Could not start Hancho") }
print(port)
fflush(stdout)
if let load = readLine() { request(load) }

// One client, one command per reply. Closing stdin ends the benchmark.
while readLine() != nil {
    var client: UInt64 = 0
    var ticket: UInt64 = 0
    while ticket == 0 {
        guard ready.wait(timeout: .now() + 10) == .success else { fatalError("Missing API request") }
        ticket = hancho_api_reserve(api, &client)
    }
    request(#"{"operation":"serve","ticket":\#(ticket)}"#)
    hancho_api_finish(api, ticket)
}
