import Foundation
import KRDeskCore
import Network
import os

/// The connection queue owns the flow. Producers reserve capacity before scheduling work on it.
final class DatagramChannel: @unchecked Sendable {
    private let videoSlots = DispatchSemaphore(value: 3)
    private let audioSlots = DispatchSemaphore(value: 8)
    private let pointerSlots = DispatchSemaphore(value: 2)
    private var flow: NWConnection?
    private var payloadLimit: Int?

    func attach(_ connection: NWConnection, queue: DispatchQueue, receive: (@Sendable (Data) -> Void)?,
                ready: @escaping @Sendable () -> Void, failure: @escaping @Sendable (Error) -> Void) {
        flow = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.flow === connection else { return }
            switch state {
            case .ready where self.payloadLimit == nil:
                let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                let limit = min(Wire.maximumDatagramBytes, metadata?.usableDatagramFrameSize ?? 0)
                guard limit >= Wire.Fragment.headerBytes + 256 else { failure(QUICError.datagrams); return }
                self.payloadLimit = limit
                if let receive { self.read(connection, deliver: receive, failure: failure) }
                ready()
            case .failed(let error): failure(error)
            case .cancelled: failure(QUICError.disconnected)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, queue: DispatchQueue,
                   rejected: @escaping @Sendable () -> Void) -> Bool {
        guard videoSlots.wait(timeout: .now()) == .success else { return false }
        queue.async { [self] in
            guard let flow, let payloadLimit, let packets = try? Wire.Fragment.packetize(frame, limit: payloadLimit, fec: fec) else {
                videoSlots.signal()
                rejected()
                return
            }
            let batch = DispatchGroup()
            let failed = OSAllocatedUnfairLock(initialState: false)
            let context = NWConnection.ContentContext(identifier: "video", expiration: 50, priority: 0.4)
            flow.batch {
                for packet in packets {
                    batch.enter()
                    flow.send(content: packet, contentContext: context, completion: .contentProcessed { error in
                        if error != nil { failed.withLock { $0 = true } }
                        batch.leave()
                    })
                }
            }
            batch.notify(queue: queue) { [videoSlots] in
                videoSlots.signal()
                if failed.withLock({ $0 }) { rejected() }
            }
        }
        return true
    }

    func sendAudio(_ bytes: Data, queue: DispatchQueue) {
        send(bytes, context: .init(identifier: "audio", expiration: 45, priority: 0.85), slots: audioSlots, queue: queue)
    }

    func sendPointer(_ bytes: Data, queue: DispatchQueue) {
        send(bytes, context: .init(identifier: "pointer", expiration: 25, priority: 0.95), slots: pointerSlots, queue: queue)
    }

    func close() {
        flow?.stateUpdateHandler = nil
        flow?.cancel()
        flow = nil
        payloadLimit = nil
    }

    private func send(_ bytes: Data, context: NWConnection.ContentContext, slots: DispatchSemaphore, queue: DispatchQueue) {
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            guard let flow, let payloadLimit, bytes.count <= payloadLimit else { slots.signal(); return }
            flow.send(content: bytes, contentContext: context, completion: .contentProcessed { _ in slots.signal() })
        }
    }

    private func read(_ connection: NWConnection, deliver: @escaping @Sendable (Data) -> Void,
                      failure: @escaping @Sendable (Error) -> Void) {
        connection.receiveMessage { [weak self, weak connection] bytes, _, _, error in
            guard let self, let connection, self.flow === connection else { return }
            if let error { failure(error); return }
            if let bytes { deliver(bytes) }
            self.read(connection, deliver: deliver, failure: failure)
        }
    }
}
