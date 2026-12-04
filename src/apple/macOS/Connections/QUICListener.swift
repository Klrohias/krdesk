import Foundation
import Network
import Security

final class QUICListener: IncomingConnections {
    private let listener: NWListener
    var port: UInt16? { listener.port?.rawValue }

    init(port: UInt16, identity: DeviceIdentity, bindHost: NWEndpoint.Host? = nil,
         maximumUDPPayload: Int? = nil,
         accepted: @escaping @Sendable (any SessionConnection) -> Void,
         state: @escaping @Sendable (IncomingConnectionState) -> Void) throws {
        let options = quicOptions()
        if let maximumUDPPayload { options.maxUDPPayloadSize = maximumUDPPayload }
        guard let tlsIdentity = sec_identity_create(identity.identity) else { throw QUICError.identity }
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, tlsIdentity)
        guard let port = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port) else { throw QUICError.channel }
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
        listener.start(queue: DispatchQueue(label: "com.klrotech.krdesk.listener", qos: .userInitiated))
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
}

protocol IncomingConnections: AnyObject {
    func stop()
}

enum IncomingConnectionState: Sendable {
    case ready, waiting(Error), failed(Error)
}
