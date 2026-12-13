import Darwin
import Foundation

/// OpenSSH's LocalCommand runs after authentication. A receipt is valid only
/// for the same live system ssh process, including its start time and UID.
public struct DeviceSSHSession: Codable, Equatable, Sendable {
    public let id: UUID
    public let entry: UUID
    public let device: UUID
    public let connectedAt: Date
    fileprivate let pid: pid_t
    private let startSeconds: UInt64
    private let startMicroseconds: UInt64

    private static func identity(_ pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var executable = [CChar](repeating: 0, count: 4096)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_start_tvsec > 0,
              proc_pidpath(pid, &executable, UInt32(executable.count)) > 0,
              String(cString: executable) == "/usr/bin/ssh" else { return nil }
        return info
    }

    fileprivate static func folder(_ environment: StorageEnvironment) -> URL {
        environment.rootDirectory.appendingPathComponent("ActiveSSH", isDirectory: true)
    }

    public static func authenticated(entry: UUID, device: UUID, parent: pid_t, in environment: StorageEnvironment) throws {
        guard getppid() == parent, let info = identity(parent) else { throw DeviceSSHAccess.Failure.unavailable }
        let session = Self(id: UUID(), entry: entry, device: device, connectedAt: Date(), pid: parent,
                           startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        let dir = folder(environment)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try dir.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
            throw DeviceSSHAccess.Failure.unavailable
        }
        let file = dir.appendingPathComponent(session.id.uuidString)
        try JSONEncoder().encode(session).write(to: file, options: .atomic)
    }

    public static func active(in environment: StorageEnvironment) -> [Self] {
        let folder = folder(environment)
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { file -> Self? in
            guard let id = UUID(uuidString: file.lastPathComponent),
                  let metadata = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  metadata.isRegularFile == true, metadata.isSymbolicLink != true, (metadata.fileSize ?? 0) <= 4096,
                  let bytes = try? Data(contentsOf: file),
                  let session = try? JSONDecoder().decode(Self.self, from: bytes), session.id == id else { return nil }
            guard let info = identity(session.pid), info.pbi_start_tvsec == session.startSeconds,
                  info.pbi_start_tvusec == session.startMicroseconds else {
                if kill(session.pid, 0) != 0 && errno == ESRCH { try? FileManager.default.removeItem(at: file) }
                return nil
            }
            return session
        }.sorted { $0.connectedAt < $1.connectedAt }
    }
}

extension DeviceSSHSession {
    /// Watch local receipts and process exits, independent of window occlusion.
    /// Registration happens before the first sample so a concurrent login is not lost.
    public static func changes(in storage: StorageEnvironment) -> AsyncStream<[Self]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observer = SSHSessionObserver(storage, continuation)
            continuation.onTermination = { _ in observer.stop() }
            observer.start()
        }
    }
}

/// All mutable observation state lives on a single serial queue.
private final class SSHSessionObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blocks.device.ssh.events", qos: .utility)
    private let storage: StorageEnvironment
    private let output: AsyncStream<[DeviceSSHSession]>.Continuation
    private var directory: DispatchSourceFileSystemObject?
    private var exits: [UUID: DispatchSourceProcess] = [:]
    private var stopped = false

    init(_ storage: StorageEnvironment, _ output: AsyncStream<[DeviceSSHSession]>.Continuation) {
        self.storage = storage
        self.output = output
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            let folder = DeviceSSHSession.folder(storage)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(folder.path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { output.finish(); return }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in self?.refresh() }
            directory = source
            source.activate()
            refresh()
        }
    }

    private func refresh() {
        guard !stopped else { return }
        let sessions = DeviceSSHSession.active(in: storage)
        let current = Set(sessions.map(\.id))
        for id in Set(exits.keys).subtracting(current) { exits.removeValue(forKey: id)?.cancel() }
        for session in sessions where exits[session.id] == nil {
            let source = DispatchSource.makeProcessSource(identifier: session.pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in self?.refresh() }
            // A short command may have exited while its receipt was being read.
            source.setRegistrationHandler { [weak self] in self?.refresh() }
            exits[session.id] = source
            source.activate()
        }
        output.yield(sessions)
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            directory?.cancel()
            directory = nil
            for source in exits.values { source.cancel() }
            exits.removeAll()
        }
    }
}
