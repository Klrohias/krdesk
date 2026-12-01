import Foundation
import KRDeskCore
import Network
import Security

func uptimeMicroseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }

enum QUICError: LocalizedError {
    case identity, deviceChanged, channel, datagrams, timeout, disconnected, backpressure

    var errorDescription: String? {
        switch self {
        case .identity: "无法加载 QUIC 设备身份。"
        case .deviceChanged: "设备指纹与上次不同，连接已阻止。确认对方更换了设备后，可先忘记设备，再重新连接。"
        case .channel: "远程设备打开了无效的 QUIC 通道。"
        case .datagrams: "当前连接不支持 QUIC 数据报。"
        case .timeout: "连接超时。"
        case .disconnected: "远程会话已结束。"
        case .backpressure: "远程控制连接拥塞。"
        }
    }
}

private func parameters() -> NWProtocolQUIC.Options {
    let options = NWProtocolQUIC.Options(alpn: [Wire.alpn])
    options.maxDatagramFrameSize = 1_200
    options.initialMaxData = 8 * 1024 * 1024
    options.initialMaxStreamDataBidirectionalLocal = 128 * 1024
    options.initialMaxStreamDataBidirectionalRemote = 128 * 1024
    options.initialMaxStreamDataUnidirectional = Wire.maximumFrameBytes + Wire.VideoFrame.recoveryHeaderBytes
    options.initialMaxStreamsBidirectional = 2
    options.initialMaxStreamsUnidirectional = 4
    sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv13)
    sec_protocol_options_set_tls_tickets_enabled(options.securityProtocolOptions, false)
    sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
    return options
}

final class DeviceFingerprintProbe: DeviceIdentityProbe, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.krdesk.device-fingerprint", qos: .userInitiated)
    private let endpoint: NWEndpoint
    private var group: NWConnectionGroup?
    private var completion: (@Sendable (Result<DevicePin, Error>) -> Void)?

    init(host: String, port: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw QUICError.channel }
        endpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
    }

    func start(completion: @escaping @Sendable (Result<DevicePin, Error>) -> Void) {
        queue.async { [self] in
            self.completion = completion
            let options = parameters()
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { [weak self] _, trust, complete in
                let pin = DevicePin(trust: sec_trust_copy_ref(trust).takeRetainedValue())
                complete(false)
                if let pin {
                    self?.finish(.success(pin))
                } else {
                    self?.finish(.failure(QUICError.identity))
                }
            }, queue)
            let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: options))
            self.group = group
            group.newConnectionHandler = { $0.cancel() }
            group.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state { self?.finish(.failure(error)) }
            }
            group.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in
                self?.finish(.failure(QUICError.timeout))
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            completion = nil
            group?.cancel()
            group = nil
        }
    }

    private func finish(_ result: Result<DevicePin, Error>) {
        guard let completion else { return }
        self.completion = nil
        group?.cancel()
        group = nil
        completion(result)
    }
}

final class QUICListener: IncomingConnections {
    private let listener: NWListener

    init(port: UInt16, identity: DeviceIdentity, bindHost: NWEndpoint.Host? = nil,
         accepted: @escaping @Sendable (any SessionConnection) -> Void,
         state: @escaping @Sendable (IncomingConnectionState) -> Void) throws {
        let options = parameters()
        guard let tlsIdentity = sec_identity_create(identity.identity) else { throw QUICError.identity }
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, tlsIdentity)
        guard let port = NWEndpoint.Port(rawValue: port) else { throw QUICError.channel }
        let configuration = NWParameters(quic: options)
        if let bindHost {
            configuration.requiredLocalEndpoint = .hostPort(host: bindHost, port: port)
            listener = try NWListener(using: configuration)
        } else {
            listener = try NWListener(using: configuration, on: port)
        }
        listener.newConnectionGroupHandler = { accepted(QUICLink(serverGroup: $0)) }
        listener.stateUpdateHandler = { update in
            switch update {
            case .ready: state(.ready)
            case .waiting(let error): state(.waiting(error))
            case .failed(let error): state(.failed(error))
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "com.krdesk.listener", qos: .userInitiated))
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
}

final class QUICLink: SessionConnection, @unchecked Sendable {
    let queue: DispatchQueue
    private let group: NWConnectionGroup
    private let server: Bool
    private let check: PinCheck?
    private var stream: NWConnection?
    private var datagrams: NWConnection?
    private var recoverySend: NWConnection?
    private var recovering: [ObjectIdentifier: RecoveryRead] = [:]
    private var incomingStreams: [ObjectIdentifier: NWConnection] = [:]
    private var reader = Wire.ControlReader()
    private var readyComponents = 0
    private var pendingControl = 0
    private var sentPreface = false
    private var stopped = false
    private var receiving = true
    private var lastReceive = uptimeMicroseconds()
    private var datagramLimit = Wire.maximumDatagramBytes
    private let videoBatches = DispatchSemaphore(value: 3)
    private var pendingAudio = 0
    private var pendingPointer = 0

    var ready: (() -> Void)?
    var control: ((Wire.Control) -> Void)?
    var video: ((Wire.Fragment, Int, UInt64) -> Void)?
    var audio: ((Wire.AudioPacket, UInt64) -> Void)?
    var pointer: ((Wire.Pointer, UInt64) -> Void)?
    var recovery: ((Wire.VideoFrame) -> Void)?
    var closed: ((Error?) -> Void)?

    private final class PinCheck: @unchecked Sendable {
        // Accessed on the network callback queue.
        var failed = false
    }

    private final class RecoveryRead {
        let stream: NWConnection
        var bytes = Data()
        init(_ stream: NWConnection) { self.stream = stream }
    }

    var admissionSource: String {
        let endpoint = stream?.currentPath?.remoteEndpoint ?? stream?.endpoint
        if case .hostPort(let name, _) = endpoint { return String(describing: name) }
        return "unknown"
    }

    // Read on the connection queue after the control stream becomes ready.
    var controlStreamID: UInt64? {
        let metadata = stream?.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
        return metadata?.streamIdentifier
    }

    init(serverGroup: NWConnectionGroup) {
        server = true
        group = serverGroup
        check = nil
        queue = DispatchQueue(label: "com.krdesk.host-connection", qos: .userInteractive)
    }

    init(host: String, port: UInt16, pin: DevicePin) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw QUICError.channel }
        server = false
        let queue = DispatchQueue(label: "com.krdesk.viewer-connection", qos: .userInteractive)
        self.queue = queue
        let validation = PinCheck()
        check = validation
        let options = parameters()
        // Let the group start in DATAGRAM mode so it does not reserve the first bidirectional stream.
        options.isDatagram = true
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, wrappedTrust, complete in
            let valid = DevicePin(trust: sec_trust_copy_ref(wrappedTrust).takeRetainedValue()) == pin
            validation.failed = !valid
            complete(valid)
        }, queue)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: options))
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            group.newConnectionHandler = { [weak self] newStream in self?.incoming(newStream) }
            group.stateUpdateHandler = { [weak self] state in self?.groupState(state) }
            if !server {
                // The viewer's initial DATAGRAM flow belongs to the group.
                group.setReceiveHandler(maximumMessageSize: Wire.maximumDatagramBytes, rejectOversizedMessages: true) {
                    [weak self] _, bytes, _ in self?.deliverDatagram(bytes)
                }
            }
            group.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in
                guard let self, self.readyComponents < 2 else { return }
                self.finish(self.check?.failed == true ? QUICError.deviceChanged : QUICError.timeout)
            }
            watchdog()
        }
    }

    func stop(after seconds: Double = 0) {
        queue.asyncAfter(deadline: .now() + seconds) { [self] in finish(nil) }
    }

    func send<T: Wire.ControlPayload>(_ type: Wire.Message, _ value: T) {
        guard let record = try? Wire.control(type, value) else { return }
        queue.async { [weak self] in
            guard let self, let stream = self.stream, !self.stopped else { return }
            guard self.pendingControl < 64 else { self.finish(QUICError.backpressure); return }
            self.pendingControl += 1
            let bytes: Data
            if !self.server && !self.sentPreface {
                self.sentPreface = true
                bytes = Wire.controlPreface + record
            } else {
                bytes = record
            }
            stream.send(content: bytes, contentContext: NWConnection.ContentContext(identifier: "control", priority: 1),
                        completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.pendingControl -= 1
                if let error { self.finish(error) }
            })
        }
    }

    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool {
        guard videoBatches.wait(timeout: .now()) == .success else { return false }
        queue.async { [self] in
            guard !stopped, let datagrams,
                  let packets = try? Wire.Fragment.packetize(frame, limit: datagramLimit, fec: fec) else {
                videoBatches.signal()
                rejected()
                return
            }
            let batch = DispatchGroup()
            let context = NWConnection.ContentContext(identifier: "video", expiration: 50, priority: 0.4)
            for packet in packets {
                batch.enter()
                datagrams.send(content: packet, contentContext: context, completion: .contentProcessed { _ in
                    batch.leave()
                })
            }
            batch.notify(queue: queue) { [videoBatches] in videoBatches.signal() }
        }
        return true
    }

    func sendAudio(_ audio: Wire.AudioPacket) {
        let bytes = audio.datagram
        queue.async { [weak self] in
            guard let self, let datagrams = self.datagrams, !self.stopped,
                  bytes.count <= self.datagramLimit, self.pendingAudio < 8 else { return }
            self.pendingAudio += 1
            let context = NWConnection.ContentContext(identifier: "audio", expiration: 45, priority: 0.85)
            datagrams.send(content: bytes, contentContext: context, completion: .contentProcessed { [weak self] _ in
                self?.pendingAudio -= 1
            })
        }
    }

    func sendPointer(_ pointer: Wire.Pointer) {
        queue.async { [weak self] in
            guard let self, let datagrams = self.datagrams, !self.stopped, self.pendingPointer < 2 else { return }
            self.pendingPointer += 1
            let context = NWConnection.ContentContext(identifier: "pointer", expiration: 25, priority: 0.95)
            datagrams.send(content: pointer.datagram, contentContext: context, completion: .contentProcessed { [weak self] _ in
                self?.pendingPointer -= 1
            })
        }
    }

    func sendRecovery(_ frame: Wire.VideoFrame) {
        guard frame.keyframe, frame.payload.count <= Wire.maximumFrameBytes else { return }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.recoverySend?.cancel()
            let options = NWProtocolQUIC.Options()
            options.direction = .unidirectional
            guard let recovery = self.group.extract(using: options) else { return }
            self.recoverySend = recovery
            recovery.stateUpdateHandler = { [weak recovery] state in
                guard case .ready = state, let recovery else { return }
                recovery.send(content: frame.recoveryRecord(), contentContext: .finalMessage, isComplete: true,
                              completion: .contentProcessed { _ in })
            }
            recovery.start(queue: self.queue)
        }
    }

    func finishRecovery() {
        queue.async { [weak self] in
            self?.recoverySend?.cancel()
            self?.recoverySend = nil
        }
    }

    private func groupState(_ state: NWConnectionGroup.State) {
        trace("group \(state)")
        switch state {
        case .ready:
            guard datagrams == nil else { return }
            if !server {
                let options = NWProtocolQUIC.Options()
                options.direction = .bidirectional
                options.isDatagram = false
                guard let control = group.extract(using: options) else { finish(QUICError.channel); return }
                startControl(control)
            }
            let options = NWProtocolQUIC.Options()
            options.isDatagram = true
            guard let connection = group.extract(using: options) else { finish(QUICError.datagrams); return }
            datagrams = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self else { return }
                self.trace("datagram \(state)")
                switch state {
                case .ready:
                    guard let connection else { return }
                    let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                    if let size = metadata?.usableDatagramFrameSize {
                        guard size >= Wire.Fragment.headerBytes + 256 else { self.finish(QUICError.datagrams); return }
                        self.datagramLimit = min(Wire.maximumDatagramBytes, size)
                    }
                    self.componentReady()
                    if self.server { self.receiveDatagram(connection) }
                case .failed(let error): self.finish(error)
                default: break
                }
            }
            connection.start(queue: queue)
        case .failed(let error):
            finish(check?.failed == true ? QUICError.deviceChanged : error)
        case .waiting where check?.failed == true:
            finish(QUICError.deviceChanged)
        case .cancelled:
            finish(nil)
        default: break
        }
    }

    private func incoming(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        guard incomingStreams.count < 6 else { connection.cancel(); return }
        incomingStreams[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                self.trace("incoming ready stream=\(String(describing: metadata?.streamIdentifier)) datagramBudget=\(String(describing: metadata?.usableDatagramFrameSize))")
                if self.server, let streamID = metadata?.streamIdentifier, streamID & 3 == 0 {
                    self.receiveControlPreface(connection)
                } else if !self.server, let streamID = metadata?.streamIdentifier, streamID & 3 == 3 {
                    self.startRecoveryRead(connection)
                }
            case .failed(let error):
                if connection === self.stream { self.finish(error) }
                self.incomingStreams.removeValue(forKey: id)
                self.recovering.removeValue(forKey: id)
            case .cancelled:
                self.incomingStreams.removeValue(forKey: id)
                self.recovering.removeValue(forKey: id)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveControlPreface(_ connection: NWConnection) {
        let length = Wire.controlPreface.count
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self, weak connection] bytes, _, complete, error in
            guard let self, let connection, !self.stopped else { return }
            guard bytes == Wire.controlPreface, !complete, error == nil, self.stream == nil else {
                connection.cancel()
                return
            }
            self.stream = connection
            self.componentReady()
            self.receiveControl(connection)
        }
    }

    private func startRecoveryRead(_ connection: NWConnection) {
        guard recovering.count < 2 else { connection.cancel(); return }
        let entry = RecoveryRead(connection)
        let id = ObjectIdentifier(connection)
        recovering[id] = entry
        receiveRecovery(entry)
        queue.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self, weak connection] in
            if self?.recovering.removeValue(forKey: id) != nil { connection?.cancel() }
        }
    }

    private func startControl(_ connection: NWConnection) {
        stream = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            self.trace("control \(state)")
            switch state {
            case .ready:
                self.trace("control ready stream=\(String(describing: self.controlStreamID))")
                self.componentReady()
                self.receiveControl(connection)
            case .failed(let error):
                self.finish(self.check?.failed == true ? QUICError.deviceChanged : error)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func componentReady() {
        readyComponents += 1
        if readyComponents == 2 { ready?() }
    }

    private func receiveControl(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Wire.maximumControlBytes + 5) {
            [weak self, weak connection] bytes, _, complete, error in
            guard let self, let connection, self.receiving else { return }
            do {
                if let bytes, !bytes.isEmpty {
                    self.lastReceive = uptimeMicroseconds()
                    for record in try self.reader.receive(bytes) { self.control?(record) }
                }
                if let error { self.finish(error) }
                else if complete { self.finish(self.reader.hasPartialRecord ? Wire.Error.badLength : nil) }
                else { self.receiveControl(connection) }
            } catch { self.finish(error) }
        }
    }

    private func receiveDatagram(_ connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] bytes, _, _, error in
            guard let self, let connection, self.receiving else { return }
            if let error { self.finish(error); return }
            self.deliverDatagram(bytes)
            self.receiveDatagram(connection)
        }
    }

    private func deliverDatagram(_ bytes: Data?) {
        guard receiving, let bytes, (1...Wire.maximumDatagramBytes).contains(bytes.count) else { return }
        lastReceive = uptimeMicroseconds()
        routeDatagram(bytes, arrival: lastReceive)
    }

    private func routeDatagram(_ bytes: Data, arrival: UInt64) {
        switch bytes.first.flatMap(Wire.DatagramKind.init(rawValue:)) {
        case .video, .videoParity:
            guard !server, let video, let fragment = try? Wire.Fragment(datagram: bytes) else { return }
            video(fragment, bytes.count, arrival)
        case .audio where !server:
            guard let audio, let packet = try? Wire.AudioPacket(datagram: bytes) else { return }
            audio(packet, arrival)
        case .pointer where server:
            guard let pointer, let point = try? Wire.Pointer(datagram: bytes) else { return }
            pointer(point, arrival)
        default: break
        }
    }

    private func receiveRecovery(_ entry: RecoveryRead) {
        let stream = entry.stream
        let id = ObjectIdentifier(stream)
        stream.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak stream] data, _, complete, error in
            guard let self, let stream, let entry = self.recovering[id], entry.stream === stream else { return }
            if let data { entry.bytes.append(data) }
            let oversize = entry.bytes.count > Wire.maximumFrameBytes + Wire.VideoFrame.recoveryHeaderBytes
            if complete || error != nil || oversize {
                self.recovering.removeValue(forKey: id)
                if complete, error == nil, !oversize, let frame = try? Wire.VideoFrame(recoveryRecord: entry.bytes) {
                    self.recovery?(frame)
                }
                entry.stream.cancel()
            } else { self.receiveRecovery(entry) }
        }
    }

    private func watchdog() {
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, !self.stopped else { return }
            if uptimeMicroseconds() - self.lastReceive > 10_000_000 { self.finish(QUICError.timeout) }
            else { self.watchdog() }
        }
    }

    private func trace(_ message: @autoclosure () -> String) {
        guard ProcessInfo.processInfo.environment["KRDESK_QUIC_TRACE"] == "1" else { return }
        let side = server ? "host" : "viewer"
        FileHandle.standardError.write(Data("[\(side)] \(message())\n".utf8))
    }

    private func finish(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        receiving = false
        recoverySend?.cancel()
        for entry in recovering.values { entry.stream.cancel() }
        recovering.removeAll()
        for stream in incomingStreams.values { stream.cancel() }
        incomingStreams.removeAll()
        datagrams?.cancel()
        stream?.cancel()
        group.cancel()
        closed?(error)
        ready = nil
        control = nil
        video = nil
        audio = nil
        pointer = nil
        recovery = nil
        closed = nil
    }
}

struct DirectQUICConnections: ViewerConnectionProvider {
    func probe(host: String, port: UInt16) throws -> any DeviceIdentityProbe {
        try DeviceFingerprintProbe(host: host, port: port)
    }

    func connect(host: String, port: UInt16, pin: DevicePin) throws -> any SessionConnection {
        try QUICLink(host: host, port: port, pin: pin)
    }
}
