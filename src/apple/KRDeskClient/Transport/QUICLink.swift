import Foundation
import KRDeskCore
import Network
import Security

/// All Network.framework callbacks and connection state run on this queue.
final class QUICLink: SessionConnection, @unchecked Sendable {
    static let bidirectionalWindow = 3 // Control plus two service streams.
    private enum Role { case host, viewer }
    private enum Phase { case new, opening, active, draining, closed }

    let queue = DispatchQueue(label: "com.klrotech.krdesk.quic-session", qos: .userInteractive)
    private let role: Role
    private let group: NWConnectionGroup
    private let pinCheck: PinCheck?
    private let media = DatagramChannel()
    private let recoveryStreams = RecoveryStreams()
    private let controlSlots = DispatchSemaphore(value: 128)
    private var phase = Phase.new
    private var transportReady = false
    private var datagramReady = false
    private var controlStream: NWConnection?
    private var controlReady = false
    private var candidates: [ObjectIdentifier: NWConnection] = [:]
    private var serviceHandlers: [KRService_Service: ServiceHandler] = [:]
    private var serviceStreams: [ObjectIdentifier: ServiceStream] = [:]
    private var serviceReceiveLimit = QUICLink.bidirectionalWindow
    private var decoder = Wire.ControlReader()
    private var peerFinished = false
    private var localFinished = false
    private var admissionDeadline: DispatchWorkItem?
    private var drainDeadline: DispatchWorkItem?

    var ready: (() -> Void)?
    var control: ((Wire.Control) -> Void)?
    var video: ((Wire.Fragment, Int, UInt64) -> Void)?
    var audio: ((Wire.AudioPacket, UInt64) -> Void)?
    var pointer: ((Wire.Pointer, UInt64) -> Void)?
    var recovery: ((Wire.VideoFrame) -> Void)?
    var closed: ((Error?) -> Void)?
    var transportCleanup: (@Sendable () -> Void)?

    var admissionSource: String {
        guard let stream = controlStream,
              case .hostPort(let host, _) = stream.currentPath?.remoteEndpoint ?? stream.endpoint else { return "unknown" }
        return String(describing: host)
    }

    var controlStreamID: UInt64? { controlStream.flatMap(streamIdentifier) }

    init(serverGroup: NWConnectionGroup) {
        role = .host
        group = serverGroup
        pinCheck = nil
    }

    init(host: String, port: UInt16, pin: DevicePin, maximumUDPPayload: Int? = nil) throws {
        role = .viewer
        let endpoint = try quicEndpoint(host: host, port: port)
        let options = quicOptions()
        if let maximumUDPPayload { options.maxUDPPayloadSize = maximumUDPPayload }
        options.isDatagram = true
        let verification = PinCheck()
        pinCheck = verification
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            verification.rejected = DevicePin(trust: sec_trust_copy_ref(trust).takeRetainedValue()) != pin
            complete(!verification.rejected)
        }, queue)
        group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: options))
    }

    func start() {
        queue.async { [self] in
            guard phase == .new else { return }
            phase = .opening
            group.stateUpdateHandler = { [weak self] in self?.groupChanged($0) }
            group.newConnectionHandler = { [weak self] stream in
                guard let self else { stream.cancel(); return }
                self.accept(stream)
            }
            if role == .viewer {
                group.setReceiveHandler(maximumMessageSize: Wire.maximumDatagramBytes, rejectOversizedMessages: true) {
                    [weak self] _, bytes, _ in
                    if let bytes { self?.receiveDatagram(bytes) }
                }
            }
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, self.phase == .opening else { return }
                self.end(self.setupError(nil))
            }
            admissionDeadline = deadline
            queue.asyncAfter(deadline: .now() + .seconds(10), execute: deadline)
            group.start(queue: queue)
        }
    }

    func stop(gracefully: Bool) {
        queue.async { [self] in
            guard gracefully, phase == .active, let stream = controlStream else {
                if !gracefully || phase != .draining { end(nil) }
                return
            }
            phase = .draining
            for transfer in serviceStreams.values { transfer.close() }
            let deadline = DispatchWorkItem { [self] in end(nil) }
            drainDeadline = deadline
            queue.asyncAfter(deadline: .now() + .seconds(2), execute: deadline)
            // The FIN follows all previously submitted control bytes on this stream.
            stream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self, self.phase == .draining else { return }
                self.localFinished = true
                if error != nil || self.peerFinished { self.end(nil) }
            })
        }
    }

    func send<T: Wire.ControlPayload>(_ type: Wire.Message, _ value: T) {
        do {
            let record = try Wire.control(type, value)
            guard controlSlots.wait(timeout: .now()) == .success else {
                queue.async { [weak self] in self?.end(QUICError.backpressure) }
                return
            }
            let slots = controlSlots
            queue.async { [weak self] in
                guard let self, self.phase == .active, let stream = self.controlStream else { slots.signal(); return }
                stream.send(content: record, contentContext: .defaultMessage, completion: .contentProcessed { [weak self] error in
                    slots.signal()
                    guard let self, self.phase == .active, let error else { return }
                    self.end(QUICError.controlIO("发送", type, error))
                })
            }
        } catch {
            queue.async { [weak self] in self?.end(QUICError.controlIO("编码", type, error)) }
        }
    }

    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool {
        role == .host && media.sendVideo(frame, fec: fec, queue: queue, rejected: rejected)
    }

    func sendAudio(_ audio: Wire.AudioPacket) {
        if role == .host { media.sendAudio(audio.datagram, queue: queue) }
    }

    func sendPointer(_ pointer: Wire.Pointer) {
        if role == .viewer { media.sendPointer(pointer.datagram, queue: queue) }
    }

    func sendRecovery(_ frame: Wire.VideoFrame) {
        queue.async { [weak self] in
            guard let self, self.role == .host, self.phase == .active,
                  frame.keyframe, (1...Wire.maximumFrameBytes).contains(frame.payload.count) else { return }
            self.recoveryStreams.send(frame, queue: self.queue) {
                self.extract(datagram: false, direction: .unidirectional)
            }
        }
    }

    func finishRecovery() { queue.async { [weak self] in self?.recoveryStreams.cancelSend() } }

    func registerServices(_ handlers: [KRService_Service: ServiceHandler]) {
        queue.async { [weak self] in self?.serviceHandlers = handlers }
    }

    func openService(_ service: KRService_Service) async throws -> ServiceStream {
        let stream: ServiceStream = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.role == .viewer, self.phase == .active, self.serviceStreams.count < 2, let connection = self.extract(datagram: false) else {
                    continuation.resume(throwing: QUICError.channel)
                    return
                }
                let stream = self.trackService(connection, incoming: false)
                connection.start(queue: self.queue)
                continuation.resume(returning: stream)
            }
        }
        do {
            try Task.checkCancellation()
            try await stream.open(service)
            return stream
        } catch {
            stream.close()
            throw error
        }
    }

    private func trackService(_ connection: NWConnection, incoming: Bool) -> ServiceStream {
        let identifier = ObjectIdentifier(connection)
        let stream = ServiceStream(connection, queue: queue) { [weak self] success in
            guard let self else { return }
            self.serviceStreams[identifier] = nil
            if incoming { self.returnServiceCredit(connection) }
            if success {
                // Allow the buffered final FIN to drain before releasing the flow.
                self.queue.asyncAfter(deadline: .now() + .seconds(2)) { connection.cancel() }
            }
        }
        serviceStreams[identifier] = stream
        return stream
    }

    private func returnServiceCredit(_ connection: NWConnection) {
        guard phase == .active else { return }
        serviceReceiveLimit += 1
        if let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
           serviceReceiveLimit > metadata.localMaxStreamsBidirectional {
            metadata.localMaxStreamsBidirectional = serviceReceiveLimit
        }
    }

    private func routeService(_ connection: NWConnection) {
        guard phase == .active, !serviceHandlers.isEmpty, serviceStreams.count < 2 else {
            returnServiceCredit(connection)
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = nil
        let stream = trackService(connection, incoming: true)
        let handlers = serviceHandlers
        Task {
            do {
                let service = try await stream.readService()
                guard let handler = handlers[service] else { throw Wire.Error.unsupported }
                try await handler(stream)
                stream.close(success: true)
            } catch {
                stream.close()
            }
        }
    }

    private func setupError(_ error: Error?) -> QUICError {
        if pinCheck?.rejected == true { return .deviceChanged }
        if !transportReady { return .setup("QUIC/TLS 握手", error) }
        if !datagramReady { return .setup("QUIC 数据报协商", error) }
        return .setup("控制流前缀", error)
    }

    private func groupChanged(_ state: NWConnectionGroup.State) {
        guard phase != .closed else { return }
        switch state {
        case .ready where !transportReady:
            transportReady = true
            if role == .viewer {
                guard let stream = extract(datagram: false) else { end(QUICError.channel); return }
                installControl(stream, outbound: true)
            }
            guard let datagrams = extract(datagram: true) else { end(QUICError.datagrams); return }
            let receive: (@Sendable (Data) -> Void)?
            if role == .host { receive = { [weak self] bytes in self?.receiveDatagram(bytes) } }
            else { receive = nil }
            media.attach(datagrams, queue: queue, receive: receive,
                         ready: { [weak self] in
                             self?.datagramReady = true
                             self?.activate()
                         }, failure: { [weak self] in self?.transportFailed($0) })
        case .failed(let error): transportFailed(error)
        case .waiting where pinCheck?.rejected == true: end(QUICError.deviceChanged)
        case .cancelled: transportFailed(QUICError.disconnected)
        default: break
        }
    }

    private func transportFailed(_ error: Error) {
        if phase == .opening { end(setupError(error)) }
        else { end(phase == .draining || peerFinished ? nil : error) }
    }

    private func extract(datagram: Bool, direction: NWProtocolQUIC.Options.Direction = .bidirectional) -> NWConnection? {
#if os(iOS)
        // iOS associates an extracted flow with the negotiated protocol stack.
        let options = (group.parameters.copy().defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options) ?? quicOptions()
#else
        let options = NWProtocolQUIC.Options()
#endif
        options.isDatagram = datagram
        options.direction = direction
        return group.extract(using: options)
    }

    private func streamIdentifier(_ connection: NWConnection) -> UInt64? {
        (connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.streamIdentifier
    }

    private func accept(_ stream: NWConnection) {
        guard phase == .opening || phase == .active else { stream.cancel(); return }
        guard candidates.count < RecoveryStreams.receiveWindow else {
            stream.cancel()
            end(QUICError.channel)
            return
        }
        let key = ObjectIdentifier(stream)
        candidates[key] = stream
        stream.stateUpdateHandler = { [weak self, weak stream] state in
            guard let self, let stream, self.candidates[key] === stream else { return }
            switch state {
            case .ready:
                self.candidates[key] = nil
                guard let id = self.streamIdentifier(stream) else { stream.cancel(); return }
                switch id & 3 {
                case 0 where id == 0 && self.role == .host && self.phase == .opening && self.controlStream == nil:
                    self.installControl(stream, outbound: false)
                case 0 where id != 0 && self.role == .host, 1 where self.role == .viewer:
                    self.routeService(stream)
                case 3 where self.role == .viewer && self.phase == .active:
                    self.recoveryStreams.receive(stream, queue: self.queue) { [weak self] in self?.recovery?($0) }
                case 3 where self.role == .viewer:
                    self.recoveryStreams.retire(stream)
                default:
                    stream.cancel()
                    self.end(QUICError.channel)
                }
            case .failed, .cancelled:
                self.candidates[key] = nil
                if self.role == .viewer, let id = self.streamIdentifier(stream), id & 3 == 3 {
                    self.recoveryStreams.retire(stream)
                }
            default: break
            }
        }
        stream.start(queue: queue)
    }

    private func installControl(_ stream: NWConnection, outbound: Bool) {
        controlStream = stream
        stream.stateUpdateHandler = { [weak self, weak stream] state in
            guard let self, let stream else { return }
            switch state {
            case .ready where outbound && !self.controlReady:
                guard self.streamIdentifier(stream) == 0 else { self.end(QUICError.channel); return }
                // Submit the prefix before publishing readiness or accepting writes.
                stream.send(content: Wire.controlPreface, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error { self.transportFailed(error); return }
                })
                self.controlReady = true
                self.activate()
            case .failed(let error): self.transportFailed(error)
            case .cancelled: self.transportFailed(QUICError.disconnected)
            default: break
            }
        }
        if outbound { stream.start(queue: queue) }
        else {
            let count = Wire.controlPreface.count
            stream.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] bytes, _, fin, error in
                guard let self, self.phase == .opening else { return }
                guard bytes == Wire.controlPreface, error == nil, !fin else { self.end(error ?? QUICError.channel); return }
                self.controlReady = true
                self.activate()
            }
        }
    }

    private func activate() {
        guard phase == .opening, transportReady, datagramReady, controlReady, let stream = controlStream else { return }
        phase = .active
        admissionDeadline?.cancel()
        admissionDeadline = nil
        readControl(stream)
        let callback = ready
        ready = nil
        callback?()
    }

    private func readControl(_ stream: NWConnection) {
        stream.receive(minimumIncompleteLength: 1, maximumLength: Wire.maximumControlBytes + 5) {
            [weak self, weak stream] bytes, _, fin, error in
            guard let self, let stream, self.phase != .closed else { return }
            do {
                if let bytes {
                    for record in try self.decoder.receive(bytes) { self.control?(record) }
                }
                if let error { self.transportFailed(error); return }
                if fin {
                    guard !self.decoder.hasPartialRecord else { throw Wire.Error.badLength }
                    self.peerFinished = true
                    if self.phase == .draining {
                        if self.localFinished { self.end(nil) }
                    } else if self.phase == .active {
                        // Let the application consume the last records before closing its send direction.
                        self.stop(gracefully: true)
                    }
                } else { self.readControl(stream) }
            } catch { self.end(QUICError.controlIO("解码", nil, error)) }
        }
    }

    private func receiveDatagram(_ bytes: Data) {
        guard phase == .active, (1...Wire.maximumDatagramBytes).contains(bytes.count) else { return }
        let now = uptimeMicroseconds()
        switch bytes.first.flatMap(Wire.DatagramKind.init(rawValue:)) {
        case .video, .videoParity:
            if role == .viewer, let fragment = try? Wire.Fragment(datagram: bytes) { video?(fragment, bytes.count, now) }
        case .audio where role == .viewer:
            if let packet = try? Wire.AudioPacket(datagram: bytes) { audio?(packet, now) }
        case .pointer where role == .host:
            if let point = try? Wire.Pointer(datagram: bytes) { pointer?(point, now) }
        default: break
        }
    }

    private func end(_ error: Error?) {
        guard phase != .closed else { return }
        phase = .closed
        transportCleanup?()
        transportCleanup = nil
        admissionDeadline?.cancel()
        admissionDeadline = nil
        drainDeadline?.cancel()
        drainDeadline = nil
        group.newConnectionHandler = nil
        group.stateUpdateHandler = nil
        group.setReceiveHandler(handler: nil)
        controlStream?.stateUpdateHandler = nil
        controlStream?.cancel()
        controlStream = nil
        for stream in candidates.values { stream.cancel() }
        candidates.removeAll()
        media.close()
        recoveryStreams.close()
        group.cancel()
        let callback = closed
        for stream in serviceStreams.values { stream.close() }
        serviceStreams.removeAll()
        serviceHandlers.removeAll()
        ready = nil
        control = nil
        video = nil
        audio = nil
        pointer = nil
        recovery = nil
        closed = nil
        callback?(error)
    }

    // The TLS callback uses the same serial queue as the group state callback.
    private final class PinCheck: @unchecked Sendable { var rejected = false }
}
