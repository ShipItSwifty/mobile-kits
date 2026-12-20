import Foundation
import Logging
import MobileCore
import SwiftyShell
import XcrunKit

/// Reads a simulator's unified log.
public protocol SimulatorLogReading: Sendable {
    /// Runs `log show` with `options` in the simulator, bounded by `timeout`.
    func readLog(of udid: String, options: SimctlLogShowOptions, timeout: Duration) async throws -> SimctlLogResult
}

/// Reads a device's displays through `devicectl device info displays`.
public protocol DeviceDisplayReading: Sendable {
    /// The device's displays.
    func displays(on udid: String) async throws -> CoreDeviceDisplays
}

extension SimulatorManager: SimulatorLogReading {
    /// Runs `simctl spawn <udid> log show` with `options`, bounded by `timeout`.
    public func readLog(of udid: String, options: SimctlLogShowOptions, timeout: Duration) async throws -> SimctlLogResult {
        logger.debug("Reading simulator log", metadata: ["device": "\(udid)"])
        do {
            let output = try await ToolRunner.run(Simctl(context: shell).logShow(device: udid, options: options), timeout: timeout)
            logger.debug("Read simulator log", metadata: ["device": "\(udid)", "bytes": "\(output.stdout.utf8.count)"])
            return SimctlLogResult(style: options.style, text: output.stdout)
        } catch {
            logger.error("Simulator log read failed", metadata: ["device": "\(udid)", "error": "\(error)"])
            throw error
        }
    }
}

extension PhysicalIOSDeviceManager: DeviceDisplayReading {}

/// Reads an iOS simulator's fold posture: the hinge log decides, the display flags are evidence.
///
/// Every read answers with a ``FoldPostureObservation``; a read that fails, times out, or finds a
/// line in an unknown format rules nothing out instead of throwing. Only cancellation and a
/// one-display device (``FoldPostureReadError/singleDisplay``) throw.
public struct SimulatorPostureReader: Sendable {
    /// A hinge line younger than this may be a transient `PartiallyOpen` on the way between closed
    /// and open, so it is read once more.
    public static let settleWindow: Duration = .seconds(1)
    /// The process bound of a read of the recent window.
    public static let recentReadTimeout: Duration = .seconds(10)
    /// The process bound of a read since boot, used when the recent window has no hinge line.
    public static let bootReadTimeout: Duration = .seconds(30)

    let logs: any SimulatorLogReading
    let displays: any DeviceDisplayReading
    let clock: AutomationClock
    private let logger = Logger.forType(SimulatorPostureReader.self)

    /// Creates a reader from its sources.
    public init(logs: any SimulatorLogReading, displays: any DeviceDisplayReading, clock: AutomationClock) {
        self.logs = logs
        self.displays = displays
        self.clock = clock
    }

    /// Creates a reader that runs `simctl` and `devicectl` in `shell` on the host clock.
    public init(shell: ShellContext = .init()) {
        self.init(logs: SimulatorManager(shell: shell), displays: PhysicalIOSDeviceManager(shell: shell), clock: .system)
    }

    /// The posture from the hinge log, with the display read as evidence and
    /// ``FoldPostureObservation/activeDisplayStale`` set when the two disagree.
    ///
    /// - Throws: ``FoldPostureReadError/singleDisplay`` for a device with one display, or
    ///   `CancellationError`.
    public func posture(of udid: String) async throws -> FoldPostureObservation {
        let displays = try await displayPosture(of: udid)
        let hinge = try await hingePosture(of: udid)
        return Self.combining(hinge: hinge, displays: displays)
    }

    /// The posture from the display flags alone.
    ///
    /// - Throws: ``FoldPostureReadError/singleDisplay`` for a device with one display, or
    ///   `CancellationError`.
    public func displayPosture(of udid: String) async throws -> FoldPostureObservation {
        logger.debug("Reading displays", metadata: ["device": "\(udid)"])
        let read: CoreDeviceDisplays
        do {
            read = try await displays.displays(on: udid)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Display read failed", metadata: ["device": "\(udid)", "error": "\(error)"])
            return FoldDisplayPosture.observation(readError: error)
        }
        let observation = try FoldDisplayPosture.observation(read)
        logger.debug(
            "Read displays",
            metadata: ["device": "\(udid)", "active": "\(FoldDisplayPosture.activeDisplay(in: observation)?.rawValue ?? "none")"])
        return observation
    }

    /// The posture from the hinge log alone. Throws only on cancellation.
    public func hingePosture(of udid: String) async throws -> FoldPostureObservation {
        logger.debug("Reading hinge log", metadata: ["device": "\(udid)"])
        let first: (line: SimulatorHingeLog.Line, window: String)
        do {
            first = try await readLine(of: udid)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Hinge log read failed", metadata: ["device": "\(udid)", "error": "\(error)"])
            return Self.failed(["error": SimulatorHingeLog.truncated(Self.describe(error)), "hinge_reads": "1"])
        }
        guard case .entry(let entry) = first.line else {
            return Self.observation(first.line, window: first.window, reads: 1)
        }
        let age = clock.now().timeIntervalSince(entry.time)
        let settle = Self.settleWindow.timeInterval
        guard age < settle else {
            logger.debug("Read hinge log", metadata: ["device": "\(udid)", "hinge_state": "\(entry.hingeState)"])
            return Self.observation(first.line, window: first.window, reads: 1)
        }
        logger.debug("Hinge line inside the settle window; reading again", metadata: ["device": "\(udid)"])
        try await clock.sleep(.milliseconds(Int(((settle - max(age, 0)) * 1000).rounded(.up))))
        let second: (line: SimulatorHingeLog.Line, window: String)
        do {
            second = try await readLine(of: udid)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Hinge log re-read failed", metadata: ["device": "\(udid)", "error": "\(error)"])
            return Self.failed(["error": SimulatorHingeLog.truncated(Self.describe(error)), "hinge_reads": "2"])
        }
        guard case .entry(let settled) = second.line else {
            return Self.observation(second.line, window: second.window, reads: 2)
        }
        if settled.hingeState != entry.hingeState, clock.now().timeIntervalSince(settled.time) < settle {
            logger.info("Hinge state still changing", metadata: ["device": "\(udid)", "before": "\(entry.hingeState)"])
            var evidence = Self.evidence(for: settled, window: second.window, reads: 2)
            evidence["hinge_state_before"] = entry.hingeState
            return .undetermined(.transitional, source: SimulatorHingeLog.source, evidence: evidence)
        }
        logger.debug("Read hinge log", metadata: ["device": "\(udid)", "hinge_state": "\(settled.hingeState)"])
        return Self.observation(second.line, window: second.window, reads: 2)
    }

    /// `hinge` decides and `displays` is kept as evidence. ``FoldPostureObservation/activeDisplayStale``
    /// says whether the two disagree; it is `nil` when either side named no posture.
    public static func combining(hinge: FoldPostureObservation, displays: FoldPostureObservation) -> FoldPostureObservation {
        var evidence = hinge.evidence
        for (key, value) in displays.evidence {
            evidence[key == "error" ? "displays_error" : key] = value
        }
        let stale: Bool? =
            switch (hinge.known, FoldDisplayPosture.activeDisplay(in: displays)) {
            case (nil, _), (_, nil): nil
            case (.closed, .inner), (.halfOpened, .cover), (.opened, .cover): true
            default: false
            }
        return FoldPostureObservation(
            candidates: hinge.candidates,
            indeterminacy: hinge.indeterminacy,
            source: SimulatorHingeLog.source,
            evidence: evidence,
            activeDisplayStale: stale
        )
    }

    /// The recent window, then the whole boot when the recent one has no hinge line.
    private func readLine(of udid: String) async throws -> (line: SimulatorHingeLog.Line, window: String) {
        let recent = try await logs.readLog(
            of: udid, options: SimulatorHingeLog.options(window: SimulatorHingeLog.recentWindow), timeout: Self.recentReadTimeout)
        let line = SimulatorHingeLog.lastLine(in: recent.text, timeZone: clock.timeZone)
        guard line == .missing else { return (line, "2m") }
        let sinceBoot = try await logs.readLog(
            of: udid, options: SimulatorHingeLog.options(window: .sinceBoot), timeout: Self.bootReadTimeout)
        return (SimulatorHingeLog.lastLine(in: sinceBoot.text, timeZone: clock.timeZone), "boot")
    }

    private static func observation(_ line: SimulatorHingeLog.Line, window: String, reads: Int) -> FoldPostureObservation {
        switch line {
        case .entry(let entry):
            let evidence = evidence(for: entry, window: window, reads: reads)
            guard let posture = entry.posture else {
                return .undetermined(.unrecognizedState, source: SimulatorHingeLog.source, evidence: evidence)
            }
            return .determined(posture, source: SimulatorHingeLog.source, evidence: evidence)
        case .missing:
            return failed([
                "error": "SpringBoard logged no hinge state since the simulator booted",
                "hinge_line": "missing",
                "hinge_read_window": window,
                "hinge_reads": String(reads),
            ])
        case .malformed(let text):
            return failed([
                "error": "The hinge line is not in a format this build reads",
                "hinge_line": text,
                "hinge_read_window": window,
                "hinge_reads": String(reads),
            ])
        }
    }

    private static func evidence(for entry: SimulatorHingeLog.Entry, window: String, reads: Int) -> [String: String] {
        [
            "hinge_state": entry.hingeState,
            "hinge_line_time": entry.timestamp,
            "hinge_read_window": window,
            "hinge_reads": String(reads),
        ]
    }

    private static func failed(_ evidence: [String: String]) -> FoldPostureObservation {
        .undetermined(.readFailed, source: SimulatorHingeLog.source, evidence: evidence)
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
