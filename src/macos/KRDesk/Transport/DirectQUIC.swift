import Foundation
import KRDeskCore
import Network
import Security

func uptimeMicroseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }

func quicOptions() -> NWProtocolQUIC.Options {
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
            let options = quicOptions()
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
        let options = quicOptions()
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

struct DirectQUICConnections: ViewerConnectionProvider {
    func probe(host: String, port: UInt16) throws -> any DeviceIdentityProbe {
        try DeviceFingerprintProbe(host: host, port: port)
    }

    func connect(host: String, port: UInt16, pin: DevicePin) throws -> any SessionConnection {
        try QUICLink(host: host, port: port, pin: pin)
    }
}
