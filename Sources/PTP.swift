import Foundation
import Darwin

/// The connection is unusable; reconnecting may help.
struct LinkError: LocalizedError {
    let message: String
    var whileConnecting = false  // reconnecting was already tried, so do not try again
    var errorDescription: String? { message }
}

/// The camera answered, but refused the command.
struct CameraError: LocalizedError {
    let step: String
    let code: UInt16
    var errorDescription: String? {
        String(format: "%@: the camera returned error 0x%04X.", step, code)
    }
}

extension Data {
    func uint(_ offset: Int, bytes: Int) throws -> UInt64 {
        guard offset >= 0, offset + bytes <= count else {
            throw LinkError(message: "the camera sent a short reply.")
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
/// A plain socket rather than NWConnection, so that the receive buffer can be kept small and every
/// packet acknowledged at once. The camera's network stack is weak: it sends little at a time.
final class Channel: @unchecked Sendable {
    private let camera: CameraAddress
    private let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    private let reader = DispatchQueue(label: "p600.read")
    private let writer = DispatchQueue(label: "p600.write")  // separate, as reads block

    init(_ camera: CameraAddress) {
        self.camera = camera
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
            set(IPPROTO_TCP, TCP_SENDMOREACKS, 1)
            set(IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, 10)
            // The camera has no internet, so keep iOS from preferring mobile data or a VPN.
            set(IPPROTO_IP, IP_BOUND_IF, Int32(camera.interface))

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(15740).bigEndian
            address.sin_addr.s_addr = inet_addr(camera.host)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { throw failure("no answer") }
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
                guard n > 0 else { throw failure("could not send") }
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
            if n == 0 { throw LinkError(message: "the camera closed the connection after \(done) of \(count) bytes.") }
            if n < 0 {
                if errno == EINTR { continue }
                throw failure("the camera stopped sending after \(done) of \(count) bytes")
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
    func receive(timeout: Int? = 30,
                 progress: ((Int) -> Void)? = nil) async throws -> (type: UInt32, body: Data) {
        try await perform(on: reader) { [self] in
            var limit = timeval(tv_sec: timeout ?? 0, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit,
                       socklen_t(MemoryLayout<timeval>.size))
            let header = try read(8)
            let length = Int(try header.uint(0, bytes: 4))
            let type = UInt32(try header.uint(4, bytes: 4))
            guard length >= 8, length < 200_000_000 else {
                throw LinkError(message: "the camera sent a malformed packet.")
            }
            return (type, try read(length - 8, progress: progress))
        }
    }

    func close() {
        shutdown(descriptor, SHUT_RDWR)  // wakes a blocked read
    }
}

/// Where the camera is, and which of the phone's network interfaces leads there.
struct CameraAddress {
    let host: String
    let interface: UInt32

    /// The known camera addresses that are on a network the phone has joined.
    static func find() throws -> [CameraAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        getifaddrs(&list)
        defer { freeifaddrs(list) }
        var found: [CameraAddress] = []
        var wifi = "none"
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let item = entry?.pointee, let address = item.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: item.ifa_name)
            if name.hasPrefix("pdp_ip") { continue }  // mobile data
            let own = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                String(cString: inet_ntoa($0.pointee.sin_addr))
            }
            if name == "en0" { wifi = own }
            for host in ["192.168.1.1", "192.168.0.1"]
            where own != host && own.hasPrefix(host.dropLast()) {
                found.append(CameraAddress(host: host, interface: if_nametoindex(name)))
            }
        }
        if found.isEmpty {
            throw LinkError(message: "This phone is not on the camera's Wi-Fi "
                            + "(its Wi-Fi address: \(wifi)).", whileConnecting: true)
        }
        return found
    }
}

/// A PTP/IP session. Not safe for concurrent use; CameraClient takes care of that.
final class PTPSession {
    private let commands: Channel
    private let events: Channel
    private var transaction: UInt32 = 0
    private var opened: Date?

    private init(_ camera: CameraAddress) {
        commands = Channel(camera)
        events = Channel(camera)
    }

    static func connect(_ camera: CameraAddress) async throws -> PTPSession {
        let session = PTPSession(camera)
        do {
            try await session.handshake()
        } catch {
            session.abandon()
            throw error
        }
        return session
    }

    /// Runs one step, putting its name in front of any error.
    private func step<T>(_ name: String, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as LinkError {
            throw LinkError(message: "\(name): \(error.message)")
        }
    }

    private func handshake() async throws {
        try await step("Opening the command channel") { try await commands.open() }
        let ack = try await step("Greeting the camera") {
            var hello = Data((1...16).map { UInt8($0) })
            hello.append("Nikone".data(using: .utf16LittleEndian)!)
            hello.append(contentsOf: [0, 0])
            hello.append32(0x0001_0000)
            try await commands.send(type: 1, payload: hello)
            let ack = try await commands.receive(timeout: 10)
            guard ack.type == 2, ack.body.count >= 4 else {
                throw LinkError(message: "the camera refused (packet type \(ack.type)).")
            }
            return ack
        }
        try await step("Opening the event channel") {
            try await events.open()
            try await events.send(type: 3, payload: ack.body.prefix(4))
            let reply = try await events.receive(timeout: 10)
            guard reply.type == 4 else {
                throw LinkError(message: "the camera refused (packet type \(reply.type)).")
            }
        }
        // Answer the camera's "are you still there?" probes until the channel closes.
        let channel = events
        Task.detached {
            while let packet = try? await channel.receive(timeout: nil) {
                if packet.type == 13 { try? await channel.send(type: 14) }
            }
        }
        _ = try await command("Opening the session", 0x1002, [1], timeout: 10)
        opened = Date()
    }

    private func command(_ name: String, _ opcode: UInt16, _ parameters: [UInt32] = [],
                         timeout: Int = 30,
                         report: (@Sendable (Int) -> Void)? = nil) async throws -> Data {
        try await step(name) {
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
                let progress = report.map { report in
                    { (count: Int) in report(before + max(count - 4, 0)) }
                }
                let (type, body) = try await commands.receive(timeout: timeout, progress: progress)
                switch type {
                case 9:
                    expected = try body.uint(4, bytes: 8)
                case 10, 12:
                    data.append(body.dropFirst(4))
                case 13:
                    try await commands.send(type: 14)
                case 7:
                    let code = UInt16(try body.uint(0, bytes: 2))
                    guard code == 0x2001 else { throw CameraError(step: name, code: code) }
                    if let expected, expected != 0xFFFF_FFFF, expected != UInt64.max,
                       expected != UInt64(data.count) {
                        throw LinkError(message: "got \(data.count) of \(expected) bytes.")
                    }
                    return data
                default:
                    break
                }
            }
        }
    }

    /// Handles of all JPEG photos, newest first.
    func jpegHandles() async throws -> [UInt32] {
        let raw = try await command("Listing the photos", 0x1007, [0xFFFF_FFFF, 0x3801, 0])
        let count = Int(try raw.uint(0, bytes: 4))
        return try (0..<count).map { UInt32(try raw.uint(4 + $0 * 4, bytes: 4)) }.reversed()
    }

    func info(_ handle: UInt32) async throws -> PhotoInfo {
        let raw = try await command("Reading photo details", 0x1008, [handle])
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
        try await command("Loading a thumbnail", 0x100A, [handle])
    }

    /// The whole photo in one go.
    func photo(_ handle: UInt32, report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        try await command("Fetching the photo", 0x1009, [handle], timeout: 15, report: report)
    }

    /// Part of a photo.
    func piece(_ handle: UInt32, offset: Int, count: Int,
               report: @escaping @Sendable (Int) -> Void) async throws -> Data {
        let name = "Fetching the photo from \(offset / 1024) KB"
        let data = try await command(name, 0x101B, [handle, UInt32(offset), UInt32(count)],
                                     timeout: 15, report: report)
        guard !data.isEmpty, data.count <= count else {
            throw LinkError(message: "\(name): asked for \(count) bytes, got \(data.count).")
        }
        return data
    }

    /// Says goodbye, so that the camera is ready for the next connection.
    func close() async {
        if let opened {
            // Nikon cameras can ignore the next connection if a session ends within a second.
            let wait = 1 - Date().timeIntervalSince(opened)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            _ = try? await command("Closing the session", 0x1003, timeout: 3)
        }
        abandon()
    }

    /// Drops a broken connection without trying to talk over it.
    func abandon() {
        commands.close()
        events.close()
    }
}

struct PhotoInfo: Sendable {
    let name: String
    let size: Int
    var key: String { "\(name)|\(size)" }
}
