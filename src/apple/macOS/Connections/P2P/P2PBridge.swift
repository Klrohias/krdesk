import Foundation

// Keep QUIC end-to-end while Network.framework binds its own loopback socket.
final class P2PBridge: @unchecked Sendable {
    // The loopback interface has a higher MTU than the nominated network path.
    static let maximumUDPPayload = 1_200
    private let queue = DispatchQueue(label: "com.klrotech.krdesk.p2p-bridge", qos: .userInteractive)
    private let local: P2PSocket
    private let outer: P2PSocket
    private let remote: UDPCandidate
    private var endpoint: UDPCandidate?
    private var sources: [DispatchSourceRead] = []

    var port: UInt16 { local.port }

    init(socket: P2PSocket, remote: UDPCandidate, hostPort: UInt16?, checks: P2PChecks) throws {
        local = try P2PSocket(loopback: true)
        outer = socket
        self.remote = remote
        endpoint = hostPort.map { UDPCandidate(host: "127.0.0.1", port: $0) }
        queue.sync {
            sources = [local.source(queue: queue) { [weak self] in self?.forwardLocal() },
                       outer.source(queue: queue) { [weak self] in self?.forwardRemote(checks, host: hostPort != nil) }]
        }
    }

    func stop() { queue.async { [self] in sources.forEach { $0.cancel() }; sources = [] } }
    deinit { sources.forEach { $0.cancel() } }

    private func forwardLocal() {
        for _ in 0..<64 {
            guard let (data, sender) = local.read() else { return }
            guard sender.loopback, endpoint == nil || endpoint == sender else { continue }
            endpoint = sender
            outer.send(data, to: remote)
        }
    }

    private func forwardRemote(_ checks: P2PChecks, host: Bool) {
        for _ in 0..<64 {
            guard let (data, sender) = outer.read() else { return }
            guard sender == remote else { continue }
            if P2PChecks.isCheck(data) {
                if host, checks.valid(data, kind: 2) { outer.send(checks.packet(3), to: remote) }
            } else if let endpoint { local.send(data, to: endpoint) }
        }
    }
}
