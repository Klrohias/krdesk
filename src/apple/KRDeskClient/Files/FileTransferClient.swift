import Darwin
import Foundation
import KRDeskCore

struct FileTransferClient: Sendable {
    let connection: any SessionConnection

    typealias Progress = @Sendable (UInt64, UInt64) -> Void

    struct Failure: LocalizedError {
        let status: KRFiles_FileResponse.Status
        var errorDescription: String? {
            switch status {
            case .invalidRequest: "文件路径或请求无效。"
            case .notFound: "远程文件或文件夹已移动，或无法读取。"
            case .alreadyExists: "远程目录中已有同名文件。"
            case .unavailable: "对方的共享文件夹暂不可用。"
            case .ioError: "对方无法写入共享文件夹。"
            default: "远程端返回了无效的文件传输应答。"
            }
        }
    }

    func list(_ path: [String], after: String = "") async throws -> KRFiles_FileResponse {
        try await perform { stream in
            try await stream.send(KRFiles_FileRequest.with {
                $0.operation = .list
                $0.path = path
                $0.afterName = after
            }, finished: true)
            let response = try await reply(from: stream)
            try await stream.expectEnd()
            return response
        }
    }

    func upload(_ url: URL, into path: [String], progress: Progress) async throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var info = stat()
        guard fstat(input.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let size = UInt64(max(0, info.st_size))
        try await perform { stream in
            try await stream.send(KRFiles_FileRequest.with {
                $0.operation = .upload
                $0.path = path + [url.lastPathComponent]
                $0.size = size
            })
            _ = try await reply(from: stream)
            var sent: UInt64 = 0
            progress(0, size)
            while sent < size {
                try Task.checkCancellation()
                let length = Int(min(size - sent, UInt64(ServiceStream.chunkSize)))
                guard let bytes = try input.read(upToCount: length), !bytes.isEmpty else { throw Wire.Error.badLength }
                try await stream.write(bytes)
                sent += UInt64(bytes.count)
                progress(sent, size)
            }
            try await stream.write(Data(), finished: true)
            _ = try await reply(from: stream)
            try await stream.expectEnd()
        }
    }

    func download(_ path: [String], to url: URL, progress: Progress) async throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let temporary = url.deletingLastPathComponent().appending(path: ".krdesk-download-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: temporary)
        }

        try await perform { stream in
            try await stream.send(KRFiles_FileRequest.with {
                $0.operation = .download
                $0.path = path
            }, finished: true)
            let response = try await reply(from: stream)
            guard response.hasSize, response.size <= UInt64(Int64.max) else { throw Wire.Error.badLength }
            var received: UInt64 = 0
            progress(0, response.size)
            while received < response.size {
                try Task.checkCancellation()
                let length = Int(min(response.size - received, UInt64(ServiceStream.chunkSize)))
                let data = try await stream.read(length)
                try output.write(contentsOf: data)
                received += UInt64(data.count)
                progress(received, response.size)
            }
            try await stream.expectEnd()
        }
        try Task.checkCancellation()
        try output.synchronize()
        try output.close()
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func perform<Value>(_ operation: (ServiceStream) async throws -> Value) async throws -> Value {
        let stream = try await connection.openService(.files)
        do {
            let value = try await operation(stream)
            stream.close(success: true)
            return value
        } catch {
            stream.close()
            throw error
        }
    }

    private func reply(from stream: ServiceStream) async throws -> KRFiles_FileResponse {
        let reply: KRFiles_FileResponse = try await stream.receive()
        guard reply.status == .ok else { throw Failure(status: reply.status) }
        return reply
    }
}
