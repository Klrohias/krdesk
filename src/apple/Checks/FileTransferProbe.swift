import CryptoKit
import Foundation
import KRDeskCore
import os

@main
struct FileTransferProbe {
    static func main() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "krdesk-files-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appending(path: "share")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let shared = SharedFiles(root: root)
        let input = base.appending(path: "example.bin")
        let output = base.appending(path: "download.bin")
        let payload = Data((0..<300_123).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: input)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "outside"), withDestinationURL: input)
        for index in 0..<130 {
            try Data().write(to: root.appending(path: "empty-\(index)"))
        }

        let connections = OSAllocatedUnfairLock(initialState: [UUID: any SessionConnection]())
        let listening = DispatchSemaphore(value: 0)
        let identity = try DeviceIdentity.make(P256.Signing.PrivateKey())
        let port = UInt16.random(in: 49_152...65_535)
        let listener = try QUICListener(port: port, identity: identity, bindHost: "127.0.0.1", accepted: { link in
            let id = UUID()
            connections.withLock { $0[id] = link }
            link.closed = { _ in connections.withLock { $0[id] = nil } }
            link.control = { [weak link] record in
                switch record.type {
                case .hello:
                    guard let hello = try? record.decode(Wire.Hello.self), hello.primaryService == .files else { return }
                    var welcome = Wire.Welcome()
                    welcome.primaryService = .files
                    welcome.services = [.files]
                    link?.send(.welcome, welcome)
                case .authenticate:
                    guard (try? record.decode(Wire.Authentication.self).code) == "probe" else { return }
                    link?.registerServices([.files: shared.serve])
                    link?.send(.authResult, Wire.Reply(.accepted))
                default: break
                }
            }
            link.start()
        }, state: { state in
            if case .ready = state { listening.signal() }
        })
        defer { listener.stop() }
        guard await wait(listening) else { throw QUICError.timeout }
        let link = try QUICLink(host: "127.0.0.1", port: port, pin: identity.pin)
        defer { link.stop() }
        let welcomed = DispatchSemaphore(value: 0)
        let authenticated = DispatchSemaphore(value: 0)
        link.ready = { [weak link] in
            var hello = Wire.Hello()
            hello.primaryService = .files
            hello.services = [.files]
            link?.send(.hello, hello)
        }
        link.control = { record in
            switch record.type {
            case .welcome:
                guard (try? record.decode(Wire.Welcome.self).primaryService) == .files else { return }
                welcomed.signal()
            case .authResult:
                if (try? record.decode(Wire.Reply.self).result) == .accepted { authenticated.signal() }
            default: break
            }
        }
        link.start()
        guard await wait(welcomed) else { throw QUICError.timeout }
        let client = FileTransferClient(connection: link)
        do {
            _ = try await client.list([])
            throw Wire.Error.badMessage
        } catch Wire.Error.badMessage {
            throw Wire.Error.badMessage
        } catch {
            print("Verified that a service stream cannot access the folder before authentication.")
        }
        link.send(.authenticate, Wire.Authentication(code: "probe"))
        guard await wait(authenticated) else { throw QUICError.timeout }

        let first = try await client.list([])
        let second = try await client.list([], after: first.nextPage)
        guard first.entries.count == 128, second.entries.count == 2, second.nextPage.isEmpty else {
            throw Wire.Error.badMessage
        }
        for _ in 0..<8 { _ = try await client.list([]) }
        print("Verified pagination and stream credit across ten file operations.")

        try await client.download(["empty-0"], to: output) { _, _ in }
        guard try Data(contentsOf: output).isEmpty else { throw Wire.Error.badLength }
        try await client.upload(input, into: []) { _, _ in }
        try await client.download(["example.bin"], to: output) { _, _ in }
        guard try Data(contentsOf: output) == payload else { throw Wire.Error.badLength }
        print("Verified zero-byte download and byte-for-byte upload and download.")

        try await expect(.alreadyExists) { try await client.upload(input, into: []) { _, _ in } }
        try await expect(.notFound) { try await client.download(["outside"], to: output) { _, _ in } }
        try await expect(.invalidRequest) { _ = try await client.list([".."]) }

        let stream = try await link.openService(.files)
        try await stream.send(KRFiles_FileRequest.with {
            $0.operation = .upload
            $0.path = ["truncated"]
            $0.size = 2
        })
        let header: KRFiles_FileResponse = try await stream.receive()
        guard header.status == .ok else { throw Wire.Error.badMessage }
        try await stream.write(Data([0x01]), finished: true)
        do {
            let _: KRFiles_FileResponse = try await stream.receive()
            throw Wire.Error.badMessage
        } catch Wire.Error.badMessage {
            throw Wire.Error.badMessage
        } catch {
            stream.close()
        }
        _ = try await client.list([])
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard !names.contains("truncated"), !names.contains(where: { $0.hasPrefix(".krdesk-upload-") }) else {
            throw Wire.Error.badMessage
        }
        print("Verified rejection of duplicate paths, traversal, symlinks and incomplete uploads.")
    }

    private static func wait(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: signal.wait(timeout: .now() + 5) == .success)
            }
        }
    }

    private static func expect(_ status: KRFiles_FileResponse.Status, _ operation: @Sendable () async throws -> Void) async throws {
        do {
            try await operation()
            throw Wire.Error.badMessage
        } catch let error as FileTransferClient.Failure where error.status == status {}
    }
}
