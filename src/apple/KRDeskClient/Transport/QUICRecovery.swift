import Foundation
import KRDeskCore
import Network

/// Each recovery stream carries one keyframe and is independently cancellable.
final class QUICRecovery: @unchecked Sendable {
    private struct Transfer {
        let connection: NWConnection
        var bytes = Data()
    }

    private let group: NWConnectionGroup
    private let queue: DispatchQueue
    private let onFrame: (Wire.VideoFrame) -> Void
    private let onActivity: () -> Void
    private var sending: NWConnection?
    private var receiving: [ObjectIdentifier: Transfer] = [:]

    init(group: NWConnectionGroup, queue: DispatchQueue, frame: @escaping (Wire.VideoFrame) -> Void,
         activity: @escaping () -> Void) {
        self.group = group
        self.queue = queue
        onFrame = frame
        onActivity = activity
    }

    func send(_ frame: Wire.VideoFrame) {
        guard frame.keyframe, (1...Wire.maximumFrameBytes).contains(frame.payload.count) else { return }
        finishSend()
        let options = NWProtocolQUIC.Options()
        options.direction = .unidirectional
        guard let connection = group.extract(using: options) else { return }
        sending = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.sending === connection else { return }
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                connection.send(content: frame.recoveryRecord(), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection, self.sending === connection, error != nil else { return }
                    self.finishSend()
                })
            case .failed, .cancelled: self.finishSend()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func accept(_ connection: NWConnection) {
        guard receiving.count < 2 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        receiving[id] = Transfer(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.discard(id)
            default: break
            }
        }
        receive(connection, id: id)
        queue.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self, weak connection] in
            guard let connection, self?.receiving[id]?.connection === connection else { return }
            self?.discard(id)
        }
    }

    func finishSend() {
        sending?.stateUpdateHandler = nil
        sending?.cancel()
        sending = nil
    }

    func cancel() {
        finishSend()
        for id in Array(receiving.keys) { discard(id) }
    }

    private func receive(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.receiving[id]?.connection === connection else { return }
            let limit = Wire.maximumFrameBytes + Wire.VideoFrame.recoveryHeaderBytes
            if let data, !data.isEmpty {
                guard data.count <= limit - (self.receiving[id]?.bytes.count ?? 0) else { self.discard(id); return }
                self.receiving[id]?.bytes.append(data)
                self.onActivity()
            }
            if complete || error != nil {
                let bytes = self.receiving[id]?.bytes
                self.discard(id)
                if complete, error == nil, let bytes, let frame = try? Wire.VideoFrame(recoveryRecord: bytes) {
                    self.onFrame(frame)
                }
            } else { self.receive(connection, id: id) }
        }
    }

    private func discard(_ id: ObjectIdentifier) {
        guard let transfer = receiving.removeValue(forKey: id) else { return }
        transfer.connection.stateUpdateHandler = nil
        transfer.connection.cancel()
    }
}
