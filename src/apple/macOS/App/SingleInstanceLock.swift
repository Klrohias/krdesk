import Darwin
import Foundation
import OSLog

final class SingleInstanceLock: Sendable {
    private static let processLock: SingleInstanceLock = {
        do {
            guard let lock = try SingleInstanceLock() else { exit(EXIT_SUCCESS) }
            return lock
        } catch {
            Logger(subsystem: "com.klrotech.krdesk", category: "Launch")
                .error("Unable to acquire the application instance lock: \(error.localizedDescription, privacy: .public)")
            exit(EXIT_FAILURE)
        }
    }()

    static func enforce() {
        _ = processLock
    }

    private let descriptor: Int32

    private init?() throws {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        let directory = support.appending(path: "com.klrotech.krdesk", directoryHint: .isDirectory)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockFile = directory.appending(path: "instance.lock", directoryHint: .notDirectory)
        let handle = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard handle >= 0 else { throw Self.systemError(errno) }

        while flock(handle, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if failure == EINTR { continue }
            close(handle)
            if failure == EWOULDBLOCK { return nil }
            throw Self.systemError(failure)
        }
        descriptor = handle
    }

    deinit { close(descriptor) }

    private static func systemError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}
