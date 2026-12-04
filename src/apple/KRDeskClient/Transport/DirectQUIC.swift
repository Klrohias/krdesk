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
    options.initialMaxStreamsBidirectional = QUICLink.bidirectionalWindow
    options.initialMaxStreamsUnidirectional = RecoveryStreams.receiveWindow
    options.idleTimeout = 10_000
    sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv13)
    sec_protocol_options_set_tls_tickets_enabled(options.securityProtocolOptions, false)
    sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
    return options
}

private final class DeviceFingerprintProbe: DeviceIdentityProbe, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.klrotech.krdesk.device-fingerprint", qos: .userInitiated)
    private let endpoint: NWEndpoint
    private var group: NWConnectionGroup?
    private var observed: DevicePin?
    private var completion: (@Sendable (Result<DevicePin, Error>) -> Void)?

    init(host: String, port: UInt16) throws {
        endpoint = try quicEndpoint(host: host, port: port)
    }

    func start(completion: @escaping @Sendable (Result<DevicePin, Error>) -> Void) {
        queue.async { [self] in
            self.completion = completion
            let options = quicOptions()
            options.isDatagram = true
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { [weak self] _, trust, complete in
                let pin = DevicePin(trust: sec_trust_copy_ref(trust).takeRetainedValue())
                self?.observed = pin
                complete(pin != nil)
            }, queue)
            let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: options))
            self.group = group
            group.newConnectionHandler = { $0.cancel() }
            group.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.finish(self.observed.map(Result.success) ?? .failure(QUICError.identity))
                case .failed(let error): self.finish(.failure(error))
                default: break
                }
            }
            group.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in self?.finish(.failure(QUICError.timeout)) }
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

struct DirectQUICConnections: ViewerConnectionProvider {
    func probe(host: String, port: UInt16) throws -> any DeviceIdentityProbe {
        try DeviceFingerprintProbe(host: host, port: port)
    }

    func connect(host: String, port: UInt16, pin: DevicePin) throws -> any SessionConnection {
        try QUICLink(host: host, port: port, pin: pin)
    }
}

func quicEndpoint(host: String, port: UInt16) throws -> NWEndpoint {
    guard let port = NWEndpoint.Port(rawValue: port), !host.isEmpty else { throw QUICError.channel }
    if let address = IPv4Address(host) { return .hostPort(host: .ipv4(address), port: port) }
    if let address = IPv6Address(host) { return .hostPort(host: .ipv6(address), port: port) }
    return .hostPort(host: .name(host, nil), port: port)
}
