import Foundation
import Network
import Security

/// Minimal direct-protocol probe. It deliberately does not use KRDeskCore or
/// the app's pairing store: its only purpose is to show the first protocol
/// stage that does not complete.
struct DirectConnectProbe {
    private static let queue = DispatchQueue(label: "krdesk.direct-connect-probe")

    static func run() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 3,
              let port = UInt16(arguments[1]), port > 0 else {
            fputs("usage: xcrun swift direct-connect.swift <host> <port> <code>\n", stderr)
            exit(2)
        }
        let probe = Probe(host: String(arguments[0]), port: port, code: String(arguments[2]))
        probe.start()
        dispatchMain()
    }

    private final class Probe: @unchecked Sendable {
        private let host: String
        private let port: UInt16
        private let code: String
        private let queue = DirectConnectProbe.queue
        private var group: NWConnectionGroup?
        private var stream: NWConnection?
        private var buffer = Data()
        private var stage = "starting"
        private var finished = false

        init(host: String, port: UInt16, code: String) {
            self.host = host
            self.port = port
            self.code = code
        }

        func start() {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { finish("invalid port"); return }
            let endpoint: NWEndpoint = .hostPort(host: .name(host, nil), port: nwPort)
            let options = NWProtocolQUIC.Options(alpn: ["krdesk/1"])
            options.isDatagram = true
            options.maxDatagramFrameSize = 1_200
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in
                // This probe is for transport diagnostics. The app still uses
                // its normal certificate fingerprint verification.
                complete(true)
            }, queue)

            let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint),
                                           using: NWParameters(quic: options))
            self.group = group
            group.newConnectionHandler = { connection in connection.cancel() }
            group.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                self.print("group state: \(String(describing: state))")
                switch state {
                case .ready:
                    self.stage = "transport ready"
                    self.openFlows()
                case .failed(let error): self.finish("QUIC failed: \(error.localizedDescription)")
                case .waiting(let error): self.stage = "waiting for network"; self.print(error.localizedDescription)
                case .cancelled: self.finish("QUIC cancelled")
                default: break
                }
            }
            stage = "QUIC/TLS handshake"
            print("target: \(host):\(port)")
            print("stage: \(stage)")
            group.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(12)) { [weak self] in
                guard let self, !self.finished else { return }
                self.finish("timeout at \(self.stage)")
            }
        }

        private func openFlows() {
            guard let group else { return }
            let datagram = NWProtocolQUIC.Options()
            datagram.isDatagram = true
            _ = group.extract(using: datagram)
            guard let control = group.extract(using: NWProtocolQUIC.Options()) else {
                finish("could not open bidirectional control flow")
                return
            }
            stream = control
            control.stateUpdateHandler = { [weak self, weak control] state in
                guard let self, let control else { return }
                self.print("control flow state: \(String(describing: state))")
                switch state {
                case .ready:
                    let id = (control.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.streamIdentifier
                    self.print("control stream id: \(id.map(String.init) ?? "unknown")")
                    guard id == 0 else { self.finish("control stream id is not 0"); return }
                    self.stage = "control preface"
                    control.send(content: Data("krdesk/1".utf8), contentContext: .defaultMessage,
                                 isComplete: false, completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        if let error { self.finish("control preface failed: \(error.localizedDescription)"); return }
                        self.print("control preface sent")
                        self.stage = "Hello/Welcome"
                        self.sendRecord(type: 1, payload: self.hello())
                        self.receive()
                    })
                case .failed(let error): self.finish("control flow failed: \(error.localizedDescription)")
                case .cancelled: self.finish("control flow cancelled")
                default: break
                }
            }
            control.start(queue: queue)
        }

        private func sendRecord(type: UInt8, payload: Data) {
            var record = Data([type])
            record.append(contentsOf: UInt32(payload.count).bigEndianBytes)
            record.append(payload)
            stream?.send(content: record, contentContext: .defaultMessage, isComplete: false,
                         completion: .contentProcessed { [weak self] error in
                if let error { self?.finish("control send failed: \(error.localizedDescription)") }
                else { self?.print("sent control type (type)") }
            })
        }

        private func receive() {
            stream?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, fin, error in
                guard let self, !self.finished else { return }
                if let error { self.finish("control receive failed: \(error.localizedDescription)"); return }
                if let data { self.buffer.append(data); self.parseRecords() }
                if fin { self.finish("control stream closed at \(self.stage)"); return }
                self.receive()
            }
        }

        private func parseRecords() {
            while buffer.count >= 5 {
                let type = buffer[buffer.startIndex]
                let length = buffer[buffer.startIndex + 1..<buffer.startIndex + 5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard length <= 65_536 else { finish("invalid control length (length)"); return }
                guard buffer.count >= 5 + Int(length) else { return }
                let body = buffer.subdata(in: 5..<(5 + Int(length)))
                buffer.removeFirst(5 + Int(length))
                print("received control type (type), (body.count) bytes")
                switch type {
                case 2:
                    let desktop = protobufVarint(body, field: 2) ?? 0
                    print("Welcome desktop=(desktop)")
                    guard desktop == 1 else { finish("remote desktop unavailable"); return }
                    stage = "AuthResult"
                    sendRecord(type: 3, payload: authentication())
                case 4:
                    let result = protobufVarint(body, field: 1) ?? 0
                    finish(result == 1 ? "SUCCESS: AuthResult accepted" : "AuthResult rejected ((result))")
                default: break
                }
            }
        }

        private func hello() -> Data {
            var settings = Data()
            settings.fieldVarint(1, 8_000_000)
            settings.fieldVarint(2, 60)
            var message = Data()
            message.fieldVarint(1, 1) // H.264
            message.fieldMessage(2, settings)
            message.fieldString(3, "xor8")
            message.fieldString(3, "text-input")
            return message
        }

        private func authentication() -> Data {
            var message = Data()
            message.fieldString(1, code)
            return message
        }

        private func print(_ message: String) { Swift.print("[\(stage)] \(message)") }

        private func finish(_ message: String) {
            guard !finished else { return }
            finished = true
            print(message)
            stream?.cancel()
            group?.cancel()
            exit(message.hasPrefix("SUCCESS") ? 0 : 1)
        }
    }
}

DirectConnectProbe.run()

private extension UInt32 {
    var bigEndianBytes: [UInt8] { [UInt8(self >> 24), UInt8(self >> 16), UInt8(self >> 8), UInt8(self)] }
}

private extension Data {
    mutating func fieldVarint(_ field: UInt8, _ value: UInt32) {
        appendVarint(UInt64(field << 3))
        appendVarint(UInt64(value))
    }

    mutating func fieldString(_ field: UInt8, _ value: String) {
        let bytes = Data(value.utf8)
        appendVarint(UInt64(field << 3 | 2))
        appendVarint(UInt64(bytes.count))
        append(bytes)
    }

    mutating func fieldMessage(_ field: UInt8, _ value: Data) {
        appendVarint(UInt64(field << 3 | 2))
        appendVarint(UInt64(value.count))
        append(value)
    }

    mutating func appendVarint(_ value: UInt64) {
        var value = value
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            append(byte)
        } while value != 0
    }
}

private func protobufVarint(_ data: Data, field wanted: UInt8) -> UInt64? {
    var index = data.startIndex
    while index < data.endIndex {
        guard let key = readVarint(data, &index) else { return nil }
        let field = UInt8(key >> 3)
        switch key & 7 {
        case 0:
            guard let value = readVarint(data, &index) else { return nil }
            if field == wanted { return value }
        case 2:
            guard let length = readVarint(data, &index), index + Int(length) <= data.endIndex else { return nil }
            index += Int(length)
        default: return nil
        }
    }
    return nil
}

private func readVarint(_ data: Data, _ index: inout Data.Index) -> UInt64? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while index < data.endIndex, shift < 64 {
        let byte = data[index]
        index += 1
        result |= UInt64(byte & 0x7f) << shift
        if byte & 0x80 == 0 { return result }
        shift += 7
    }
    return nil
}
