import Foundation
import Logging
import MobileCore
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Who holds the Device Hub lock and what they changed, so a later holder can undo a selection an
/// earlier holder left behind because it was killed or could not put it back.
///
/// This is an on-disk interchange format read by every tool that drives Device Hub: keep the field
/// names and ISO-8601 dates stable.
public struct DeviceHubOwnerRecord: Codable, Sendable, Equatable {
    /// The holder's process id.
    public var pid: Int32
    /// When the holder took the lock.
    public var startedAt: Date
    /// The UDID of the device whose selection the holder must undo: the one it works on, or, while a
    /// selection an earlier holder left behind is still to be put back, that holder's device.
    public var device: String
    /// `main` or `compact`, once known.
    public var window: String?
    /// The UDID that was selected before the holder changed the selection; `nil` when nothing was
    /// selected or the selection was not changed.
    public var previousSelection: String?

    /// Creates a record.
    public init(pid: Int32, startedAt: Date, device: String, window: String? = nil, previousSelection: String? = nil) {
        self.pid = pid
        self.startedAt = startedAt
        self.device = device
        self.window = window
        self.previousSelection = previousSelection
    }

    enum CodingKeys: String, CodingKey {
        case pid
        case startedAt = "started_at"
        case device
        case window
        case previousSelection = "previous_selection"
    }
}

/// The host-wide lock around a Device Hub session.
///
/// One Device Hub window serves every process of a login, so selecting a device, pressing, reading
/// back and restoring must not interleave. The lock is `flock` on a file: the kernel drops it when
/// the holder dies, so there is never a stale owner to take over. The lock file is never removed.
///
/// `flock` locks belong to an open file description, so a second acquirer in the same process waits
/// like one in another process.
public final class DeviceHubLock: Sendable {
    /// The lock file's name in its directory.
    public static let lockFileName = "device-hub.lock"
    /// The owner record's name in its directory.
    public static let ownerFileName = "device-hub.owner.json"

    /// The directory every tool on this login shares: `~/.amoo`, where device claims also live.
    ///
    /// It is under the home directory, not `$TMPDIR`, because sessions started with their own
    /// `TMPDIR` must still see each other's lock.
    public static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".amoo", isDirectory: true)
    }

    /// The directory holding the lock and owner files.
    public let directory: URL
    /// How long acquiring waited.
    public let waitedSeconds: Double
    /// An owner record found when the lock was taken. The lock was free, so its writer was killed or
    /// kept the record for the next holder; see ``release(keepingOwnerRecord:)``.
    public let leftover: DeviceHubOwnerRecord?

    private let descriptor: Mutex<Int32>
    private let logger = Logger.forType(DeviceHubLock.self)

    private init(directory: URL, descriptor: Int32, waitedSeconds: Double, leftover: DeviceHubOwnerRecord?) {
        self.directory = directory
        self.descriptor = Mutex(descriptor)
        self.waitedSeconds = waitedSeconds
        self.leftover = leftover
    }

    var ownerURL: URL { directory.appendingPathComponent(Self.ownerFileName) }

    /// Takes the lock, polling every `pollInterval` for at most `wait`.
    ///
    /// - Throws: ``DeviceHubError/busy(ownerPID:waitedSeconds:)`` when another holder keeps it past
    ///   `wait`, with the pid from its owner record; a `POSIXError` when the file cannot be opened.
    public static func acquire(
        directory: URL,
        wait: Duration,
        pollInterval: Duration = .milliseconds(100),
        clock: AutomationClock
    ) async throws -> DeviceHubLock {
        let logger = Logger.forType(DeviceHubLock.self)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(lockFileName).path
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let started = clock.now()
        let deadline = started.addingTimeInterval(wait.timeInterval)
        logger.debug("Waiting for the Device Hub lock", metadata: ["wait_s": "\(wait.timeInterval)"])
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EINTR else {
                close(file)
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            if clock.now() >= deadline {
                close(file)
                let waited = clock.now().timeIntervalSince(started)
                let owner = readOwner(at: directory.appendingPathComponent(ownerFileName))
                logger.info("Device Hub lock busy", metadata: ["owner_pid": "\(owner?.pid ?? -1)", "waited_s": "\(waited)"])
                throw DeviceHubError.busy(ownerPID: owner?.pid, waitedSeconds: waited)
            }
            do {
                try await clock.sleep(pollInterval)
            } catch {
                close(file)
                throw error
            }
        }
        let waited = clock.now().timeIntervalSince(started)
        let leftover = readOwner(at: directory.appendingPathComponent(ownerFileName))
        logger.debug("Took the Device Hub lock", metadata: ["waited_s": "\(waited)", "leftover": "\(leftover != nil)"])
        return DeviceHubLock(directory: directory, descriptor: file, waitedSeconds: waited, leftover: leftover)
    }

    /// Replaces the owner record, atomically.
    public func writeOwner(_ record: DeviceHubOwnerRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try data.write(to: ownerURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ownerURL.path)
    }

    /// Removes the owner record, then releases the lock. Safe to call more than once.
    public func release() {
        release(keepingOwnerRecord: false)
    }

    /// Releases the lock. With `keepingOwnerRecord`, the owner record stays for the next holder to
    /// find as ``leftover``, so it can put back a selection this one could not. Safe to call more
    /// than once; only the first call has an effect.
    public func release(keepingOwnerRecord: Bool) {
        descriptor.withLock { file in
            guard file >= 0 else { return }
            if !keepingOwnerRecord { removeOwner() }
            _ = flock(file, LOCK_UN)
            close(file)
            file = -1
        }
    }

    private func removeOwner() {
        do {
            try FileManager.default.removeItem(at: ownerURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            logger.debug("No Device Hub owner record to remove")
        } catch {
            logger.error("Could not remove the Device Hub owner record", metadata: ["error": "\(error)"])
        }
    }

    deinit { release() }

    /// The owner record at `url`, or `nil` when there is none or it cannot be read.
    static func readOwner(at url: URL) -> DeviceHubOwnerRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DeviceHubOwnerRecord.self, from: data)
    }
}
