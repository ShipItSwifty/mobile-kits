import Foundation
import Logging
import MobileCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Presses Device Hub's pose buttons for a simulator through macOS Accessibility.
///
/// Device Hub (bundle id ``bundleIdentifier``) is Xcode's device window and has no command-line
/// interface, so its controls are reached through Accessibility, which macOS grants per app. A
/// session takes a host-wide lock (``DeviceHubLock``), starts Device Hub in the background when it
/// is not running, shows the target's controls (in a compact window already showing it, or by
/// selecting it in the main window's sidebar), runs the caller's presses, and puts the earlier
/// selection back.
///
/// It never raises, hides, resizes, or closes a window, never quits Device Hub, and never moves the
/// pointer or keyboard focus. Before every press it checks that the window title still names the
/// target, because the title is the only thing that says whose pose buttons are on screen.
///
/// Only Device Hub's private layout ties this together, so anything unexpected is a named
/// ``DeviceHubError``, never a guess.
public struct DeviceHubController: DeviceHubControlling {
    /// Device Hub's bundle identifier.
    public static let bundleIdentifier = "com.apple.dt.Devices"

    let host: any DeviceHubHost
    let accessibility: any AccessibilityConnecting
    let lockDirectory: URL
    let clock: AutomationClock
    let timing: DeviceHubTiming
    /// The path of the Device Hub copy to use, replacing the automatic pick; `nil` picks automatically.
    public let application: String?
    private let logger = Logger.forType(DeviceHubController.self)

    init(
        host: any DeviceHubHost,
        accessibility: any AccessibilityConnecting,
        lockDirectory: URL,
        clock: AutomationClock,
        timing: DeviceHubTiming = DeviceHubTiming(),
        application: String? = nil
    ) {
        self.host = host
        self.accessibility = accessibility
        self.lockDirectory = lockDirectory
        self.clock = clock
        self.timing = timing
        self.application = application
    }

    /// The controller for this Mac. On another host, ``availability()`` is
    /// ``DeviceHubAvailability/unsupportedHost`` and a session throws
    /// ``DeviceHubError/unavailable(_:)``.
    ///
    /// - Parameters:
    ///   - lockDirectory: Where the host lock lives; every tool driving Device Hub on this login must
    ///     use the same one.
    ///   - application: The path of the Device Hub copy to use, such as one of the
    ///     ``DeviceHubAvailability/candidates`` a ``DeviceHubAvailability/multipleCopies(_:)`` answer
    ///     listed. `nil` picks automatically; see ``DeviceHubAvailability``.
    public static func system(lockDirectory: URL = DeviceHubLock.defaultDirectory(), application: String? = nil) -> DeviceHubController {
        DeviceHubController(
            host: SystemDeviceHubHost(), accessibility: SystemAccessibilityConnector(), lockDirectory: lockDirectory, clock: .system,
            application: application)
    }

    /// This controller with `application` as the chosen Device Hub copy; `nil` picks automatically.
    public func choosing(application: String?) -> any DeviceHubControlling {
        DeviceHubController(
            host: host, accessibility: accessibility, lockDirectory: lockDirectory, clock: clock, timing: timing,
            application: application)
    }

    /// Whether a session can start now. With a chosen copy, it must be a Device Hub bundle; it is
    /// used when it is running, even beside other copies (a session talks to that one process only),
    /// started when no copy runs, and reported as ``DeviceHubAvailability/chosenCopyNotRunning(chosen:running:)``,
    /// not started, when another copy runs instead.
    public func availability() async -> DeviceHubAvailability {
        guard host.isSupported else { return .unsupportedHost }
        let developerDirectory = await host.selectedDeveloperDirectory()
        return DeviceHubAvailability.resolve(host: host, developerDirectory: developerDirectory, chosen: application)
    }

    public func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport) {
        let metadata: Logger.Metadata = ["device": "\(target.udid)"]
        let availability = await availability()
        guard availability.canControl else {
            logger.info(
                "Device Hub unavailable", metadata: metadata.merging(["reason": "\(availability.failureKind?.rawValue ?? "")"]) { $1 })
            throw DeviceHubError.unavailable(availability)
        }
        let lockWait = min(timing.lockWait.timeInterval, clock.secondsLeft(until: deadline) - timing.lockReserve.timeInterval)
        logger.debug("Taking the Device Hub lock", metadata: metadata)
        let lock = try await DeviceHubLock.acquire(
            directory: lockDirectory, wait: .milliseconds(Int(max(0, lockWait) * 1000)), pollInterval: timing.lockPoll, clock: clock)
        logger.debug("Took the Device Hub lock", metadata: metadata.merging(["waited_s": "\(lock.waitedSeconds)"]) { $1 })
        var report = DeviceHubSessionReport(lockWaitSeconds: lock.waitedSeconds)
        let app: DeviceHubApp
        let launched: Bool
        do {
            (app, launched) = try await runningApp(availability, deadline: deadline)
        } catch {
            lock.release()
            throw error
        }
        report.launched = launched
        report.appVersion = app.version
        guard let pid = app.processIdentifier else {
            lock.release()
            throw DeviceHubError.launchFailed(path: app.path, reason: "no process id")
        }
        let tree = await accessibility.tree(forProcess: pid)
        let host = self.host
        let ax = AccessibilityCaller(tree: tree, clock: clock, retryInterval: timing.poll) { host.accessibilityHostName() }
        let record = DeviceHubOwnerRecord(pid: getpid(), startedAt: clock.now(), device: target.udid)
        let session = DeviceHubSession(
            target: target, ax: ax, clock: clock, timing: timing, deadline: deadline, lock: lock, record: record)
        if !launched {
            report.leftoverSelectionRestored = await session.restoreLeftover(lock.leftover)
        }
        do {
            try lock.writeOwner(record)
        } catch {
            logger.error("Could not write the Device Hub owner record", metadata: metadata.merging(["error": "\(error)"]) { $1 })
        }
        do {
            try await session.prepare(waitForWindow: launched)
            let value = try await body(session)
            report.selectionRestored = await Task { await session.restore() }.value
            await finish(&report, session: session, ax: ax, lock: lock)
            return (value, report)
        } catch {
            logger.error("Device Hub session failed", metadata: metadata.merging(["error": "\(error)"]) { $1 })
            _ = await Task { await session.restore() }.value
            lock.release()
            throw error
        }
    }

    private func finish(
        _ report: inout DeviceHubSessionReport, session: DeviceHubSession, ax: AccessibilityCaller, lock: DeviceHubLock
    ) async {
        report.window = await session.window?.kind
        report.selectionChanged = await session.selectionChanged
        report.pressAttempts = await session.pressAttempts
        report.accessibilityRetries = ax.retryCount
        lock.release()
    }

    /// The running Device Hub: the one that was running, one another process started while this
    /// one waited for the lock, or the copy it starts now.
    private func runningApp(_ availability: DeviceHubAvailability, deadline: Date) async throws -> (DeviceHubApp, Bool) {
        let candidate: DeviceHubApp
        switch availability {
        case .running(let app):
            return (app, false)
        case .launchable(let app):
            candidate = app
        default:
            throw DeviceHubError.unavailable(availability)
        }
        let developerDirectory = await host.selectedDeveloperDirectory()
        switch DeviceHubAvailability.resolve(host: host, developerDirectory: developerDirectory, chosen: application) {
        case .running(let app):
            return (app, false)
        case .launchable(let app) where app.path == candidate.path:
            break
        case .launchable(let app):
            throw DeviceHubError.unavailable(.multipleCopies([candidate, app].sorted { $0.path < $1.path }))
        case let other:
            throw DeviceHubError.unavailable(other)
        }
        logger.info("Starting Device Hub in the background", metadata: ["version": "\(candidate.version ?? "unknown")"])
        do {
            try await host.launch(appAt: candidate.path)
        } catch {
            logger.error("Device Hub did not start", metadata: ["error": "\(error)"])
            throw DeviceHubError.launchFailed(path: candidate.path, reason: String(describing: error))
        }
        let launchDeadline = min(clock.now().addingTimeInterval(timing.launch.timeInterval), deadline)
        while true {
            if let app = host.runningCopies().first(where: {
                DeviceHubAvailability.standardized($0.path) == candidate.path && $0.processIdentifier != nil
            }) {
                logger.info("Device Hub started", metadata: ["pid": "\(app.processIdentifier ?? -1)"])
                return (app, true)
            }
            guard clock.now().addingTimeInterval(timing.poll.timeInterval) < launchDeadline else {
                throw DeviceHubError.launchFailed(
                    path: candidate.path, reason: "it was not running \(Int(timing.launch.timeInterval))s later")
            }
            try await clock.sleep(timing.poll)
        }
    }
}
