import Foundation
import KRDeskCore
import Network
import SwiftProtobuf

typealias ServiceHandler = @Sendable (ServiceStream) async throws -> Void

/// One QUIC stream, with bounded records and separate read and write shutdown.
final class ServiceStream: @unchecked Sendable {
    static let chunkSize = 64 * 1024
    private static let preface = Data("KRS1".utf8)
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let ended: @Sendable (Bool) -> Void
    private var closed = false
    private var peerFinished = false
    private var idle: DispatchWorkItem?

    init(_ connection: NWConnection, queue: DispatchQueue, ended: @escaping @Sendable (Bool) -> Void) {
        self.connection = connection
        self.queue = queue
        self.ended = ended
    }

    func open(_ service: KRService_Service) async throws {
        try await write(Self.preface)
        try await send(KRService_ServiceOpen.with { $0.service = service })
    }

    func readService() async throws -> KRService_Service {
        guard try await read(Self.preface.count) == Self.preface else { throw Wire.Error.badMessage }
        let header: KRService_ServiceOpen = try await receive()
        return header.service
    }

    func send<M: SwiftProtobuf.Message>(_ message: M, finished: Bool = false) async throws {
        let body = try message.serializedData()
        guard body.count <= Self.chunkSize else { throw Wire.Error.badLength }
        var length = UInt32(body.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        try await write(header + body, finished: finished)
    }

    func receive<M: SwiftProtobuf.Message>() async throws -> M {
        let header = try await read(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count <= Self.chunkSize else { throw Wire.Error.badLength }
        return try M(serializedBytes: await read(count))
    }

    func read(_ count: Int) async throws -> Data {
        guard (0...Self.chunkSize).contains(count) else { throw Wire.Error.badLength }
        if count == 0 { return Data() }
        let result = try await readFromNetwork(count)
        guard result.count == count else { throw Wire.Error.badLength }
        return result
    }

    func expectEnd() async throws {
        guard try await readFromNetwork(1).isEmpty else { throw Wire.Error.badLength }
    }

    private func readFromNetwork(_ count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: QUICError.disconnected); return }
                    guard !self.peerFinished else { continuation.resume(returning: Data()); return }
                    self.resetIdle()
                    self.connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, finished, error in
                        self.peerFinished = finished
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: data ?? Data()) }
                    }
                }
            }
        } onCancel: {
            self.close()
        }
    }

    func write(_ data: Data, finished: Bool = false) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: QUICError.disconnected); return }
                    self.resetIdle()
                    self.connection.send(content: data.isEmpty ? nil : data,
                                         contentContext: finished ? .finalMessage : .defaultMessage,
                                         isComplete: true, completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                }
            }
        } onCancel: {
            self.close()
        }
    }

    func close(success: Bool = false) {
        queue.async { self.end(success: success) }
    }

    private func end(success: Bool) {
        guard !closed else { return }
        closed = true
        idle?.cancel()
        idle = nil
        if !success { connection.cancel() }
        ended(success)
    }

    private func resetIdle() {
        idle?.cancel()
        let deadline = DispatchWorkItem { [weak self] in self?.end(success: false) }
        idle = deadline
        queue.asyncAfter(deadline: .now() + .seconds(30), execute: deadline)
    }
}
