import Foundation

/// Runs one camera command at a time, connecting and reconnecting as needed.
actor CameraClient {
    private var session: PTPSession?
    private var busy = false
    private var piecesOnly = false
    private var urgent: [CheckedContinuation<Void, Never>] = []
    private var background: [CheckedContinuation<Void, Never>] = []

    /// `isBackground` work (thumbnails) waits behind anything the user asked for.
    func run<T>(isBackground: Bool = false,
                _ work: @Sendable (PTPSession) async throws -> T) async throws -> T {
        await lock(isBackground)
        defer { unlock() }
        try Task.checkCancellation()
        do {
            return try await work(try await connected())
        } catch is LinkError {
            // The camera often drops an idle connection: reconnect and retry once.
            drop()
            do {
                return try await work(try await connected())
            } catch let error as LinkError {
                drop()
                throw error
            }
        }
    }

    /// The full JPEG. Switches to fetching in pieces once the camera gives up (0x2007).
    func photo(_ handle: UInt32, size: Int,
               report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        if !piecesOnly {
            do {
                return try await run { try await $0.photo(handle, report: report) }
            } catch let error as CameraError where error.code == 0x2007 {
                piecesOnly = true
                await disconnect()  // start again with a clean session
            }
        }
        return try await run { try await $0.photoInPieces(handle, size: size, report: report) }
    }

    func disconnect() async {
        await lock(false)
        drop()
        unlock()
    }

    private func connected() async throws -> PTPSession {
        if let session { return session }
        var failures: [String] = []
        for host in ["192.168.1.1", "192.168.0.1"] {
            do {
                let new = try await PTPSession.connect(host: host)
                session = new
                return new
            } catch {
                failures.append("\(host): \(error.localizedDescription)")
            }
        }
        throw LinkError(message: failures.joined(separator: "\n"))
    }

    private func drop() {
        session?.close()
        session = nil
    }

    private func lock(_ isBackground: Bool) async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiter in
            if isBackground {
                background.append(waiter)
            } else {
                urgent.append(waiter)
            }
        }
    }

    private func unlock() {
        if !urgent.isEmpty {
            urgent.removeFirst().resume()
        } else if !background.isEmpty {
            background.removeLast().resume()  // newest first: that is what is on screen
        } else {
            busy = false
        }
    }
}
