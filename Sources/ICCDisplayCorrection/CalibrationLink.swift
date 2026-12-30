import AppKit
import Darwin

enum CalibrationCommand: Codable {
    case start(display: String, filterLevel: Int)
    case preview(String), commit(String), cancel
}

/// A single local stream carries a measurement session. The menu app drops
/// its temporary overlay on EOF, including when the calibration app crashes.
enum CalibrationLink {
    static let menuID = "local.icc-display-correction"
    static let companionID = "local.icc-display-correction.calibration"
    static let preparing = "The menu app is preparing this display. Wait for setup to finish and try again."
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/3D LUT Display Correction", isDirectory: true)
    static let sessions = support.appendingPathComponent("HDR Calibrations", isDirectory: true)

    static func endpoint(pid: pid_t) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("hdrlut-\(pid).sock").path
    }

    static func open(pid: pid_t, server: Bool) throws -> Int32 {
        let path = endpoint(pid: pid)
        var address = sockaddr_un()
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(size)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw DisplayIssue("The system’s temporary folder path is too long for the calibration connection.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        if server { unlink(path) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                server ? Darwin.bind(fd, $0, socklen_t(size)) : Darwin.connect(fd, $0, socklen_t(size))
            }
        }
        guard result == 0, !server || (chmod(path, 0o600) == 0 && Darwin.listen(fd, 3) == 0) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        return fd
    }

    static func localPackage(_ path: String, display: String) throws -> URL {
        let base = sessions.appendingPathComponent(display, isDirectory: true).resolvingSymlinksInPath()
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        let folder = url.deletingLastPathComponent()
        guard url.pathExtension == "hdrlut", folder.deletingLastPathComponent().path == base.path,
              folder.lastPathComponent.hasPrefix("Session ") || folder.lastPathComponent.hasPrefix(".Measuring-")
        else { throw DisplayIssue("The calibration file is outside this display’s session.") }
        return url
    }
}

@MainActor
final class CalibrationChannel {
    var onMessage: ((Data) -> Void)?
    var onClose: (() -> Void)?
    private var source: DispatchSourceRead?
    private let fd: Int32
    private var buffer = Data()
    private let maxLength = 16_384

    init?(_ fd: Int32, peer: String, pid: pid_t? = nil) {
        var uid: uid_t = 0, gid: gid_t = 0, remote: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: remote))
        var flag: Int32 = 1
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &remote, &length) == 0,
              pid == nil || remote == pid,
              NSRunningApplication(processIdentifier: remote)?.bundleIdentifier == peer,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag))) == 0
        else { Darwin.close(fd); return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        self.fd = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        self.source = source
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    func send<T: Encodable>(_ message: T) {
        guard source != nil, var row = try? JSONEncoder().encode(message),
              row.count < maxLength else { close(); return }
        row.append(10)
        let count = row.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        // A truncated request must never be interpreted as a second command.
        if count != row.count { close() }
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { close(); return }
        buffer.append(contentsOf: bytes.prefix(count))
        while let end = buffer.firstIndex(of: 10), source != nil {
            guard buffer[..<end].count < maxLength else { close(); return }
            let row = buffer[..<end]
            buffer.removeSubrange(...end)
            onMessage?(row)
        }
        if buffer.count >= maxLength { close() }
    }

    func close() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        onClose?()
        onClose = nil
        onMessage = nil
    }

    deinit { source?.cancel() }
}
