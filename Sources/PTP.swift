import Foundation
import Darwin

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
///
/// A plain socket rather than NWConnection, so the receive buffer can be kept small. The camera's
/// Wi-Fi stack is weak, and iOS otherwise invites it to send large bursts.
final class Channel: @unchecked Sendable {
    private let host: String
    private let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    private let reader = DispatchQueue(label: "p600.read")
    private let writer = DispatchQueue(label: "p600.write")  // separate, as reads block

    init(host: String) {
        self.host = host
    }

    deinit {
        Darwin.close(descriptor)
    }

    private func set(_ level: Int32, _ option: Int32, _ value: Int32) {
        var value = value
        setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    private func failure(_ what: String) -> LinkError {
        let reason = errno == EAGAIN ? "timed out" : String(cString: strerror(errno))
        return LinkError(message: "\(what): \(reason).")
    }

    private func perform<T>(on queue: DispatchQueue,
                            _ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result { try work() }) }
        }
    }

    func open() async throws {
        try await perform(on: writer) { [self] in
            set(SOL_SOCKET, SO_RCVBUF, 64 * 1024)  // must be set before connecting
            set(SOL_SOCKET, SO_NOSIGPIPE, 1)
            set(IPPROTO_TCP, TCP_NODELAY, 1)
            set(IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, 8)
            // The camera's Wi-Fi has no internet, so keep iOS from using mobile data.
            let wifi = if_nametoindex("en0")
            if wifi != 0 { set(IPPROTO_IP, IP_BOUND_IF, Int32(wifi)) }

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(15740).bigEndian
            address.sin_addr.s_addr = inet_addr(host)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { throw failure("Could not reach the camera") }
        }
    }

    func send(type: UInt32, payload: Data = Data()) async throws {
        var packet = Data()
        packet.append32(UInt32(8 + payload.count))
        packet.append32(type)
        packet.append(payload)
        let bytes = [UInt8](packet)
        try await perform(on: writer) { [self] in
            var sent = 0
            while sent < bytes.count {
                let n = bytes.withUnsafeBytes {
                    Darwin.send(descriptor, $0.baseAddress! + sent, bytes.count - sent, 0)
                }
                guard n > 0 else { throw failure("Could not send to the camera") }
                sent += n
            }
        }
    }

    /// Blocking read of exactly `count` bytes. `progress` is called about every 64 KB.
    private func read(_ count: Int, progress: ((Int) -> Void)? = nil) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        var reported = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes {
                recv(descriptor, $0.baseAddress! + done, min(count - done, 65536), 0)
            }
            if n == 0 { throw LinkError(message: "The camera closed the connection.") }
            if n < 0 {
                if errno == EINTR { continue }
                throw failure("The camera stopped sending after \(done / 1000) of \(count / 1000) KB")
            }
            done += n
            if done - reported >= 65536 || done == count {
                reported = done
                progress?(done)
            }
        }
        return Data(buffer)
    }

    /// A nil timeout waits forever.
    func receive(timeout: Int? = 15,
                 progress: ((Int) -> Void)? = nil) async throws -> (type: UInt32, body: Data) {
        try await perform(on: reader) { [self] in
            var limit = timeval(tv_sec: timeout ?? 0, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit,
                       socklen_t(MemoryLayout<timeval>.size))
            let header = try read(8)
            let length = Int(try header.uint(0, bytes: 4))
            let type = UInt32(try header.uint(4, bytes: 4))
            guard length >= 8, length < 200_000_000 else {
                throw LinkError(message: "The camera sent a malformed packet.")
            }
            return (type, try read(length - 8, progress: progress))
        }
    }

    func close() {
        shutdown(descriptor, SHUT_RDWR)  // wakes a blocked read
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

    private func command(_ opcode: UInt16, _ parameters: [UInt32] = [],
                         report: (@Sendable (Int) -> Void)? = nil) async throws -> Data {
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
            let before = data.count
            // While a data packet arrives, count its bytes (less its 4-byte transaction ID).
            let (type, body) = try await commands.receive(progress: report.map { report in
                { report(before + max($0 - 4, 0)) }
            })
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

    func photo(_ handle: UInt32, report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        try await command(0x1009, [handle], report: report)
    }

    /// Fetches a photo 256 KB at a time, for when the camera cannot send it in one go.
    func photoInPieces(_ handle: UInt32, size: Int,
                       report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        var data = Data()
        var failures = 0
        while data.count < size {
            try Task.checkCancellation()
            let wanted = min(size - data.count, 256 * 1024)
            do {
                let offset = data.count
                let piece = try await command(0x101B, [handle, UInt32(offset), UInt32(wanted)],
                                              report: { report(offset + $0) })
                guard !piece.isEmpty else { throw LinkError(message: "The camera sent an empty piece.") }
                data.append(piece)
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
