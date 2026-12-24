import Foundation
import Logging
import MobileCore
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A cooperative claim on one device, so concurrent tools and sessions stop driving each other's
/// simulators and emulators.
///
/// This is an on-disk interchange format shared by every tool that coordinates through the
/// same directory: field names, the lowercase platform, and ISO-8601 dates with fractional
/// seconds must stay stable.
public struct DeviceClaim: Codable, Equatable, Sendable {
    /// Stable identifier for this claim.
    public var id: String
    /// Device platform, encoded as its lowercase raw value.
    public var platform: MobilePlatform
    /// Simulator UDID or adb serial.
    public var deviceID: String
    /// Optional display name.
    public var deviceName: String?
    /// A port the holder serves on for this device, if any.
    public var port: Int?
    /// A long-lived process holding resources for this claim (e.g. a companion server). When it is gone the
    /// claim no longer blocks the device; see ``DeviceClaimStore/isAbandoned(_:)``.
    public var holderPID: Int32?
    /// Whether the claim's holder booted the device, so it may shut it down on release.
    public var bootedByLease: Bool
    /// Optional installed app identifier associated with the claim.
    public var appID: String?
    /// Free-form caller label shown to anyone refused.
    public var owner: String?
    /// Claim creation time.
    public var createdAt: Date
    /// Claim expiry time.
    public var expiresAt: Date

    /// Creates a claim record with the supplied identity and expiry.
    public init(
        id: String,
        platform: MobilePlatform,
        deviceID: String,
        deviceName: String? = nil,
        port: Int? = nil,
        holderPID: Int32? = nil,
        bootedByLease: Bool = false,
        appID: String? = nil,
        owner: String? = nil,
        createdAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.platform = platform
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.port = port
        self.holderPID = holderPID
        self.bootedByLease = bootedByLease
        self.appID = appID
        self.owner = owner
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    /// Whether this claim has expired at `now`.
    public func isExpired(at now: Date = Date()) -> Bool {
        now >= expiresAt
    }
}

/// What a caller presenting a claim id may do with a device.
public enum ClaimAccess: Equatable, Sendable {
    case free
    case owned(DeviceClaim)
    case claimedByOther(DeviceClaim)
}

/// One JSON file per device in a shared directory.
///
/// A claim stops blocking its device when it expires or when its holder process is gone. Reads never
/// modify anything: such a claim stays on disk until a caller that is taking the device
/// (``acquire(platform:deviceID:deviceName:owner:holderPID:now:)``, ``reapExpired(now:)``) retires it
/// under the device's ``DeviceSessionLock``, after running the consumer's `reaper` for whatever the
/// old holder left running.
public struct DeviceClaimStore: Sendable {
    public static let defaultTTL: TimeInterval = 60 * 60

    public let directory: URL
    public let ttl: TimeInterval
    /// Stops what the holder of an expired or abandoned claim left running, before the claim file is
    /// removed. Only the consumer knows what that is; `nil` leaves nothing to stop.
    ///
    /// It runs while the store holds the device's claim still, so a late renewal waits and then fails
    /// instead of keeping a claim whose processes were stopped. It must not write to the store for
    /// that same device, which would wait for itself.
    public let reaper: (@Sendable (DeviceClaim) -> Void)?
    private let logger = Logger.forType(DeviceClaimStore.self)

    /// Creates a store at `directory`; cooperating processes must use the same directory.
    public init(
        directory: URL,
        ttl: TimeInterval = Self.defaultTTL,
        reaper: (@Sendable (DeviceClaim) -> Void)? = nil
    ) {
        self.directory = directory
        self.ttl = ttl
        self.reaper = reaper
    }

    /// `$AMOO_LEASE_DIR`, else `~/.amoo/leases`: the directory existing tools already coordinate through.
    public static func sharedDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["AMOO_LEASE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".amoo/leases", isDirectory: true)
    }

    // MARK: - Reads (side-effect free)

    /// Active (unexpired) claims, oldest first.
    public func all(now: Date = Date()) -> [DeviceClaim] {
        stored().filter { !$0.isExpired(at: now) }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Every readable claim, including expired ones, for diagnostics.
    public func allIncludingExpired() -> [DeviceClaim] {
        stored().sorted { $0.createdAt < $1.createdAt }
    }

    /// The active claim for `deviceID`, or `nil` if it is absent or expired.
    public func claim(forDevice deviceID: String, now: Date = Date()) -> DeviceClaim? {
        read(fileURL(deviceID: deviceID)).flatMap { $0.isExpired(at: now) ? nil : $0 }
    }

    /// An active claim with this claim identifier, if present.
    public func claim(id: String, now: Date = Date()) -> DeviceClaim? {
        all(now: now).first { $0.id == id }
    }

    /// Whether the device is free, owned by `claimID`, or held by another claim. An abandoned claim
    /// reads as free to everyone but its owner.
    public func access(deviceID: String, presenting claimID: String?, now: Date = Date()) -> ClaimAccess {
        guard let claim = claim(forDevice: deviceID, now: now) else { return .free }
        if claim.id == claimID { return .owned(claim) }
        return isAbandoned(claim) ? .free : .claimedByOther(claim)
    }

    /// Whether the claim's holder process is gone, so nothing will renew or release it.
    ///
    /// `false` when the claim names no holder. A pid that another process has since taken counts as gone:
    /// the real holder was running when the claim file was last written, so one that started later is
    /// not it. Only meaningful on the host that wrote the claim.
    public func isAbandoned(_ claim: DeviceClaim) -> Bool {
        guard let pid = claim.holderPID, pid > 0 else { return false }
        guard ProcessIdentity.exists(pid) else { return true }
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL(deviceID: claim.deviceID).path)
        guard let written = attributes?[.modificationDate] as? Date, let started = ProcessIdentity.startTime(of: pid) else { return false }
        // Linux derives start times from a boot time in whole seconds.
        return started > written.addingTimeInterval(2)
    }

    private func isStale(_ claim: DeviceClaim, at now: Date) -> Bool {
        claim.isExpired(at: now) || isAbandoned(claim)
    }

    // MARK: - Writes

    /// Claims a device. Two processes racing for it cannot both win: the claim file is published
    /// with an exclusive hard link, so readers only ever see a complete record.
    ///
    /// An expired claim, or one whose holder process is gone, is retired first.
    ///
    /// - Throws: `MobileKitError.deviceClaimed` when someone else holds it.
    public func acquire(
        platform: MobilePlatform,
        deviceID: String,
        deviceName: String? = nil,
        owner: String? = nil,
        holderPID: Int32? = nil,
        now: Date = Date()
    ) throws -> DeviceClaim {
        let lock = try DeviceSessionLock(deviceID: deviceID, store: self)
        defer { lock.release() }
        reapIfExpired(deviceID: deviceID, now: now)
        if let existing = claim(forDevice: deviceID, now: now) {
            throw MobileKitError.deviceClaimed(device: deviceID, holder: Self.holderDescription(existing))
        }
        let created = Self.storedPrecision(now)
        let claim = DeviceClaim(
            id: "lease-" + UUID().uuidString.prefix(8).lowercased(),
            platform: platform, deviceID: deviceID, deviceName: deviceName, holderPID: holderPID, owner: owner,
            createdAt: created, expiresAt: Self.storedPrecision(now.addingTimeInterval(ttl))
        )
        try publish(claim)
        logger.info("Claimed device", metadata: ["device": "\(deviceID)", "claim": "\(claim.id)"])
        return claim
    }

    /// Persists changes to an owned claim and pushes its expiry out by one TTL. Refuses to
    /// overwrite a claim someone else now holds.
    @discardableResult
    public func renew(_ claim: DeviceClaim, now: Date = Date()) throws -> DeviceClaim {
        try withMutationLock(deviceID: claim.deviceID) {
            guard read(fileURL(deviceID: claim.deviceID))?.id == claim.id else {
                throw MobileKitError.notFound("Claim \(claim.id) on \(claim.deviceID) no longer exists")
            }
            var renewed = claim
            renewed.expiresAt = Self.storedPrecision(now.addingTimeInterval(ttl))
            try replace(renewed)
            return renewed
        }
    }

    /// Removes the claim if it is still this one. Works after expiry, so an owner can clean up late.
    public func release(_ claim: DeviceClaim) {
        let removed = removeIfStillStored(claim)
        if removed { logger.info("Released device", metadata: ["device": "\(claim.deviceID)", "claim": "\(claim.id)"]) }
    }

    /// Retires every expired or abandoned claim whose device no session is driving. Each device is re-read
    /// under its ``DeviceSessionLock``, so a claim taken meanwhile is never removed.
    @discardableResult
    public func reapExpired(now: Date = Date()) -> [DeviceClaim] {
        stored().filter { isStale($0, at: now) }.compactMap { expired in
            guard let lock = try? DeviceSessionLock(deviceID: expired.deviceID, store: self) else { return nil }
            defer { lock.release() }
            return reapIfExpired(deviceID: expired.deviceID, now: now)
        }
    }

    /// Runs the reaper for the device's expired or abandoned claim and removes it. The caller must hold
    /// the device's ``DeviceSessionLock``.
    @discardableResult
    public func reapIfExpired(deviceID: String, now: Date = Date()) -> DeviceClaim? {
        let url = fileURL(deviceID: deviceID)
        guard let seen = read(url), isStale(seen, at: now) else { return nil }
        do {
            // One step under the mutation lock: a renewal lands before it and keeps the claim, or after it
            // and finds the claim gone. The reaper never runs for a claim that survives.
            return try withMutationLock(deviceID: deviceID) {
                guard let claim = read(url), isStale(claim, at: now) else { return nil }
                logger.info("Reaping stale claim", metadata: ["device": "\(deviceID)", "claim": "\(claim.id)"])
                reaper?(claim)
                try FileManager.default.removeItem(at: url)
                return claim
            }
        } catch {
            logger.error("Could not reap device claim", metadata: ["device": "\(deviceID)", "claim": "\(seen.id)", "error": "\(error)"])
            return nil
        }
    }

    /// Removes the claim file only while it still holds `claim`, under the device's mutation lock,
    /// so a claim someone else took after the read is never deleted.
    private func removeIfStillStored(_ claim: DeviceClaim) -> Bool {
        let url = fileURL(deviceID: claim.deviceID)
        do {
            return try withMutationLock(deviceID: claim.deviceID) {
                guard let current = read(url), current.id == claim.id else { return false }
                return (try? FileManager.default.removeItem(at: url)) != nil
            }
        } catch {
            logger.error(
                "Could not lock device claim for removal",
                metadata: ["device": "\(claim.deviceID)", "claim": "\(claim.id)", "error": "\(error)"])
            return false
        }
    }

    /// Runs `body` holding an exclusive lock on a per-device mutation lock file, so reads that
    /// decide a write and the write itself are one step across processes.
    ///
    /// This is separate from ``DeviceSessionLock``, which is held for a whole session. The body
    /// must stay short, apart from a consumer's reaper, and must not take the lock again.
    private func withMutationLock<T>(deviceID: String, _ body: () throws -> T) throws -> T {
        try ensureDirectory()
        let path = fileURL(deviceID: deviceID).appendingPathExtension("mutation-lock").path
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(file) }
        while flock(file, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { flock(file, LOCK_UN) }
        return try body()
    }

    /// Log file for a claim's long-lived holder process.
    public func logURL(claimID: String) -> URL {
        directory.appendingPathComponent("\(claimID).log")
    }

    // MARK: - Files

    /// `<directory>/<sanitized device id>.json`. The sanitizing keeps letters, digits, `-` and `.`;
    /// it must not change, or tools stop finding each other's claims.
    public func fileURL(deviceID: String) -> URL {
        let safe = deviceID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" }
        return directory.appendingPathComponent(String(safe) + ".json")
    }

    /// Dates are stored with millisecond precision; truncating up front makes a returned claim
    /// equal to the one read back from disk.
    static func storedPrecision(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
    }

    static func holderDescription(_ claim: DeviceClaim) -> String {
        "\(claim.id)\(claim.owner.map { " (\($0))" } ?? ""), expires \(claim.expiresAt.formatted(.iso8601))"
    }

    private func stored() -> [DeviceClaim] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap(read)
    }

    private func read(_ url: URL) -> DeviceClaim? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? Self.decoder.decode(DeviceClaim.self, from: data)
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Writes to a private temporary file, then hard-links it into place: `link` fails if the
    /// claim file exists, so publication is exclusive and atomic.
    private func publish(_ claim: DeviceClaim) throws {
        try ensureDirectory()
        let temporary = try writeTemporary(claim)
        defer { unlink(temporary.path) }
        try withMutationLock(deviceID: claim.deviceID) {
            guard link(temporary.path, fileURL(deviceID: claim.deviceID).path) == 0 else {
                let code = errno
                if code == EEXIST, let winner = read(fileURL(deviceID: claim.deviceID)) {
                    throw MobileKitError.deviceClaimed(device: claim.deviceID, holder: Self.holderDescription(winner))
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
    }

    /// Atomically replaces an existing claim file.
    private func replace(_ claim: DeviceClaim) throws {
        try ensureDirectory()
        let temporary = try writeTemporary(claim)
        guard rename(temporary.path, fileURL(deviceID: claim.deviceID).path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func writeTemporary(_ claim: DeviceClaim) throws -> URL {
        let url = directory.appendingPathComponent(".\(claim.id).\(UUID().uuidString).tmp")
        let data = try Self.encoder.encode(claim)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw POSIXError(.EIO)
        }
        return url
    }

    /// The stored form: `2026-01-02T03:04:05.678Z`, UTC with millisecond precision.
    ///
    /// Whole seconds go through `Date.ISO8601FormatStyle` and the milliseconds are appended after
    /// rounding to the nearest one, because the style truncates where `ISO8601DateFormatter`
    /// (which earlier versions wrote with) rounds.
    static func storedString(_ date: Date) -> String {
        let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded())
        var seconds = milliseconds / 1000
        var fraction = milliseconds % 1000
        if fraction < 0 {
            seconds -= 1
            fraction += 1000
        }
        let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601)
        let digits = String(fraction)
        return String(whole.dropLast()) + "." + String(repeating: "0", count: 3 - digits.count) + digits + "Z"
    }

    /// Reads ``storedString(_:)`` output and the same time without a fraction. Adding the fraction
    /// to the whole seconds as `Double`s reproduces the value `ISO8601DateFormatter` returned, so
    /// a claim read back equals the one written.
    static func storedDate(_ raw: String) -> Date? {
        guard raw.hasSuffix("Z"), let dot = raw.firstIndex(of: ".") else { return try? Date(raw, strategy: .iso8601) }
        let digits = raw[raw.index(after: dot)..<raw.index(before: raw.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let fraction = Double("0." + digits),
            let whole = try? Date(String(raw[..<dot]) + "Z", strategy: .iso8601)
        else { return nil }
        return Date(timeIntervalSince1970: whole.timeIntervalSince1970 + fraction)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(storedString(date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            guard let date = storedDate(raw) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: raw))
            }
            return date
        }
        return decoder
    }()
}

/// Kernel-backed exclusive ownership of a device for the life of a session, shared by every
/// process. The kernel releases it if the holder crashes; the lock file is never unlinked while
/// another process may be opening it.
///
/// `flock` locks belong to an open file description: a second lock on the same device from the
/// same process fails like one from another process.
public final class DeviceSessionLock: Sendable {
    private let descriptor: Mutex<Int32>
    public let deviceID: String

    /// - Throws: `MobileKitError.deviceClaimed` when another session holds it.
    public init(deviceID: String, store: DeviceClaimStore) throws {
        try FileManager.default.createDirectory(
            at: store.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = store.fileURL(deviceID: deviceID).appendingPathExtension("session-lock").path
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            close(file)
            throw MobileKitError.deviceClaimed(device: deviceID, holder: "another active session")
        }
        self.deviceID = deviceID
        self.descriptor = Mutex(file)
    }

    /// Releases the kernel lock. The lock file remains for safe coordination with other processes.
    public func release() {
        descriptor.withLock { file in
            if file >= 0 {
                _ = flock(file, LOCK_UN)
                close(file)
                file = -1
            }
        }
    }

    deinit { release() }
}
