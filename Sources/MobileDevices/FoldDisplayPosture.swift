import Foundation

/// What a foldable's `devicectl device info displays` read says about its posture.
///
/// A foldable iPhone has two integrated displays: a smaller cover display and a larger inner one.
/// Only which of them is active is decided on; backlight is kept as evidence. A flag devicectl
/// omits is never read as `false`.
///
/// `active` names the display of the last layout the device published, and after some Open to
/// Closed transitions no new layout is published, so a closed device can keep reporting its inner
/// display active. An active cover display therefore means closed, but an active inner display
/// rules nothing out. On a simulator ``SimulatorHingeLog`` decides and this read is supporting
/// evidence only.
public enum FoldDisplayPosture {
    /// The observation source name for a read that the display flags decided.
    public static let source = "devicectl_displays"

    /// Which display a read found active.
    public enum ActiveDisplay: String, Sendable, Equatable {
        /// The cover display is active and the inner one is not: what a closed device reports.
        case cover
        /// The inner display is active and the cover one is not: open, or closed with a stale layout.
        case inner
    }

    /// The observation `displays` supports.
    ///
    /// - Throws: ``FoldPostureReadError/singleDisplay`` for a device with one integrated display.
    public static func observation(_ displays: CoreDeviceDisplays) throws -> FoldPostureObservation {
        let integrated = displays.integrated
        if integrated.count == 1 {
            throw FoldPostureReadError.singleDisplay
        }
        let sized = integrated.compactMap { display -> (display: CoreDeviceDisplay, area: Double)? in
            guard let width = display.nativeWidth, let height = display.nativeHeight, width > 0, height > 0 else { return nil }
            return (display, width * height)
        }
        .sorted { $0.area < $1.area }
        let layout: String? =
            if integrated.count != 2 {
                "\(integrated.count) integrated displays"
            } else if sized.count != 2 {
                "2 integrated displays, a native size missing"
            } else if sized[0].area == sized[1].area {
                "2 integrated displays of equal size"
            } else {
                nil
            }
        if let layout {
            return .undetermined(
                .readFailed, source: source, evidence: ["display_count": String(integrated.count), "layout": layout])
        }
        return decide(cover: sized[0].display, inner: sized[1].display)
    }

    /// The display `observation` (from this type) found active, or `nil` when the read failed or
    /// named both or neither.
    public static func activeDisplay(in observation: FoldPostureObservation) -> ActiveDisplay? {
        switch (observation.evidence["cover_display_active"], observation.evidence["inner_display_active"]) {
        case ("true", "false"): .cover
        case ("false", "true"): .inner
        default: nil
        }
    }

    /// The observation for a display read whose process failed or timed out: nothing is ruled out.
    public static func observation(readError error: any Error) -> FoldPostureObservation {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return .undetermined(.readFailed, source: source, evidence: ["error": SimulatorHingeLog.truncated(message)])
    }

    private static func decide(cover: CoreDeviceDisplay, inner: CoreDeviceDisplay) -> FoldPostureObservation {
        let evidence: [String: String] = [
            "display_count": "2",
            "cover_display": summary(cover),
            "inner_display": summary(inner),
            "cover_display_active": cover.isActive.map(String.init) ?? "missing",
            "inner_display_active": inner.isActive.map(String.init) ?? "missing",
            "cover_backlight": cover.backlightState ?? "missing",
            "inner_backlight": inner.backlightState ?? "missing",
        ]
        guard let coverActive = cover.isActive, let innerActive = inner.isActive else {
            return .undetermined(.readFailed, source: source, evidence: evidence.merging(["active_state": "missing"]) { _, new in new })
        }
        switch (coverActive, innerActive) {
        case (true, false):
            return .determined(.closed, source: source, evidence: evidence)
        case (false, true):
            return .undetermined(.indistinguishable, source: source, evidence: evidence)
        default:
            return .undetermined(.transitional, source: source, evidence: evidence)
        }
    }

    private static func summary(_ display: CoreDeviceDisplay) -> String {
        "\(display.name ?? "display") \(Int(display.nativeWidth ?? 0))x\(Int(display.nativeHeight ?? 0))"
    }
}
