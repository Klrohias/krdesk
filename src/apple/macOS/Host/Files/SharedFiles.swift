import Darwin
import Foundation
import KRDeskCore

struct SharedFiles: Sendable {
    let root: URL

    private static let pageSize = 128
    private static let temporaryPrefix = ".krdesk-upload-"

    private struct Failure: Error {
        let status: KRFiles_FileResponse.Status
        init(_ status: KRFiles_FileResponse.Status) { self.status = status }
    }

    func serve(_ stream: ServiceStream) async throws {
        do {
            let request: KRFiles_FileRequest = try await stream.receive()
            guard request.path.count <= 64, request.path.allSatisfy(Self.validName) else {
                throw Failure(.invalidRequest)
            }
            switch request.operation {
            case .list:
                guard request.afterName.isEmpty || Self.validName(request.afterName) else { throw Failure(.invalidRequest) }
                try await stream.expectEnd()
                try await stream.send(list(path: request.path, after: request.afterName), finished: true)
            case .download:
                try await stream.expectEnd()
                try await download(request.path, to: stream)
            case .upload:
                guard request.hasSize, request.size <= UInt64(Int64.max) else { throw Failure(.invalidRequest) }
                try await upload(request.path, size: request.size, from: stream)
            default:
                throw Failure(.invalidRequest)
            }
        } catch let failure as Failure {
            try await stream.send(response(failure.status), finished: true)
        }
    }

    private func list(path: [String], after: String) throws -> KRFiles_FileResponse {
        let fd = try directory(path)
        guard let directory = fdopendir(fd) else {
            Darwin.close(fd)
            throw Failure(.ioError)
        }
        defer { closedir(directory) }
        var entries: [KRFiles_FileEntry] = []
        func ordered(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
        while let item = readdir(directory) {
            let count = Int(item.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &item.pointee.d_name, {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }), Self.validName(name), after.isEmpty || ordered(after, name) else { continue }
            let index = entries.firstIndex { ordered(name, $0.name) } ?? entries.endIndex
            guard index <= Self.pageSize else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG else { continue }
            entries.insert(.with {
                $0.name = name
                $0.directory = type == S_IFDIR
                $0.size = type == S_IFREG ? UInt64(max(0, info.st_size)) : 0
            }, at: index)
            if entries.count > Self.pageSize + 1 { entries.removeLast() }
        }
        let next = entries.count > Self.pageSize
        if next { entries.removeLast() }
        return .with {
            $0.status = .ok
            $0.entries = entries
            if next, let last = entries.last { $0.nextPage = last.name }
        }
    }

    private func download(_ path: [String], to stream: ServiceStream) async throws {
        guard let name = path.last else { throw Failure(.invalidRequest) }
        let parent = try directory(path.dropLast())
        defer { Darwin.close(parent) }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(.notFound) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure(.notFound) }
        var remaining = UInt64(max(0, info.st_size))
        try await stream.send(KRFiles_FileResponse.with { message in
            message.status = .ok
            message.size = remaining
        })
        while remaining > 0 {
            let length = Int(min(remaining, UInt64(ServiceStream.chunkSize)))
            guard let bytes = try input.read(upToCount: length), !bytes.isEmpty else { throw Wire.Error.badLength }
            try await stream.write(bytes)
            remaining -= UInt64(bytes.count)
        }
        try await stream.write(Data(), finished: true)
    }

    private func upload(_ path: [String], size: UInt64, from stream: ServiceStream) async throws {
        guard let name = path.last else { throw Failure(.invalidRequest) }
        let parent = try directory(path.dropLast())
        defer { Darwin.close(parent) }
        var existing = stat()
        if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw Failure(.alreadyExists) }
        guard errno == ENOENT else { throw Failure(.ioError) }

        let temporary = Self.temporaryPrefix + UUID().uuidString
        let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure(.ioError) }
        defer { unlinkat(parent, temporary, 0) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try await stream.send(response(.ok))
        var remaining = size
        do {
            while remaining > 0 {
                let length = Int(min(remaining, UInt64(ServiceStream.chunkSize)))
                try output.write(contentsOf: await stream.read(length))
                remaining -= UInt64(length)
            }
            try await stream.expectEnd()
            try output.synchronize()
            try output.close()
        } catch is CocoaError {
            throw Failure(.ioError)
        }
        try Task.checkCancellation()
        // Publish the completed file atomically without replacing an existing destination.
        guard linkat(parent, temporary, parent, name, 0) == 0 else {
            throw Failure(errno == EEXIST ? .alreadyExists : .ioError)
        }
        try await stream.send(response(.ok), finished: true)
    }

    private func directory<C: Collection>(_ path: C) throws -> Int32 where C.Element == String {
        var fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(.unavailable) }
        for component in path {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(fd)
            guard next >= 0 else { throw Failure(.notFound) }
            fd = next
        }
        return fd
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
            !name.lowercased().hasPrefix(temporaryPrefix) && !name.contains("/") && !name.utf8.contains(0)
    }

    private func response(_ status: KRFiles_FileResponse.Status) -> KRFiles_FileResponse {
        .with { $0.status = status }
    }
}
