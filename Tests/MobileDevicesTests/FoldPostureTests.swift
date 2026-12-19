import Foundation
import MobileCore
import Synchronization
import Testing
import XcrunKit

@testable import MobileDevices

/// A clock whose time moves only when something sleeps on it.
final class SteppedClock: Sendable {
    private let state: Mutex<(now: Date, sleeps: [Duration])>

    init(now: Date) {
        state = Mutex((now, []))
    }

    var sleeps: [Duration] { state.withLock { $0.sleeps } }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0.now.addTimeInterval(seconds) }
    }

    var clock: AutomationClock {
        AutomationClock(
            now: { self.state.withLock { $0.now } },
            sleep: { duration in
                try Task.checkCancellation()
                self.state.withLock {
                    $0.now.addTimeInterval(duration.timeInterval)
                    $0.sleeps.append(duration)
                }
            },
            timeZone: TimeZone(identifier: "UTC") ?? .current
        )
    }
}

/// Answers `log show` reads from a script, one entry per call, and records the windows read.
final class ScriptedLogReader: SimulatorLogReading {
    enum Answer: Sendable {
        case text(String)
        case failure(MobileKitError)
    }

    private let state: Mutex<(answers: [Answer], windows: [SimctlLogDuration?], options: [SimctlLogShowOptions])>

    init(_ answers: [Answer]) {
        state = Mutex((answers, [], []))
    }

    var windows: [SimctlLogDuration?] { state.withLock { $0.windows } }
    var options: [SimctlLogShowOptions] { state.withLock { $0.options } }

    func readLog(of udid: String, options: SimctlLogShowOptions, timeout: Duration) async throws -> SimctlLogResult {
        let answer = state.withLock { state -> Answer in
            state.windows.append(options.last)
            state.options.append(options)
            return state.answers.isEmpty ? .text("") : state.answers.removeFirst()
        }
        switch answer {
        case .text(let text): return SimctlLogResult(style: options.style, text: text)
        case .failure(let error): throw error
        }
    }
}

struct FixedDisplays: DeviceDisplayReading {
    let result: Result<CoreDeviceDisplays, MobileKitError>

    func displays(on udid: String) async throws -> CoreDeviceDisplays {
        try result.get()
    }
}

enum HingeFixture {
    static let header = "Timestamp               Ty Process[PID:TID]"

    static func line(_ timestamp: String, _ state: String) -> String {
        "\(timestamp) Df SpringBoard[100:2a] [com.apple.locationd.Motion:DeviceState] [defaultInit_SpringBoard:1] "
            + "Sending MagicPose event to client: CMMagicPoseEvent deviceOrientation:Portrait hingeState:\(state) tabletopPose:Ambiguous"
    }

    static func log(_ lines: String...) -> String {
        ([header] + lines).joined(separator: "\n") + "\n"
    }

    static func realText() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/real/simctl/log-show-hinge-compact.txt")
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func displays(_ name: String) throws -> CoreDeviceDisplays {
        CoreDeviceDisplays.parse(try DeviceCtlFixture.result(name))
    }

    static func date(_ timestamp: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.date(from: timestamp) ?? .distantPast
    }
}

@Suite("Fold posture: hinge log")
struct SimulatorHingeLogTests {
    let utc = TimeZone(identifier: "UTC") ?? .current

    @Test("The last hinge line of real compact output wins")
    func realOutput() throws {
        guard case .entry(let entry) = SimulatorHingeLog.lastLine(in: try HingeFixture.realText(), timeZone: utc) else {
            Issue.record("No entry parsed")
            return
        }
        #expect(entry.hingeState == "OpenFlat")
        #expect(entry.posture == .opened)
        #expect(entry.timestamp == "2026-12-18 23:30:15.153")
        #expect(entry.time == HingeFixture.date("2026-12-18 23:30:15.153"))
    }

    @Test("Each hinge state maps to its posture and anything else to none")
    func states() {
        let pairs: [(String, FoldPosture?)] = [
            ("Closed", .closed), ("PartiallyOpen", .halfOpened), ("OpenFlat", .opened), ("Ambiguous", nil),
        ]
        for (state, posture) in pairs {
            let line = SimulatorHingeLog.lastLine(in: HingeFixture.log(HingeFixture.line("2026-12-18 10:00:00.000", state)), timeZone: utc)
            guard case .entry(let entry) = line else {
                Issue.record("No entry for \(state)")
                continue
            }
            #expect(entry.posture == posture)
        }
    }

    @Test("No hinge line is missing; an unreadable one is malformed")
    func missingAndMalformed() {
        #expect(SimulatorHingeLog.lastLine(in: HingeFixture.log(), timeZone: utc) == .missing)
        #expect(SimulatorHingeLog.lastLine(in: "", timeZone: utc) == .missing)
        let noState = "2026-12-18 10:00:00.000 Df SpringBoard[1:2] Sending MagicPose event to client: CMMagicPoseEvent"
        #expect(SimulatorHingeLog.lastLine(in: noState, timeZone: utc) == .malformed(noState))
        let emptyState = "2026-12-18 10:00:00.000 Df SpringBoard[1:2] Sending MagicPose event to client: hingeState: x"
        #expect(SimulatorHingeLog.lastLine(in: emptyState, timeZone: utc) == .malformed(emptyState))
        let badTime = "yesterday at noon, SpringBoard: Sending MagicPose event to client: hingeState:Closed"
        #expect(SimulatorHingeLog.lastLine(in: badTime, timeZone: utc) == .malformed(badTime))
    }

    @Test("A read asks for compact output of SpringBoard's hinge lines")
    func options() {
        let options = SimulatorHingeLog.options(window: SimulatorHingeLog.recentWindow)
        #expect(options.last == .minutes(2))
        #expect(options.style == .compact)
        #expect(options.predicate == #"process == "SpringBoard" AND eventMessage CONTAINS "Sending MagicPose event to client""#)
    }
}

@Suite("Fold posture: displays")
struct FoldDisplayPostureTests {
    @Test("Display flags, kinds, and the active list decode from real output")
    func decodesFlags() throws {
        let displays = try HingeFixture.displays("info-displays-foldable-closed")
        #expect(displays.displays.map(\.kind) == [.integrated, .integrated, .virtual])
        #expect(displays.displays.map(\.isActive) == [true, false, false])
        #expect(displays.active.map(\.name) == ["LCD"])
        #expect(displays.integrated.count == 2)
        let single = try HingeFixture.displays("info-displays")
        #expect(single.displays.first?.isActive == nil)
        #expect(single.displays.first?.kind == .integrated)
    }

    @Test("An active cover display is closed; the virtual display is ignored")
    func closed() throws {
        let observation = try FoldDisplayPosture.observation(try HingeFixture.displays("info-displays-foldable-closed"))
        #expect(observation.known == .closed)
        #expect(FoldDisplayPosture.activeDisplay(in: observation) == .cover)
        #expect(observation.evidence["cover_backlight"] == "activeOn")
    }

    @Test("An active inner display rules nothing out")
    func open() throws {
        let observation = try FoldDisplayPosture.observation(try HingeFixture.displays("info-displays-foldable-open"))
        #expect(observation.known == nil)
        #expect(observation.candidates == Set(FoldPosture.allCases))
        #expect(observation.indeterminacy == .indistinguishable)
        #expect(FoldDisplayPosture.activeDisplay(in: observation) == .inner)
    }

    @Test("One display has no posture; missing flags fail the read")
    func singleAndMissing() throws {
        #expect(throws: FoldPostureReadError.singleDisplay) {
            try FoldDisplayPosture.observation(try HingeFixture.displays("info-displays"))
        }
        var displays = try HingeFixture.displays("info-displays-foldable-closed")
        displays.displays = displays.displays.map { display in
            var copy = display
            copy.isActive = nil
            return copy
        }
        let observation = try FoldDisplayPosture.observation(displays)
        #expect(observation.indeterminacy == .readFailed)
        #expect(observation.evidence["active_state"] == "missing")
    }
}

@Suite("Fold posture: simulator reader")
struct SimulatorPostureReaderTests {
    let lineTime = "2026-12-18 10:00:00.000"

    func reader(
        _ logs: ScriptedLogReader, displays: String = "info-displays-foldable-open", clock: SteppedClock
    ) throws
        -> SimulatorPostureReader
    {
        SimulatorPostureReader(
            logs: logs, displays: FixedDisplays(result: .success(try HingeFixture.displays(displays))), clock: clock.clock)
    }

    @Test("A settled line decides after one read")
    func settled() async throws {
        let clock = SteppedClock(now: HingeFixture.date(lineTime).addingTimeInterval(5))
        let logs = ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line(lineTime, "PartiallyOpen")))])
        let observation = try await reader(logs, clock: clock).hingePosture(of: "U")
        #expect(observation.known == .halfOpened)
        #expect(observation.evidence["hinge_reads"] == "1")
        #expect(clock.sleeps.isEmpty)
        #expect(logs.windows == [.minutes(2)])
    }

    @Test("A young line is read again after the settle window")
    func young() async throws {
        let clock = SteppedClock(now: HingeFixture.date(lineTime).addingTimeInterval(0.25))
        let text = HingeFixture.log(HingeFixture.line(lineTime, "Closed"))
        let logs = ScriptedLogReader([.text(text), .text(text)])
        let observation = try await reader(logs, clock: clock).hingePosture(of: "U")
        #expect(observation.known == .closed)
        #expect(observation.evidence["hinge_reads"] == "2")
        #expect(clock.sleeps == [.milliseconds(750)])
    }

    @Test("Two young lines that disagree are transitional")
    func transitional() async throws {
        let clock = SteppedClock(now: HingeFixture.date(lineTime).addingTimeInterval(0.1))
        let later = "2026-12-18 10:00:00.800"
        let logs = ScriptedLogReader([
            .text(HingeFixture.log(HingeFixture.line(lineTime, "PartiallyOpen"))),
            .text(HingeFixture.log(HingeFixture.line(lineTime, "PartiallyOpen"), HingeFixture.line(later, "Closed"))),
        ])
        let observation = try await reader(logs, clock: clock).hingePosture(of: "U")
        #expect(observation.known == nil)
        #expect(observation.indeterminacy == .transitional)
        #expect(observation.evidence["hinge_state_before"] == "PartiallyOpen")
    }

    @Test("No line in the recent window widens the read to the whole boot")
    func widens() async throws {
        let clock = SteppedClock(now: HingeFixture.date(lineTime).addingTimeInterval(600))
        let logs = ScriptedLogReader([.text(HingeFixture.log()), .text(HingeFixture.log(HingeFixture.line(lineTime, "Closed")))])
        let observation = try await reader(logs, clock: clock).hingePosture(of: "U")
        #expect(observation.known == .closed)
        #expect(observation.evidence["hinge_read_window"] == "boot")
        #expect(logs.windows == [.minutes(2), .sinceBoot])
    }

    @Test("A failed or empty read rules nothing out")
    func failures() async throws {
        let clock = SteppedClock(now: Date())
        let failing = ScriptedLogReader([.failure(.timedOut(operation: "log show", seconds: 10))])
        let failed = try await reader(failing, clock: clock).hingePosture(of: "U")
        #expect(failed.indeterminacy == .readFailed)
        #expect(failed.candidates.count == 3)
        let empty = ScriptedLogReader([.text(""), .text("")])
        let missing = try await reader(empty, clock: clock).hingePosture(of: "U")
        #expect(missing.indeterminacy == .readFailed)
        #expect(missing.evidence["hinge_line"] == "missing")
        let odd = ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line("2000-01-01 00:00:00.000", "Ambiguous")))])
        #expect(try await reader(odd, clock: clock).hingePosture(of: "U").indeterminacy == .unrecognizedState)
    }

    @Test("The hinge decides and a disagreeing display read marks the display stale")
    func combined() async throws {
        let clock = SteppedClock(now: HingeFixture.date(lineTime).addingTimeInterval(5))
        let closed = ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line(lineTime, "Closed")))])
        let stale = try await reader(closed, displays: "info-displays-foldable-open", clock: clock).posture(of: "U")
        #expect(stale.known == .closed)
        #expect(stale.activeDisplayStale == true)
        #expect(stale.source == SimulatorHingeLog.source)
        #expect(stale.evidence["inner_display_active"] == "true")

        let fresh = ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line(lineTime, "Closed")))])
        #expect(
            try await reader(fresh, displays: "info-displays-foldable-closed", clock: clock).posture(of: "U").activeDisplayStale == false)

        let open = ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line(lineTime, "OpenFlat")))])
        #expect(try await reader(open, displays: "info-displays-foldable-open", clock: clock).posture(of: "U").activeDisplayStale == false)

        let unknown = ScriptedLogReader([.text("")])
        #expect(try await reader(unknown, clock: clock).posture(of: "U").activeDisplayStale == nil)
    }

    @Test("A one-display simulator throws; a failed display read is only evidence")
    func displayFailures() async throws {
        let clock = SteppedClock(now: Date())
        let single = try reader(ScriptedLogReader([]), displays: "info-displays", clock: clock)
        await #expect(throws: FoldPostureReadError.singleDisplay) { try await single.posture(of: "U") }
        let failing = SimulatorPostureReader(
            logs: ScriptedLogReader([.text(HingeFixture.log(HingeFixture.line("2000-01-01 00:00:00.000", "Closed")))]),
            displays: FixedDisplays(result: .failure(.timedOut(operation: "devicectl", seconds: 10))), clock: clock.clock)
        let observation = try await failing.posture(of: "U")
        #expect(observation.known == .closed)
        #expect(observation.activeDisplayStale == nil)
        #expect(observation.evidence["displays_error"] != nil)
    }
}
