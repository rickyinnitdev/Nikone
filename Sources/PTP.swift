import Foundation
import Network

/// The connection is unusable; reconnecting may help.
struct LinkError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The camera answered, but refused the command.
struct CameraError: LocalizedError {
    let code: UInt16
    var errorDescription: String? { String(format: "The camera returned error 0x%04X.", code) }
}

extension Data {
    func uint(_ offset: Int, bytes: Int) throws -> UInt64 {
        guard offset >= 0, offset + bytes <= count else {
            throw LinkError(message: "The camera sent a short reply.")
        }
        var value: UInt64 = 0
        for i in 0..<bytes {
            value |= UInt64(self[startIndex + offset + i]) << (8 * i)
        }
        return value
    }

    mutating func append32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

/// One TCP connection to the camera.
final class Channel: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "p600.channel")

    init(host: String) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // The camera's Wi-Fi has no internet, so iOS would otherwise try mobile data.
        parameters.requiredInterfaceType = .wifi
        connection = NWConnection(host: NWEndpoint.Host(host), port: 15740, using: parameters)
    }

    /// Cancels the connection if the work is not finished in time, which fails the pending call.
    private func deadline(_ seconds: Double?) -> DispatchWorkItem {
        let item = DispatchWorkItem { [connection] in connection.cancel() }
        if let seconds { queue.asyncAfter(deadline: .now() + seconds, execute: item) }
        return item
    }

    func open() async throws {
        let timer = deadline(10)
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            var finished = false  // only touched on `queue`
            connection.stateUpdateHandler = { state in
                guard !finished else { return }
                switch state {
                case .ready:
                    finished = true
                    done.resume()
                case .failed(let error):
                    finished = true
                    done.resume(throwing: LinkError(message: error.localizedDescription))
                case .cancelled:
                    finished = true
                    done.resume(throwing: LinkError(message: "The camera did not answer."))
                default:
                    break  // .waiting also covers the Local Network permission prompt
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(type: UInt32, payload: Data = Data()) async throws {
        var packet = Data()
        packet.append32(UInt32(8 + payload.count))
        packet.append32(type)
        packet.append(payload)
        let timer = deadline(30)
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error {
                    done.resume(throwing: LinkError(message: error.localizedDescription))
                } else {
                    done.resume()
                }
            })
        }
    }

    private func read(_ count: Int, timeout: Double?) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let wanted = min(count - buffer.count, 65536)
            let timer = deadline(timeout)
            defer { timer.cancel() }
            let chunk = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: min(wanted, 32768), maximumLength: wanted) { data, _, _, error in
                    if let data, !data.isEmpty {
                        done.resume(returning: data)
                    } else {
                        let why = error?.localizedDescription ?? "The camera closed the connection."
                        done.resume(throwing: LinkError(message: why))
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    func receive(timeout: Double? = 30) async throws -> (type: UInt32, body: Data) {
        let header = try await read(8, timeout: timeout)
        let length = Int(try header.uint(0, bytes: 4))
        let type = UInt32(try header.uint(4, bytes: 4))
        guard length >= 8, length < 200_000_000 else {
            throw LinkError(message: "The camera sent a malformed packet.")
        }
        return (type, try await read(length - 8, timeout: timeout))
    }

    func close() {
        connection.cancel()
    }
}

/// A PTP/IP session. Not safe for concurrent use; CameraClient takes care of that.
final class PTPSession {
    private let commands: Channel
    private let events: Channel
    private var transaction: UInt32 = 0

    private init(host: String) {
        commands = Channel(host: host)
        events = Channel(host: host)
    }

    static func connect(host: String) async throws -> PTPSession {
        let session = PTPSession(host: host)
        do {
            try await session.handshake()
        } catch {
            session.close()
            throw error
        }
        return session
    }

    private func handshake() async throws {
        try await commands.open()
        var hello = Data((1...16).map { UInt8($0) })
        hello.append("Nikone".data(using: .utf16LittleEndian)!)
        hello.append(contentsOf: [0, 0])
        hello.append32(0x0001_0000)
        try await commands.send(type: 1, payload: hello)
        let ack = try await commands.receive()
        guard ack.type == 2, ack.body.count >= 4 else {
            throw LinkError(message: "The camera rejected the connection.")
        }

        try await events.open()
        try await events.send(type: 3, payload: ack.body.prefix(4))
        guard try await events.receive().type == 4 else {
            throw LinkError(message: "The camera rejected the event channel.")
        }
        // Answer the camera's "are you still there?" probes until the channel closes.
        let channel = events
        Task.detached {
            while let packet = try? await channel.receive(timeout: nil) {
                if packet.type == 13 { try? await channel.send(type: 14) }
            }
        }

        _ = try await command(0x1002, [1])  // open session
    }

    private func command(_ opcode: UInt16, _ parameters: [UInt32] = []) async throws -> Data {
        var request = Data()
        request.append32(1)
        request.append(UInt8(opcode & 0xFF))
        request.append(UInt8(opcode >> 8))
        request.append32(transaction)
        transaction += 1
        parameters.forEach { request.append32($0) }
        try await commands.send(type: 6, payload: request)

        var data = Data()
        var expected: UInt64?
        while true {
            let (type, body) = try await commands.receive()
            switch type {
            case 9:
                expected = try body.uint(4, bytes: 8)
            case 10, 12:
                data.append(body.dropFirst(4))
            case 13:
                try await commands.send(type: 14)
            case 7:
                let code = UInt16(try body.uint(0, bytes: 2))
                guard code == 0x2001 else { throw CameraError(code: code) }
                if let expected, expected != UInt64.max, expected != UInt64(data.count) {
                    throw LinkError(message: "The transfer was incomplete.")
                }
                return data
            default:
                break
            }
        }
    }

    /// Handles of all JPEG photos, newest first.
    func jpegHandles() async throws -> [UInt32] {
        let raw = try await command(0x1007, [0xFFFF_FFFF, 0x3801, 0])
        let count = Int(try raw.uint(0, bytes: 4))
        return try (0..<count).map { UInt32(try raw.uint(4 + $0 * 4, bytes: 4)) }.reversed()
    }

    func info(_ handle: UInt32) async throws -> PhotoInfo {
        let raw = try await command(0x1008, [handle])
        let size = Int(try raw.uint(8, bytes: 4))
        let characters = Int(try raw.uint(52, bytes: 1))
        let text = raw.dropFirst(53).prefix(characters * 2)
        var name = String(data: Data(text), encoding: .utf16LittleEndian) ?? ""
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        // The name comes from the network, so never let it carry a path.
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).last ?? ""
        if name.isEmpty || name == ".." { name = String(format: "IMG_%08X.JPG", handle) }
        return PhotoInfo(name: name, size: size)
    }

    func thumbnail(_ handle: UInt32) async throws -> Data {
        try await command(0x100A, [handle])
    }

    func photo(_ handle: UInt32) async throws -> Data {
        try await command(0x1009, [handle])
    }

    /// Fetches a photo 256 KB at a time, for when the camera cannot send it in one go.
    func photoInPieces(_ handle: UInt32, size: Int,
                       report: @Sendable (Int) -> Void) async throws -> Data {
        var data = Data()
        var failures = 0
        while data.count < size {
            try Task.checkCancellation()
            let wanted = min(size - data.count, 256 * 1024)
            do {
                let piece = try await command(0x101B, [handle, UInt32(data.count), UInt32(wanted)])
                guard !piece.isEmpty else { throw LinkError(message: "The camera sent an empty piece.") }
                data.append(piece)
                report(data.count)
                failures = 0
            } catch let error as CameraError where error.code == 0x2007 && failures < 3 {
                failures += 1
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return data
    }

    func close() {
        commands.close()
        events.close()
    }
}

struct PhotoInfo: Sendable {
    let name: String
    let size: Int
    var key: String { "\(name)|\(size)" }
}
