import Foundation

/// Runs one camera command at a time, connecting and reconnecting as needed.
actor CameraClient {
    private var session: PTPSession?
    private var busy = false
    private var paused = false
    private var unreachable: LinkError?
    private var wholeOnly = false
    private var urgent: [CheckedContinuation<Void, Never>] = []
    private var background: [CheckedContinuation<Void, Never>] = []

    /// `isBackground` work (thumbnails) waits behind anything the user asked for.
    func run<T>(isBackground: Bool = false,
                _ work: @Sendable (PTPSession) async throws -> T) async throws -> T {
        await lock(isBackground)
        defer { unlock() }
        try Task.checkCancellation()
        if isBackground {
            if paused { throw CancellationError() }
            // Do not let every waiting thumbnail try to reach a camera that is gone.
            if let unreachable { throw unreachable }
        }
        return try await attempt(work)
    }

    private func attempt<T>(_ work: @Sendable (PTPSession) async throws -> T) async throws -> T {
        do {
            return try await once(work)
        } catch let error as LinkError where !error.whileConnecting {
            // The camera often drops an idle connection: reconnect and retry once.
            return try await once(work)
        }
    }

    private func once<T>(_ work: @Sendable (PTPSession) async throws -> T) async throws -> T {
        do {
            return try await work(try await connected())
        } catch let error as LinkError {
            drop()
            throw error
        }
    }

    /// The full JPEG, fetched in pieces so that a hiccup costs one piece and not the whole photo.
    func photo(_ handle: UInt32, size: Int,
               report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        await lock(false)
        defer { unlock() }
        var data = Data()
        var pieceSize = 256 * 1024
        var failures = 0
        while !wholeOnly, data.count < size {
            try Task.checkCancellation()
            let offset = data.count
            let count = min(pieceSize, size - offset)
            do {
                data.append(try await once {
                    try await $0.piece(handle, offset: offset, count: count) { report(offset + $0) }
                })
                failures = 0
            } catch let error as CameraError where error.code == 0x2005 {
                wholeOnly = true  // the camera does not know this command
            } catch where Self.isWorthRetrying(error) && failures < 4 {
                failures += 1
                if data.isEmpty, failures == 3 { break }  // not one piece worked
                pieceSize = max(pieceSize / 2, 32 * 1024)
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        if data.count == size { return data }

        failures = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await once { try await $0.photo(handle, report: report) }
            } catch where Self.isWorthRetrying(error) && failures < 2 {
                failures += 1
                await end()  // start again with a clean session
            }
        }
    }

    private static func isWorthRetrying(_ error: Error) -> Bool {
        if let link = error as? LinkError { return !link.whileConnecting }
        // Incomplete transfer, or busy.
        return [0x2007, 0x2019].contains((error as? CameraError)?.code)
    }

    func disconnect() async {
        await lock(false)
        await end()
        unlock()
    }

    /// While paused (app not on screen), thumbnails do not reopen the connection.
    func setPaused(_ value: Bool) async {
        paused = value
        if value { await disconnect() }
    }

    /// Keeps trying for a while: the camera may be waking up or letting go of an old connection.
    private func connected() async throws -> PTPSession {
        if let session { return session }
        let deadline = Date().addingTimeInterval(25)
        while true {
            var failures: [String] = []
            do {
                for camera in try CameraAddress.find() {
                    do {
                        let new = try await PTPSession.connect(camera)
                        session = new
                        unreachable = nil
                        return new
                    } catch {
                        failures.append("\(camera.host): \(error.localizedDescription)")
                    }
                }
            } catch let error as LinkError {
                unreachable = error
                throw error
            }
            if Date() > deadline {
                let error = LinkError(message: failures.joined(separator: "\n"),
                                      whileConnecting: true)
                unreachable = error
                throw error
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func end() async {
        let old = session
        session = nil
        await old?.close()
    }

    private func drop() {
        session?.abandon()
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
