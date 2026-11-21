import Darwin
import Foundation

struct AuthenticationOperationLock {
    private static let inProcessLock = NSLock()
    private static var heldPaths: Set<String> = []

    let url: URL

    init(url: URL = AppPaths.standard.authenticationLockFile) {
        self.url = url
    }

    func tryAcquire() throws -> AuthenticationOperationLease? {
        try prepareParentDirectory(url.deletingLastPathComponent())
        try SecurePersistence.rejectSymbolicLink(at: url, allowMissing: true)

        let standardizedPath = url.standardizedFileURL.path
        guard Self.claimInProcess(standardizedPath) else { return nil }

        let descriptor = url.path.withCString {
            Darwin.open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        }
        guard descriptor >= 0 else {
            Self.releaseInProcess(standardizedPath)
            throw posixError("open")
        }
        _ = Darwin.fchmod(descriptor, S_IRUSR | S_IWUSR)

        var lock = lockDescription(type: F_WRLCK)
        guard Darwin.fcntl(descriptor, F_SETLK, &lock) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            Self.releaseInProcess(standardizedPath)
            if code == EACCES || code == EAGAIN { return nil }
            throw posixError("fcntl lock", code: code)
        }
        return AuthenticationOperationLease(
            descriptor: descriptor,
            onRelease: { Self.releaseInProcess(standardizedPath) }
        )
    }

    private static func claimInProcess(_ path: String) -> Bool {
        inProcessLock.lock()
        defer { inProcessLock.unlock() }
        return heldPaths.insert(path).inserted
    }

    private static func releaseInProcess(_ path: String) {
        inProcessLock.lock()
        heldPaths.remove(path)
        inProcessLock.unlock()
    }

    private func prepareParentDirectory(_ parent: URL) throws {
        let path = parent.standardizedFileURL.path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw posixError("parent directory is not a regular directory", code: ELOOP)
            }
            _ = Darwin.chmod(path, S_IRWXU)
        } else if errno == ENOENT {
            try SecurePersistence.prepareDirectory(parent)
        } else {
            throw posixError("lstat")
        }
    }

    private func lockDescription(type: Int32) -> Darwin.flock {
        var lock = Darwin.flock()
        lock.l_start = 0
        lock.l_len = 0
        lock.l_pid = 0
        lock.l_type = Int16(type)
        lock.l_whence = Int16(SEEK_SET)
        return lock
    }

    private func posixError(_ operation: String, code: Int32 = errno) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSLocalizedDescriptionKey: "\(operation) \(url.path): \(String(cString: strerror(code)))",
                NSFilePathErrorKey: url.path,
            ]
        )
    }
}
final class AuthenticationOperationLease {
    private var descriptor: Int32
    private var onRelease: (() -> Void)?

    init(descriptor: Int32, onRelease: (() -> Void)? = nil) {
        self.descriptor = descriptor
        self.onRelease = onRelease
    }

    deinit { release() }

    func release() {
        guard descriptor >= 0 else { return }
        var unlock = Darwin.flock()
        unlock.l_start = 0
        unlock.l_len = 0
        unlock.l_pid = 0
        unlock.l_type = Int16(F_UNLCK)
        unlock.l_whence = Int16(SEEK_SET)
        _ = Darwin.fcntl(descriptor, F_SETLK, &unlock)
        _ = Darwin.close(descriptor)
        descriptor = -1
        let callback = onRelease
        onRelease = nil
        callback?()
    }
}
