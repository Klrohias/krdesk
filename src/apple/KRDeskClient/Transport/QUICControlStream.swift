import Foundation
import KRDeskCore
import Network

/// One reliable record stream. Mutable state and callbacks belong to the connection queue.
final class QUICControlStream: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let slots = DispatchSemaphore(value: 64)
    private let onReady: () -> Void
    private let onRecord: (Wire.Control) -> Void
    private let onClosed: (Error?) -> Void
    private var reader = Wire.ControlReader()
    private let outbound: Bool
    private var preface: Data
    private var open = false
    private var closed = false
    private var lastSent: Wire.Message?

    init(_ connection: NWConnection, queue: DispatchQueue, outbound: Bool,
         ready: @escaping () -> Void, record: @escaping (Wire.Control) -> Void, closed: @escaping (Error?) -> Void) {
        self.connection = connection
        self.queue = queue
        self.outbound = outbound
        onReady = ready
        onRecord = record
        onClosed = closed
        preface = outbound ? Wire.controlPreface : Data()
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        if outbound { connection.start(queue: queue) }
        else { readPreface() }
    }

    var streamID: UInt64? {
        (connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.streamIdentifier
    }

    var peerAddress: String {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        if case .hostPort(let name, _) = endpoint { return String(describing: name) }
        return "unknown"
    }

    func send(_ type: Wire.Message, record: Data) {
        guard slots.wait(timeout: .now()) == .success else {
            queue.async { [weak self] in self?.finish(QUICError.backpressure) }
            return
        }
        let slots = slots
        queue.async { [weak self] in
            guard let self, !self.closed else { slots.signal(); return }
            guard self.open else {
                slots.signal()
                if type == .close { return }
                self.finish(QUICError.setup("控制流就绪", QUICError.channel))
                return
            }
            let bytes = self.preface.isEmpty ? record : self.preface + record
            self.preface.removeAll()
            self.lastSent = type
            self.connection.send(content: bytes, contentContext: .init(identifier: "control", priority: 1),
                                 completion: .contentProcessed { [weak self] error in
                slots.signal()
                if let error { self?.finish(QUICError.controlIO("发送", type, error)) }
            })
        }
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready where outbound: becameReady()
        case .failed(let error): finish(lastSent == .close ? nil : QUICError.controlIO("连接", lastSent, error))
        case .cancelled: finish(lastSent == .close ? nil : QUICError.disconnected)
        default: break
        }
    }

    private func readPreface() {
        let length = Wire.controlPreface.count
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] bytes, _, complete, error in
            guard let self, !self.closed else { return }
            guard bytes == Wire.controlPreface, !complete, error == nil else {
                self.finish(QUICError.controlIO("读取前缀", nil, error ?? QUICError.channel))
                return
            }
            self.becameReady()
        }
    }

    private func becameReady() {
        guard !open, !closed else { return }
        open = true
        onReady()
    }

    func receive() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: Wire.maximumControlBytes + 5) {
            [weak self] bytes, _, complete, error in
            guard let self, !self.closed else { return }
            do {
                if let bytes, !bytes.isEmpty {
                    for record in try self.reader.receive(bytes) {
                        guard !self.closed else { return }
                        self.onRecord(record)
                    }
                }
                if let error {
                    // A peer can tear down QUIC immediately after our application Close.
                    self.finish(self.lastSent == .close ? nil : QUICError.controlIO("接收", self.lastSent, error))
                }
                else if complete { self.finish(self.reader.hasPartialRecord ? Wire.Error.badLength : nil) }
                else { self.receive() }
            } catch { self.finish(QUICError.controlIO("解码", nil, error)) }
        }
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        cancel()
        onClosed(error)
    }
}
