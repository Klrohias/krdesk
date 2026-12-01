import Foundation
import KRDeskCore
import Network
import os

/// The bounded, lossy channels of one QUIC connection.
final class QUICDatagrams: @unchecked Sendable {
    private let queue: DispatchQueue
    private let host: Bool
    private let connection: NWConnection
    private let onReady: () -> Void
    private let onPacket: (Data) -> Void
    private let onFailure: (Error) -> Void
    private let videoSlots = DispatchSemaphore(value: 3)
    private let audioSlots = DispatchSemaphore(value: 8)
    private let pointerSlots = DispatchSemaphore(value: 2)
    private var budget = Wire.maximumDatagramBytes
    private var ready = false
    private var closed = false

    init(_ connection: NWConnection, queue: DispatchQueue, host: Bool, ready: @escaping () -> Void,
         packet: @escaping (Data) -> Void, failure: @escaping (Error) -> Void) {
        self.connection = connection
        self.queue = queue
        self.host = host
        onReady = ready
        onPacket = packet
        onFailure = failure
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.start(queue: queue)
    }

    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool {
        guard host, videoSlots.wait(timeout: .now()) == .success else { return false }
        queue.async { [self] in
            guard ready, !closed, let packets = try? Wire.Fragment.packetize(frame, limit: budget, fec: fec) else {
                videoSlots.signal()
                rejected()
                return
            }
            let batch = DispatchGroup()
            let failed = OSAllocatedUnfairLock(initialState: false)
            let context = NWConnection.ContentContext(identifier: "video", expiration: 50, priority: 0.4)
            for packet in packets {
                batch.enter()
                connection.send(content: packet, contentContext: context, completion: .contentProcessed { error in
                    if error != nil { failed.withLock { $0 = true } }
                    batch.leave()
                })
            }
            batch.notify(queue: queue) { [videoSlots] in
                videoSlots.signal()
                if failed.withLock({ $0 }) { rejected() }
            }
        }
        return true
    }

    func sendAudio(_ packet: Wire.AudioPacket) {
        guard host else { return }
        send(packet.datagram, context: .init(identifier: "audio", expiration: 45, priority: 0.85), slots: audioSlots)
    }

    func sendPointer(_ point: Wire.Pointer) {
        guard !host else { return }
        send(point.datagram, context: .init(identifier: "pointer", expiration: 25, priority: 0.95), slots: pointerSlots)
    }

    func cancel() {
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func send(_ bytes: Data, context: NWConnection.ContentContext, slots: DispatchSemaphore) {
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            guard ready, !closed, bytes.count <= budget else { slots.signal(); return }
            connection.send(content: bytes, contentContext: context, completion: .contentProcessed { _ in slots.signal() })
        }
    }

    private func stateChanged(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready where !ready:
            let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
            if let size = metadata?.usableDatagramFrameSize {
                guard size >= Wire.Fragment.headerBytes + 256 else { onFailure(QUICError.datagrams); return }
                budget = min(Wire.maximumDatagramBytes, size)
            }
            ready = true
            // The dialer's initial DATAGRAM flow is delivered by NWConnectionGroup.
            if host { receive() }
            onReady()
        case .failed(let error): onFailure(QUICError.setup("QUIC 数据报通道", error))
        case .cancelled: onFailure(QUICError.disconnected)
        default: break
        }
    }

    private func receive() {
        connection.receiveMessage { [weak self] bytes, _, _, error in
            guard let self, !self.closed else { return }
            if let error { self.onFailure(QUICError.setup("QUIC 数据报通道", error)); return }
            if let bytes { self.onPacket(bytes) }
            self.receive()
        }
    }
}
