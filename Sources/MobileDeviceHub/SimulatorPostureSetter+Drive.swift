import Foundation
import Logging
import MobileDevices

extension SimulatorPostureSetter {
    /// Inside a session: press, read back, press once more when needed, then check the display
    /// after closing.
    func drive(
        _ posture: FoldPosture,
        udid: String,
        controls: any DeviceHubPoseControls,
        acted: ActedFlag,
        deadline: Date
    ) async throws -> DriveOutcome {
        var last: FoldPostureObservation?
        for round in 1...2 {
            try await press(DeviceHubPose(posture), udid: udid, controls: controls, acted: acted)
            let read = try await readBack(udid, until: posture, deadline: deadline)
            if read.known == posture {
                last = read
                break
            }
            logger.info(
                "Posture not read back yet",
                metadata: ["device": "\(udid)", "round": "\(round)", "observed": "\(read.known?.rawValue ?? "unknown")"])
            last = read
            guard clock.now() < deadline else { break }
        }
        guard let matched = last, matched.known == posture else {
            return outcome(of: last ?? .undetermined(.readFailed, source: SimulatorHingeLog.source), requested: posture, recovery: .none)
        }
        let final = try await reader.posture(of: udid)
        guard final.known == posture else { return outcome(of: final, requested: posture, recovery: .none) }
        guard posture == .closed, final.activeDisplayStale == true else { return .reached(final, .none) }
        return try await repairStaleClosed(udid: udid, observation: final, controls: controls, acted: acted, deadline: deadline)
    }

    /// A closed device whose display read still names the inner display: confirm it a second later,
    /// then press Partially Open and Closed once, and read the display twice a second apart.
    func repairStaleClosed(
        udid: String,
        observation: FoldPostureObservation,
        controls: any DeviceHubPoseControls,
        acted: ActedFlag,
        deadline: Date
    ) async throws -> DriveOutcome {
        let metadata: Logger.Metadata = ["device": "\(udid)", "phase": "stale_display"]
        let recoveryDeadline = min(clock.now().addingTimeInterval(timing.recovery.timeInterval), deadline)
        try await clock.sleep(timing.settle)
        let recheck = SimulatorPostureReader.combining(hinge: observation, displays: try await reader.displayPosture(of: udid))
        guard recheck.activeDisplayStale == true else {
            logger.debug("Display caught up on its own", metadata: metadata)
            return .reached(recheck, .none)
        }
        // Both presses need a read-back round: starting without room for them could leave the device half open.
        let repairBudget = 2 * (timing.readBack.timeInterval + timing.settle.timeInterval)
        guard clock.secondsLeft(until: deadline) >= repairBudget else {
            logger.info("Closed with a stale display; too little time left to repair it", metadata: metadata)
            return .reached(recheck, .notAttempted)
        }
        logger.info("Closed with a stale display; pressing Partially Open, then Closed", metadata: metadata)
        try await press(.partiallyOpen, udid: udid, controls: controls, acted: acted)
        let halfDeadline = min(recoveryDeadline, deadline.addingTimeInterval(-timing.readBack.timeInterval))
        let half = try await readBack(udid, until: .halfOpened, deadline: halfDeadline)
        logger.debug("Repair half-open read", metadata: metadata.merging(["observed": "\(half.known?.rawValue ?? "unknown")"]) { $1 })
        try await press(.closed, udid: udid, controls: controls, acted: acted)
        let closed = try await readBack(udid, until: .closed, deadline: recoveryDeadline)
        guard closed.known == .closed else {
            logger.info(
                "Repair did not end closed", metadata: metadata.merging(["observed": "\(closed.known?.rawValue ?? "unknown")"]) { $1 })
            return outcome(of: closed, requested: .closed, recovery: .failed)
        }
        _ = try await reader.posture(of: udid)
        try await clock.sleep(timing.settle)
        let final = try await reader.posture(of: udid)
        guard final.known == .closed else { return outcome(of: final, requested: .closed, recovery: .failed) }
        let recovery: StaleDisplayRecovery = final.activeDisplayStale == true ? .failed : .reclosed
        logger.info("Stale display repair finished", metadata: metadata.merging(["recovery": "\(recovery.rawValue)"]) { $1 })
        return .reached(final, recovery)
    }

    private func press(_ pose: DeviceHubPose, udid: String, controls: any DeviceHubPoseControls, acted: ActedFlag) async throws {
        logger.debug("Pressing", metadata: ["device": "\(udid)", "pose": "\(pose)"])
        let report = try await controls.press(pose, onSent: { acted.set() })
        logger.debug(
            "Pressed", metadata: ["device": "\(udid)", "attempts": "\(report.attempts)", "confirmed": "\(report.confirmedByAccessibility)"])
    }

    /// Reads the hinge until it names `posture`, for at most `Timing.readBack` and never past
    /// `deadline`. Returns the last read.
    private func readBack(_ udid: String, until posture: FoldPosture, deadline: Date) async throws -> FoldPostureObservation {
        let roundDeadline = min(clock.now().addingTimeInterval(timing.readBack.timeInterval), deadline)
        while true {
            let read = try await reader.hingePosture(of: udid)
            if read.known == posture || clock.now() >= roundDeadline { return read }
            try await clock.sleep(timing.readPoll)
        }
    }
}
