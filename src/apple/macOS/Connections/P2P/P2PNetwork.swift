import CryptoKit
import Darwin
import Foundation

struct P2PFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct UDPCandidate: Codable, Hashable, Sendable {
    let host: String
    let port: UInt16

    var address: sockaddr_in? {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        result.sin_port = port.bigEndian
        guard port != 0, inet_pton(AF_INET, host, &result.sin_addr) == 1 else { return nil }
        return result
    }

    init(host: String, port: UInt16) { self.host = host; self.port = port }

    init(_ address: sockaddr_in) {
        var ip = address.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        _ = inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count))
        host = String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
        port = UInt16(bigEndian: address.sin_port)
    }

    var usable: Bool {
        guard let address else { return false }
        let ip = UInt32(bigEndian: address.sin_addr.s_addr)
        return ip >> 24 != 0 && ip >> 24 < 224 && ip >> 16 != 0xa9fe
    }

    var loopback: Bool { host.hasPrefix("127.") || host == "localhost" }
}

struct P2PDescription: Codable, Sendable {
    let password: String
    let candidates: [UDPCandidate]
    let pin: String?
}

// Own the FD for the full lifetime of the NAT mapping. Dispatch readers never block in recvfrom.
final class P2PSocket: @unchecked Sendable {
    private let fd: Int32
    let port: UInt16

    init(loopback: Bool = false) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = UDPCandidate(host: loopback ? "127.0.0.1" : "0.0.0.0", port: 1).address!
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(fd) }

    func source(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { [self] in _ = fd }
        source.resume()
        return source
    }

    func send(_ bytes: Data, to destination: UDPCandidate) {
        guard var address = destination.address else { return }
        bytes.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func read() -> (Data, UDPCandidate)? {
        var bytes = Data(count: 2048)
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = bytes.withUnsafeMutableBytes { buffer in
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, buffer.baseAddress, buffer.count, 0, $0, &length) }
            }
        }
        guard count > 0 else { return nil }
        bytes.count = count
        return (bytes, UDPCandidate(address))
    }

    func gather(stun: [String], allowLoopback: Bool) async throws -> [UDPCandidate] {
        var result = localAddresses(allowLoopback: allowLoopback)
        for url in stun.prefix(2) {
            try Task.checkCancellation()
            if let mapped = try await mappedAddress(url), mapped.usable, !result.contains(mapped) { result.insert(mapped, at: 0) }
        }
        guard !result.isEmpty else { throw P2PFailure("找不到可用于直连的 IPv4 地址。") }
        return Array(result.prefix(16))
    }

    private func localAddresses(allowLoopback: Bool) -> [UDPCandidate] {
        var result: [UDPCandidate] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var next: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let item = next?.pointee {
            next = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0, let address = item.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            ip.sin_port = port.bigEndian
            let candidate = UDPCandidate(ip)
            if candidate.usable, allowLoopback || !candidate.loopback, !result.contains(candidate) { result.append(candidate) }
        }
        return result
    }

    private func mappedAddress(_ stun: String) async throws -> UDPCandidate? {
        guard stun.hasPrefix("stun:"), let url = URLComponents(string: "udp://" + stun.dropFirst(5)),
              let host = url.host, let port = UInt16(exactly: url.port ?? 3478) else { return nil }
        let candidate = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_DGRAM
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, String(port), &hints, &result) == 0, let result else {
                    continuation.resume(returning: nil as UDPCandidate?)
                    return
                }
                defer { freeaddrinfo(result) }
                let address = result.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                continuation.resume(returning: UDPCandidate(address))
            }
        }
        guard let candidate else { return nil }
        let transaction = (0..<12).map { _ in UInt8.random(in: 0...255) }
        let request = Data([0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42] + transaction)
        for _ in 0..<3 {
            send(request, to: candidate)
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(30))
                for _ in 0..<16 {
                    guard let (packet, sender) = read() else { break }
                    if sender == candidate, let mapping = stunMapping(packet, transaction: transaction) { return mapping }
                }
            }
        }
        return nil
    }

    private func stunMapping(_ data: Data, transaction: [UInt8]) -> UDPCandidate? {
        let bytes = Array(data)
        guard bytes.count >= 20, bytes[0...1].elementsEqual([1, 1]), bytes[4...7].elementsEqual([0x21, 0x12, 0xa4, 0x42]),
              bytes[8..<20].elementsEqual(transaction) else { return nil }
        let expected = 20 + Int(bytes[2]) * 256 + Int(bytes[3])
        guard expected == bytes.count else { return nil }
        var offset = 20
        while offset + 4 <= expected {
            let size = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            let start = offset + 4
            guard start + size <= expected else { return nil }
            if bytes[offset...offset + 1].elementsEqual([0, 0x20]), size == 8, bytes[start + 1] == 1 {
                let port = (UInt16(bytes[start + 2]) << 8 | UInt16(bytes[start + 3])) ^ 0x2112
                let host = zip(bytes[start + 4..<start + 8], [UInt8(0x21), 0x12, 0xa4, 0x42]).map { String($0 ^ $1) }.joined(separator: ".")
                return UDPCandidate(host: host, port: port)
            }
            offset = start + (size + 3) / 4 * 4
        }
        return nil
    }
}

struct P2PChecks: Sendable {
    private static let magic = Data("KRP1".utf8)
    private let key: SymmetricKey
    private let invitation: String

    init(id: UUID, offer: String, answer: String) {
        invitation = id.uuidString.lowercased()
        key = SymmetricKey(data: SHA256.hash(data: Data("\(offer):\(answer)".utf8)))
    }

    var authorization: String { Data(tag(4)).base64EncodedString() }
    func packet(_ kind: UInt8) -> Data { Self.magic + Data([kind]) + Data(tag(kind)) }

    func valid(_ packet: Data, kind: UInt8) -> Bool {
        guard packet.count == 37, packet.starts(with: Self.magic), packet[packet.startIndex + 4] == kind else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(packet.suffix(32), authenticating: input(kind), using: key)
    }

    func probe(_ socket: P2PSocket, candidates: [UDPCandidate], host: Bool, allowLoopback: Bool) async throws -> UDPCandidate {
        let candidates = candidates.filter { $0.usable && (allowLoopback || !$0.loopback) }
        guard !candidates.isEmpty else { throw P2PFailure("远程设备没有可用的 IPv4 候选地址。") }
        var selected: UDPCandidate?
        for _ in 0..<100 {
            if let selected { socket.send(packet(2), to: selected) }
            else { for candidate in candidates { socket.send(packet(host ? 1 : 0), to: candidate) } }
            try await Task.sleep(for: .milliseconds(100))
            for _ in 0..<64 {
                guard let (data, sender) = socket.read() else { break }
                guard sender.usable, allowLoopback || !sender.loopback else { continue }
                if host {
                    if valid(data, kind: 0) { socket.send(packet(1), to: sender) }
                    if valid(data, kind: 2) {
                        socket.send(packet(3), to: sender)
                        return sender
                    }
                } else if selected == nil, valid(data, kind: 1) {
                    selected = sender
                    socket.send(packet(2), to: sender)
                } else if sender == selected, valid(data, kind: 3) { return sender }
            }
        }
        throw P2PFailure("P2P 打洞超时，当前网络可能无法建立 UDP 直连。")
    }

    static func isCheck(_ data: Data) -> Bool { data.starts(with: magic) }
    private func input(_ kind: UInt8) -> Data { Data(invitation.utf8) + Data([kind]) }
    private func tag(_ kind: UInt8) -> HMAC<SHA256>.MAC { HMAC<SHA256>.authenticationCode(for: input(kind), using: key) }
}
