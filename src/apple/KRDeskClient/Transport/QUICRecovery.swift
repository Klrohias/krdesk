import Foundation
import KRDeskCore
import Network

/// A recovery frame is an independently cancellable unidirectional stream.
final class RecoveryStreams: @unchecked Sendable {
    private struct Transfer {
        let connection: NWConnection
        var bytes = Data()
    }

    static let receiveWindow = 4
    private var sending: NWConnection?
    private var receiving: [ObjectIdentifier: Transfer] = [:]
    private var receiveLimit = receiveWindow

    func send(_ frame: Wire.VideoFrame, queue: DispatchQueue,
              extract: () -> NWConnection?) {
        cancelSend()
        guard let connection = extract() else { return }
        sending = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.sending === connection else { return }
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                connection.send(content: frame.recoveryRecord(), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection, self.sending === connection, error != nil else { return }
                    self.cancelSend()
                })
            case .failed, .cancelled: self.cancelSend()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func receive(_ connection: NWConnection, queue: DispatchQueue,
                 frame: @escaping @Sendable (Wire.VideoFrame) -> Void) {
        guard receiving.count < 2 else { retire(connection); return }
        let id = ObjectIdentifier(connection)
        receiving[id] = Transfer(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.discard(id) }
            if case .cancelled = state { self?.discard(id) }
        }
        receiveNext(connection, id: id, frame: frame)
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self, weak connection] in
            guard let connection, self?.receiving[id]?.connection === connection else { return }
            self?.discard(id)
        }
    }

    func cancelSend() {
        sending?.stateUpdateHandler = nil
        sending?.cancel()
        sending = nil
    }

    func close() {
        cancelSend()
        for transfer in receiving.values {
            transfer.connection.stateUpdateHandler = nil
            transfer.connection.cancel()
        }
        receiving.removeAll()
    }

    private func receiveNext(_ connection: NWConnection, id: ObjectIdentifier,
                             frame: @escaping @Sendable (Wire.VideoFrame) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.receiving[id]?.connection === connection else { return }
            let limit = Wire.maximumFrameBytes + Wire.VideoFrame.recoveryHeaderBytes
            if let data, !data.isEmpty {
                guard data.count <= limit - (self.receiving[id]?.bytes.count ?? 0) else { self.discard(id); return }
                self.receiving[id]?.bytes.append(data)
            }
            if complete || error != nil {
                let bytes = self.receiving[id]?.bytes
                self.discard(id)
                if complete, error == nil, let bytes, let decoded = try? Wire.VideoFrame(recoveryRecord: bytes) { frame(decoded) }
            } else { self.receiveNext(connection, id: id, frame: frame) }
        }
    }

    private func discard(_ id: ObjectIdentifier) {
        guard let transfer = receiving.removeValue(forKey: id) else { return }
        retire(transfer.connection)
    }

    func retire(_ connection: NWConnection) {
        // MAX_STREAMS is cumulative. Return one slot for each finished or abandoned stream.
        receiveLimit += 1
        if let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
            if receiveLimit > metadata.localMaxStreamsUnidirectional {
                metadata.localMaxStreamsUnidirectional = receiveLimit
            }
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}
