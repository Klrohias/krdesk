import CryptoKit
import Foundation
import KRDeskCore
import os

@main
struct P2PProbe {
    static func main() async throws {
        let hostSocket = try P2PSocket(loopback: true)
        let viewerSocket = try P2PSocket(loopback: true)
        let hostCandidate = UDPCandidate(host: "127.0.0.1", port: hostSocket.port)
        let viewerCandidate = UDPCandidate(host: "127.0.0.1", port: viewerSocket.port)
        let checks = P2PChecks(id: UUID(), offer: "viewer", answer: "host")
        let identity = try DeviceIdentity.make(P256.Signing.PrivateKey())
        let lease = OSAllocatedUnfairLock(initialState: QUICListenerSlot())
        let active = OSAllocatedUnfairLock(initialState: (nil as (any SessionConnection)?))
        let listener = try QUICListener(port: 0, identity: identity, bindHost: "127.0.0.1",
                                        maximumUDPPayload: P2PBridge.maximumUDPPayload, accepted: { link in
            active.withLock { $0 = link }
            link.control = { [weak link] message in
                guard message.type == .ping, let clock = try? message.decode(Wire.Clock.self) else { return }
                link?.send(.pong, clock)
                link?.sendAudio(Wire.AudioPacket(sequence: 19, pts: 100, payload: Data([1, 2])))
                link?.sendRecovery(.init(ref: .init(generation: 1, sequence: 7), pts: 100, keyframe: true,
                                         payload: Data(repeating: 0xab, count: 180_000)))
            }
            link.start()
        }, state: { update in
            lease.withLock { slot in
                if case .ready = update { slot.ready = true }
                if case .failed(let error) = update { slot.error = error }
            }
        })
        defer { listener.stop(); active.withLock { $0?.stop() } }
        try await wait("QUIC listener") {
            try lease.withLock { slot in
                if let error = slot.error { throw error }
                return slot.ready
            }
        }
        guard let port = listener.port, port > 0 else { throw P2PFailure("Missing loopback QUIC port") }
        async let hostPath = checks.probe(hostSocket, candidates: [viewerCandidate], host: true, allowLoopback: true)
        async let viewerPath = checks.probe(viewerSocket, candidates: [hostCandidate], host: false, allowLoopback: true)
        let hostBridge = try await P2PBridge(socket: hostSocket, remote: hostPath, hostPort: port, checks: checks)
        let viewerBridge = try await P2PBridge(socket: viewerSocket, remote: viewerPath, hostPort: nil, checks: checks)
        defer { hostBridge.stop(); viewerBridge.stop() }
        let seen = OSAllocatedUnfairLock(initialState: Set<String>())
        let link = try QUICLink(host: "127.0.0.1", port: viewerBridge.port, pin: identity.pin,
                                maximumUDPPayload: P2PBridge.maximumUDPPayload)
        defer { link.stop() }
        link.ready = { [weak link] in
            guard let link, link.controlStreamID == 0 else { return }
            link.send(.ping, Wire.Clock(17))
        }
        link.control = { message in
            if message.type == .pong { seen.withLock { _ = $0.insert("control") } }
        }
        link.audio = { packet, _ in
            if packet.sequence == 19 { seen.withLock { _ = $0.insert("datagram") } }
        }
        link.recovery = { frame in
            if frame.payload == Data(repeating: 0xab, count: 180_000) { seen.withLock { _ = $0.insert("recovery") } }
        }
        link.start()
        do {
            try await wait("control, DATAGRAM, and recovery") { seen.withLock { $0.count == 3 } }
        } catch {
            throw P2PFailure("Host accepted: \(active.withLock { $0 != nil }), received: \(seen.withLock { $0.sorted() })")
        }
        print("P2P UDP nomination and loopback QUIC bridge passed for control, DATAGRAM, and recovery.")
    }

    private static func wait(_ phase: String, _ ready: @Sendable () throws -> Bool) async throws {
        for _ in 0..<160 {
            if try ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw P2PFailure("Timed out waiting for \(phase)")
    }

    private struct QUICListenerSlot: Sendable {
        var ready = false
        var error: Error?
    }
}
