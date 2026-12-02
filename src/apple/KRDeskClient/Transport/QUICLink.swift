import Foundation
import KRDeskCore
import Network
import Security
import os

/// Owns one QUIC association and coordinates its independently managed channels.
final class QUICLink: SessionConnection, @unchecked Sendable {
    private enum Lifecycle { case idle, connecting, ready, closed }
    private enum Channel: Hashable { case control, datagrams }
    private struct Channels: Sendable {
        var control: QUICControlStream?
        var datagrams: QUICDatagrams?
    }

    let queue: DispatchQueue
    private let group: NWConnectionGroup
    private let host: Bool
    private let pinRejected = OSAllocatedUnfairLock(initialState: false)
    private let channels = OSAllocatedUnfairLock(initialState: Channels())
    private var lifecycle = Lifecycle.idle
    private var tlsReady = false
    private var readyChannels: Set<Channel> = []
    private var unclassified: [ObjectIdentifier: NWConnection] = [:]
    private var recoveryChannel: QUICRecovery?
    private var lastReceive: UInt64 = 0

    var ready: (() -> Void)?
    var control: ((Wire.Control) -> Void)?
    var video: ((Wire.Fragment, Int, UInt64) -> Void)?
    var audio: ((Wire.AudioPacket, UInt64) -> Void)?
    var pointer: ((Wire.Pointer, UInt64) -> Void)?
    var recovery: ((Wire.VideoFrame) -> Void)?
    var closed: ((Error?) -> Void)?

    // Read on the connection queue.
    var admissionSource: String { channels.withLock { $0.control }?.peerAddress ?? "unknown" }
    var controlStreamID: UInt64? { channels.withLock { $0.control }?.streamID }

    init(serverGroup: NWConnectionGroup) {
        host = true
        group = serverGroup
        queue = DispatchQueue(label: "com.klrotech.krdesk.host-connection", qos: .userInteractive)
    }

    init(host: String, port: UInt16, pin: DevicePin) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw QUICError.channel }
        self.host = false
        let queue = DispatchQueue(label: "com.klrotech.krdesk.viewer-connection", qos: .userInteractive)
        self.queue = queue
        let options = quicOptions()
        // Creating the group in DATAGRAM mode leaves bidirectional stream 0 for control.
        options.isDatagram = true
        let pinRejected = pinRejected
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            let valid = DevicePin(trust: sec_trust_copy_ref(trust).takeRetainedValue()) == pin
            pinRejected.withLock { $0 = !valid }
            complete(valid)
        }, queue)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: options))
    }

    func start() {
        queue.async { [self] in
            guard lifecycle == .idle else { return }
            lifecycle = .connecting
            recoveryChannel = QUICRecovery(group: group, queue: queue, frame: { [weak self] in self?.recovery?($0) },
                                           activity: { [weak self] in self?.noteActivity() })
            group.newConnectionHandler = { [weak self] in self?.accept($0) }
            group.stateUpdateHandler = { [weak self] in self?.stateChanged($0) }
            if !host {
                group.setReceiveHandler(maximumMessageSize: Wire.maximumDatagramBytes, rejectOversizedMessages: true) {
                    [weak self] _, bytes, _ in
                    if let bytes { self?.deliverDatagram(bytes) }
                }
            }
            group.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in
                guard let self, self.lifecycle == .connecting else { return }
                self.finish(self.pinError ?? QUICError.setup(self.setupStage, nil))
            }
        }
    }

    func stop(after seconds: Double = 0) {
        queue.asyncAfter(deadline: .now() + seconds) { [self] in finish(nil) }
    }

    func send<T: Wire.ControlPayload>(_ type: Wire.Message, _ value: T) {
        do {
            let record = try Wire.control(type, value)
            if let stream = channels.withLock({ $0.control }) { stream.send(type, record: record) }
            else if type != .close { fail(QUICError.setup("控制流就绪", QUICError.channel)) }
        } catch { fail(QUICError.controlIO("编码", type, error)) }
    }

    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool {
        channels.withLock { $0.datagrams }?.sendVideo(frame, fec: fec, rejected: rejected) ?? false
    }

    func sendAudio(_ packet: Wire.AudioPacket) { channels.withLock { $0.datagrams }?.sendAudio(packet) }
    func sendPointer(_ point: Wire.Pointer) { channels.withLock { $0.datagrams }?.sendPointer(point) }
    func sendRecovery(_ frame: Wire.VideoFrame) { queue.async { [weak self] in self?.recoveryChannel?.send(frame) } }
    func finishRecovery() { queue.async { [weak self] in self?.recoveryChannel?.finishSend() } }

    private var pinError: QUICError? { pinRejected.withLock { $0 } ? .deviceChanged : nil }

    private var setupStage: String {
        if !tlsReady { return "QUIC/TLS 握手" }
        if !readyChannels.contains(.control) { return "控制流就绪" }
        if !readyChannels.contains(.datagrams) { return "QUIC 数据报通道就绪" }
        return "QUIC 连接"
    }

    private func stateChanged(_ state: NWConnectionGroup.State) {
        guard lifecycle != .closed else { return }
        trace("group \(state)")
        switch state {
        case .ready where !tlsReady:
            tlsReady = true
            if !host {
                let options = channelOptions()
                options.direction = .bidirectional
                options.isDatagram = false
                guard let stream = group.extract(using: options) else { finish(QUICError.channel); return }
                installControl(stream, outbound: true)
            }
            let options = channelOptions()
            options.isDatagram = true
            guard let flow = group.extract(using: options) else { finish(QUICError.datagrams); return }
            let datagrams = QUICDatagrams(flow, queue: queue, host: host, ready: { [weak self] in self?.channelReady(.datagrams) },
                                         packet: { [weak self] in self?.deliverDatagram($0) },
                                         failure: { [weak self] in self?.finish($0) })
            channels.withLock { $0.datagrams = datagrams }
            datagrams.start()
        case .failed(let error): finish(pinError ?? QUICError.setup(setupStage, error))
        case .waiting where pinError != nil: finish(QUICError.deviceChanged)
        case .cancelled: finish(QUICError.disconnected)
        default: break
        }
    }

    private func channelOptions() -> NWProtocolQUIC.Options {
#if os(iOS)
        // iOS needs the established QUIC protocol options when extracting a channel.
        (group.parameters.copy().defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options) ?? quicOptions()
#else
        NWProtocolQUIC.Options()
#endif
    }

    private func accept(_ stream: NWConnection) {
        guard lifecycle != .closed, unclassified.count < 6 else { stream.cancel(); return }
        let id = ObjectIdentifier(stream)
        unclassified[id] = stream
        stream.stateUpdateHandler = { [weak self, weak stream] state in
            guard let self, let stream, self.unclassified[id] === stream else { return }
            switch state {
            case .ready:
                self.unclassified.removeValue(forKey: id)
                let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                guard let streamID = metadata?.streamIdentifier else { stream.cancel(); return }
                if self.host && streamID & 3 == 0 && self.channels.withLock({ $0.control == nil }) {
                    self.installControl(stream, outbound: false)
                } else if !self.host && streamID & 3 == 3, let recovery = self.recoveryChannel {
                    recovery.accept(stream)
                } else {
                    stream.cancel()
                }
            case .failed, .cancelled: self.unclassified.removeValue(forKey: id)
            default: break
            }
        }
        stream.start(queue: queue)
    }

    private func installControl(_ stream: NWConnection, outbound: Bool) {
        let channel = QUICControlStream(stream, queue: queue, outbound: outbound, ready: { [weak self] in
            guard let self else { return }
            self.trace("control ready stream=\(String(describing: self.controlStreamID))")
            self.channelReady(.control)
        }, record: { [weak self] record in
            self?.noteActivity()
            self?.control?(record)
        }, closed: { [weak self] error in self?.finish(self?.pinError ?? error) })
        channels.withLock { $0.control = channel }
        channel.start()
    }

    private func channelReady(_ channel: Channel) {
        readyChannels.insert(channel)
        guard lifecycle == .connecting, tlsReady, readyChannels.count == 2 else { return }
        lifecycle = .ready
        noteActivity()
        channels.withLock { $0.control }?.receive()
        let callback = ready
        ready = nil
        callback?()
        watchIdle()
    }

    private func deliverDatagram(_ bytes: Data) {
        guard lifecycle == .ready, (1...Wire.maximumDatagramBytes).contains(bytes.count) else { return }
        let arrival = uptimeMicroseconds()
        switch bytes.first.flatMap(Wire.DatagramKind.init(rawValue:)) {
        case .video, .videoParity:
            guard !host, let fragment = try? Wire.Fragment(datagram: bytes) else { return }
            lastReceive = arrival
            video?(fragment, bytes.count, arrival)
        case .audio where !host:
            guard let packet = try? Wire.AudioPacket(datagram: bytes) else { return }
            lastReceive = arrival
            audio?(packet, arrival)
        case .pointer where host:
            guard let point = try? Wire.Pointer(datagram: bytes) else { return }
            lastReceive = arrival
            pointer?(point, arrival)
        default: break
        }
    }

    private func noteActivity() { lastReceive = uptimeMicroseconds() }

    private func watchIdle() {
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, self.lifecycle == .ready else { return }
            if uptimeMicroseconds() - self.lastReceive > 10_000_000 { self.finish(QUICError.idle) }
            else { self.watchIdle() }
        }
    }

    private func fail(_ error: Error) { queue.async { [weak self] in self?.finish(error) } }

    private func finish(_ error: Error?) {
        guard lifecycle != .closed else { return }
        lifecycle = .closed
        let open = channels.withLock { channels in
            let open = channels
            channels = Channels()
            return open
        }
        open.control?.cancel()
        open.datagrams?.cancel()
        recoveryChannel?.cancel()
        recoveryChannel = nil
        for stream in unclassified.values { stream.cancel() }
        unclassified.removeAll()
        group.newConnectionHandler = nil
        group.stateUpdateHandler = nil
        group.cancel()
        let callback = closed
        ready = nil
        control = nil
        video = nil
        audio = nil
        pointer = nil
        recovery = nil
        closed = nil
        callback?(error)
    }

    private func trace(_ message: @autoclosure () -> String) {
        guard ProcessInfo.processInfo.environment["KRDESK_QUIC_TRACE"] == "1" else { return }
        FileHandle.standardError.write(Data("[\(host ? "host" : "viewer")] \(message())\n".utf8))
    }
}
