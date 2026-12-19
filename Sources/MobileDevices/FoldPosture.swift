import Foundation

/// A foldable device's hinge posture.
///
/// The raw values are stable identifiers for reports and tool contracts.
public enum FoldPosture: String, Sendable, Codable, CaseIterable, Hashable {
    /// Folded shut: the cover display faces the person.
    case closed
    /// Partly open, like a laptop or a tent.
    case halfOpened = "half_opened"
    /// Fully open and flat.
    case opened
}

/// Why a posture read left more than one candidate.
public enum FoldPostureIndeterminacy: String, Sendable, CaseIterable {
    /// The source cannot tell the candidates apart; reading again changes nothing.
    case indistinguishable
    /// The device was mid-fold when read: two hinge reports inside the settle window disagreed,
    /// or both displays or neither reported active. Worth one more read.
    case transitional
    /// The tool failed, timed out, or answered in a shape this build does not read.
    case readFailed = "read_failed"
    /// The hinge log named a state outside the three postures.
    case unrecognizedState = "unrecognized_state"

    /// Whether a second read a moment later may settle the posture.
    public var isTransient: Bool {
        self == .transitional || self == .readFailed
    }
}

/// What one posture read established.
///
/// ``candidates`` is never empty. One candidate means the posture is known (``known``); several
/// mean the read could not tell them apart, and ``indeterminacy`` says why.
public struct FoldPostureObservation: Sendable, Equatable {
    /// Every posture the device may be in.
    public let candidates: Set<FoldPosture>
    /// Why more than one candidate remains; `nil` when the posture is known.
    public let indeterminacy: FoldPostureIndeterminacy?
    /// Where the deciding read came from, such as ``SimulatorHingeLog/source``.
    public let source: String
    /// What was read: hinge state, line time, display activity, backlight. Never app content.
    public let evidence: [String: String]
    /// Whether the supporting display read disagreed with the hinge, such as a closed simulator
    /// whose inner display still reports active. `nil` when no supporting read was compared or
    /// either side named no posture.
    public let activeDisplayStale: Bool?

    /// Creates an observation. An empty `candidates` set means nothing was learned, so it becomes
    /// every posture.
    public init(
        candidates: Set<FoldPosture>,
        indeterminacy: FoldPostureIndeterminacy?,
        source: String,
        evidence: [String: String] = [:],
        activeDisplayStale: Bool? = nil
    ) {
        self.candidates = candidates.isEmpty ? Set(FoldPosture.allCases) : candidates
        self.indeterminacy = self.candidates.count == 1 ? nil : indeterminacy ?? .readFailed
        self.source = source
        self.evidence = evidence
        self.activeDisplayStale = activeDisplayStale
    }

    /// An observation that settled on one posture.
    public static func determined(_ posture: FoldPosture, source: String, evidence: [String: String] = [:]) -> Self {
        Self(candidates: [posture], indeterminacy: nil, source: source, evidence: evidence)
    }

    /// An observation that rules nothing out.
    public static func undetermined(
        _ reason: FoldPostureIndeterminacy,
        source: String,
        evidence: [String: String] = [:]
    ) -> Self {
        Self(candidates: Set(FoldPosture.allCases), indeterminacy: reason, source: source, evidence: evidence)
    }

    /// The posture, when exactly one candidate remains.
    public var known: FoldPosture? {
        candidates.count == 1 ? candidates.first : nil
    }
}

/// Why a posture could not be read at all.
public enum FoldPostureReadError: Error, Sendable, Equatable, LocalizedError {
    /// The device has one integrated display, so it has no hinge posture.
    case singleDisplay

    public var errorDescription: String? {
        switch self {
        case .singleDisplay: "This device has one display, so it has no hinge posture."
        }
    }
}
