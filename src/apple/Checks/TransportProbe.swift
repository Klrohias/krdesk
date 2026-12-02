import CryptoKit
import Foundation
import KRDeskCore
import Network
import os

@main
struct TransportProbe {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("Transport smoke test failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        let receiver = Probe()
        let load = CommandLine.arguments.contains("--load")
        let identity = try DeviceIdentity.make(P256.Signing.PrivateKey())
        let port = UInt16.random(in: 49_152...65_535)
        let connections = OSAllocatedUnfairLock(initialState: [UUID: any SessionConnection]())
        let listener = try QUICListener(port: port, identity: identity, bindHost: "127.0.0.1", accepted: { link in
            let id = UUID()
            connections.withLock { $0[id] = link }
            link.ready = { [weak link] in if let link { receiver.hold(link) } }
            link.closed = { [weak link] error in
                if let error, let link, receiver.host() === link { receiver.fail(error) }
                connections.withLock { $0[id] = nil }
            }
            link.control = { [weak link] record in
                switch record.type {
                case .hello:
                    guard (try? record.decode(Wire.Hello.self).requestedSettings()) == .initial else { return }
                    link?.send(.welcome, Wire.Welcome(codec: .h264, desktop: .available, features: []))
                    return
                case .authenticate:
                    guard (try? record.decode(Wire.Authentication.self).code) == "probe" else { return }
                    link?.send(.authResult, Wire.Reply(.accepted, settings: .initial))
                    return
                case .close:
                    link?.stop()
                    return
                default: break
                }
                guard record.type == .ping, let clock = try? record.decode(Wire.Clock.self) else { return }
                if clock.sequence == 17, link?.admissionSource == "unknown" {
                    receiver.fail(QUICError.channel)
                    return
                }
                link?.send(.pong, clock)
                guard clock.sequence == 17 || (200..<224).contains(clock.sequence) else { return }
                if clock.sequence == 17 {
                    link?.sendAudio(Wire.AudioPacket(sequence: 19, pts: 100, payload: Data([1, 2])))
                }
                let frame = Wire.VideoFrame(ref: .init(generation: 1, sequence: clock.sequence), pts: 100, keyframe: true,
                                            payload: Data(repeating: 0xab, count: 180_000))
                link?.sendRecovery(frame)
            }
            link.pointer = { pointer, _ in
                if pointer.x == 8 { receiver.mark("client datagram") }
            }
            link.start()
        }, state: { state in
            if case .ready = state {
                receiver.listening.signal()
            } else if case .failed(let error) = state {
                receiver.fail(error)
                receiver.listening.signal()
            }
        })
        guard receiver.listening.wait(timeout: .now() + 4) == .success else { throw QUICError.timeout }
        try receiver.check()
        let discovered = try discoverFingerprint(port: port)
        guard discovered == identity.pin, DevicePin(storageValue: discovered.storageValue) == discovered,
              receiver.host() == nil else { throw QUICError.identity }
        print("Verified certificate fingerprint discovery without establishing a control session.")
        let link = try QUICLink(host: "127.0.0.1", port: port, pin: discovered)
        link.ready = { [weak link] in
            guard let link, link.controlStreamID == 0 else {
                receiver.fail(QUICError.channel)
                return
            }
            link.send(.ping, Wire.Clock(17))
        }
        link.closed = { if let error = $0 { receiver.fail(error) } }
        link.control = { [weak link] record in
            guard record.type == .pong, let clock = try? record.decode(Wire.Clock.self) else { return }
            if clock.sequence == 17 {
                receiver.mark("control")
                link?.sendPointer(.init(sequence: 1, x: 8, y: 9))
            }
            else { receiver.pong(clock.sequence) }
        }
        link.audio = { audio, _ in
            if audio.sequence == 19 { receiver.mark("server datagram") }
        }
        if load { link.video = { fragment, _, _ in receiver.fragment(fragment) } }
        link.recovery = { frame in
            if frame.keyframe, frame.payload == Data(repeating: 0xab, count: 180_000) { receiver.mark("recovery") }
        }
        link.start()
        let result = receiver.done.wait(timeout: .now() + 8)
        try receiver.check()
        guard result == .success else {
            print("Received: \(receiver.snapshot())")
            throw QUICError.timeout
        }
        print("Verified QUIC TLS pin, control stream 0, bidirectional DATAGRAM and 180 KB recovery stream.")
        if load {
            try runLoad(receiver: receiver, viewer: link)
        }
        try checkRecoveryCredit(link)
        let closed = DispatchSemaphore(value: 0)
        link.queue.async { link.closed = { _ in closed.signal() } }
        link.stop()
        guard closed.wait(timeout: .now() + 2) == .success else { throw QUICError.timeout }
        try checkWrongPin(port: port)
        try checkReconnect(port: port, pin: discovered)
        listener.stop()
    }

    private static func checkRecoveryCredit(_ link: QUICLink) throws {
        let received = DispatchSemaphore(value: 0)
        let sequence = OSAllocatedUnfairLock(initialState: UInt32(0))
        link.queue.async {
            link.recovery = { frame in
                sequence.withLock { $0 = frame.ref.sequence }
                received.signal()
            }
        }
        for expected: UInt32 in 200..<224 {
            link.send(.ping, Wire.Clock(expected))
            guard received.wait(timeout: .now() + 2) == .success, sequence.withLock({ $0 }) == expected else {
                throw QUICError.channel
            }
        }
        print("Verified 24 consecutive recovery streams beyond the initial QUIC stream limit.")
    }

    private static func checkReconnect(port: UInt16, pin: DevicePin) throws {
        for index in 0..<12 {
            let connection = try QUICLink(host: "127.0.0.1", port: port, pin: pin)
            let sequence = UInt32(100 + index)
            let reply = DispatchSemaphore(value: 0)
            let closed = DispatchSemaphore(value: 0)
            let didReply = OSAllocatedUnfairLock(initialState: false)
            connection.ready = { [weak connection] in
                guard let connection, connection.controlStreamID == 0 else { reply.signal(); return }
                connection.send(.hello, Wire.Hello(codecs: [.h264], settings: .initial, features: []))
            }
            connection.control = { [weak connection] record in
                switch record.type {
                case .welcome:
                    guard (try? record.decode(Wire.Welcome.self).codec) == .h264 else { return }
                    connection?.send(.authenticate, Wire.Authentication(code: "probe"))
                case .authResult:
                    guard (try? record.decode(Wire.Reply.self).result) == .accepted else { return }
                    connection?.send(.ping, Wire.Clock(sequence))
                case .pong:
                    guard (try? record.decode(Wire.Clock.self).sequence) == sequence else { return }
                    didReply.withLock { $0 = true }
                    reply.signal()
                default: break
                }
            }
            connection.closed = { _ in closed.signal(); reply.signal() }
            connection.start()
            defer { connection.stop() }
            guard reply.wait(timeout: .now() + 5) == .success, didReply.withLock({ $0 }) else { throw QUICError.channel }
            connection.send(.close, Wire.Empty())
            connection.stop(gracefully: true)
            guard closed.wait(timeout: .now() + 2) == .success else { throw QUICError.timeout }
        }
        print("Verified 12 sequential reconnects on the same listener with stream 0, Hello/Welcome, authentication and Ping/Pong.")
    }

    private static func discoverFingerprint(port: UInt16) throws -> DevicePin {
        let probe = try DirectQUICConnections().probe(host: "127.0.0.1", port: port)
        let result = OSAllocatedUnfairLock<Result<DevicePin, Error>?>(initialState: nil)
        let completed = DispatchSemaphore(value: 0)
        probe.start { value in
            result.withLock { $0 = value }
            completed.signal()
        }
        defer { probe.cancel() }
        guard completed.wait(timeout: .now() + 12) == .success, let outcome = result.withLock({ $0 }) else {
            throw QUICError.timeout
        }
        return try outcome.get()
    }

    private static func checkWrongPin(port: UInt16) throws {
        let wrongPin = DevicePin(publicKey: P256.Signing.PrivateKey().publicKey)
        let verdict = Probe()
        let link = try QUICLink(host: "127.0.0.1", port: port, pin: wrongPin)
        link.ready = { verdict.fail(QUICError.channel) }
        link.closed = { error in verdict.fail(error ?? QUICError.disconnected) }
        link.start()
        defer { link.stop() }
        guard verdict.done.wait(timeout: .now() + 12) == .success else { throw QUICError.timeout }
        do { try verdict.check() }
        catch QUICError.deviceChanged {
            print("Verified that a different device pin fails before the control channel opens.")
            return
        }
        throw QUICError.channel
    }

    private static func runLoad(receiver: Probe, viewer: QUICLink) throws {
        guard let host = receiver.host() else { throw QUICError.channel }
        let start = uptimeMicroseconds()
        let count = 120
        let frameSize = 50_000_000 / 8 / count
        var scheduled = 0
        for index in 0..<count {
            let deadline = start + UInt64(index) * 1_000_000 / UInt64(count)
            let now = uptimeMicroseconds()
            if deadline > now { Thread.sleep(forTimeInterval: Double(deadline - now) / 1_000_000) }
            if index.isMultiple(of: 20) {
                let sequence = UInt32(index + 50)
                receiver.sentPing(sequence)
                viewer.send(.ping, Wire.Clock(sequence))
            }
            let frame = Wire.VideoFrame(ref: .init(generation: 2, sequence: UInt32(index)),
                                        pts: UInt64(index) * 1_000_000 / 120, keyframe: false,
                                        payload: Data(repeating: UInt8(index), count: frameSize))
            if host.sendVideo(frame, fec: true, rejected: {}) { scheduled += 1 }
        }
        _ = receiver.loaded.wait(timeout: .now() + .seconds(2))
        let result = receiver.loadResult()
        print("120 fps / 50 Mbps loopback: \(result.frames)/120 frames reconstructed, \(scheduled)/120 queued, \(result.pings.count)/6 control replies.")
        if let slowest = result.pings.max() { print("Slowest control reply during load: \(slowest / 1000) ms.") }
        guard result.frames >= 114, result.pings.count == 6 else { throw QUICError.backpressure }
    }

}

private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    let listening = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    let loaded = DispatchSemaphore(value: 0)
    private var reassembly = Wire.Reassembler()
    private var frames = 0
    private var pingTimes: [UInt32: UInt64] = [:]
    private var pingRTTs: [UInt64] = []
    private var received: Set<String> = []
    private var failure: Error?
    private var link: (any SessionConnection)?

    init() { reassembly.reset(generation: 2) }

    func host() -> (any SessionConnection)? { lock.withLock { link } }
    func sentPing(_ sequence: UInt32) { lock.withLock { pingTimes[sequence] = uptimeMicroseconds() } }
    func pong(_ sequence: UInt32) {
        lock.withLock {
            if let sent = pingTimes.removeValue(forKey: sequence) { pingRTTs.append(uptimeMicroseconds() - sent) }
        }
    }
    func fragment(_ fragment: Wire.Fragment) {
        lock.withLock {
            guard let frame = try? reassembly.receive(fragment, now: uptimeMicroseconds()),
                  frame.ref.sequence < 120, frame.payload == Data(repeating: UInt8(frame.ref.sequence), count: 50_000_000 / 8 / 120) else { return }
            frames += 1
            if frames == 120 { loaded.signal() }
        }
    }
    func loadResult() -> (frames: Int, pings: [UInt64]) { lock.withLock { (frames, pingRTTs) } }

    func hold(_ link: any SessionConnection) { lock.withLock { self.link = link } }
    func snapshot() -> Set<String> { lock.withLock { received } }
    func check() throws {
        if let error = lock.withLock({ failure }) { throw error }
    }
    func mark(_ value: String) {
        lock.withLock {
            received.insert(value)
            if received.count == 4 { done.signal() }
        }
    }
    func fail(_ error: Error) {
        lock.withLock {
            failure = error
            done.signal()
        }
    }
}
