import CryptoKit
import Foundation

// Runs the app's camera code through a normal visit: list, thumbnails, two photos, reconnect.
// Usage: visit <SHA-256 of the photo>

setvbuf(stdout, nil, _IOLBF, 0)
let wanted = CommandLine.arguments[1]
let client = CameraClient()

func timed<T>(_ name: String, _ work: () async throws -> T) async throws -> T {
    let start = Date()
    do {
        let result = try await work()
        print(String(format: "%@ %.1fs", name, Date().timeIntervalSince(start)), terminator: "; ")
        return result
    } catch {
        print(String(format: "%@ FAILED after %.1fs: %@", name, Date().timeIntervalSince(start),
                     error.localizedDescription))
        exit(1)
    }
}

let handles = try await timed("list") { try await client.run { try await $0.jpegHandles() } }
guard handles.count == 20 else { print("wrong list"); exit(1) }
try await timed("8 thumbnails") {
    for handle in handles.prefix(8) {
        _ = try await client.run(isBackground: true) { try await $0.thumbnail(handle) }
    }
}
let info = try await client.run { try await $0.info(handles[0]) }
for visit in 1...2 {
    let data = try await timed("photo \(visit)") {
        try await client.photo(handles[0], size: info.size) { _ in }
    }
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard hash == wanted else { print("photo is damaged (\(data.count) bytes)"); exit(1) }
    // What "Reconnect camera" does.
    await client.disconnect()
    _ = try await timed("reconnect") { try await client.run { try await $0.jpegHandles() } }
}
await client.disconnect()
print("OK")
