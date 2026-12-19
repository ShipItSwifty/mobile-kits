import Foundation
import XcrunKit

/// The hinge state an iOS simulator's SpringBoard writes to the unified log.
///
/// SpringBoard writes one Default-level `Sending MagicPose event to client` line, carrying
/// `hingeState:Closed|PartiallyOpen|OpenFlat`, at boot and on every hinge change, and the simulator
/// keeps it since boot. The last line wins. This is the only host-side signal that tells half open
/// from open; `devicectl`'s display flags cannot.
///
/// The line format is private to the simulator runtime, so anything else is reported as missing or
/// malformed rather than guessed.
public enum SimulatorHingeLog {
    /// The observation source name for a read that the hinge log decided.
    public static let source = "simulator_hinge_log"

    /// Text every hinge line carries.
    public static let marker = "Sending MagicPose event to client"

    /// The `log show` predicate. It also pins the process, because without it the `log` tool's own
    /// command line matches.
    public static let predicate = #"process == "SpringBoard" AND eventMessage CONTAINS "Sending MagicPose event to client""#

    /// The window read first, because it is fast.
    public static let recentWindow = SimctlLogDuration.minutes(2)

    /// The `log show` options for one read of `window`: compact style and the hinge predicate.
    public static func options(window: SimctlLogDuration) -> SimctlLogShowOptions {
        SimctlLogShowOptions(last: window, style: .compact, predicate: predicate)
    }

    /// One parsed hinge line.
    public struct Entry: Sendable, Equatable {
        /// When the line was written.
        public let time: Date
        /// The timestamp as the log wrote it, `yyyy-MM-dd HH:mm:ss.SSS`.
        public let timestamp: String
        /// The raw `hingeState:` value.
        public let hingeState: String

        /// Creates an entry.
        public init(time: Date, timestamp: String, hingeState: String) {
            self.time = time
            self.timestamp = timestamp
            self.hingeState = hingeState
        }

        /// The posture ``hingeState`` names, or `nil` for a value outside the three.
        public var posture: FoldPosture? {
            switch hingeState {
            case "Closed": .closed
            case "PartiallyOpen": .halfOpened
            case "OpenFlat": .opened
            default: nil
            }
        }
    }

    /// What one log read's last hinge line was.
    public enum Line: Sendable, Equatable {
        /// A parsed line.
        case entry(Entry)
        /// No hinge line in the window.
        case missing
        /// A hinge line this build cannot parse, as written (flattened and truncated).
        case malformed(String)
    }

    /// Longest raw text kept in a ``Line/malformed(_:)`` value or in evidence.
    public static let maxEvidenceLength = 200

    /// The last hinge line in `output` (`log show --style compact`), whose timestamps are in `timeZone`.
    public static func lastLine(in output: String, timeZone: TimeZone) -> Line {
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.contains(marker) }) else {
            return .missing
        }
        let text = String(line)
        let timestamp = String(text.prefix(23))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        guard let time = formatter.date(from: timestamp), let range = text.range(of: "hingeState:") else {
            return .malformed(truncated(text))
        }
        let state = String(text[range.upperBound...].prefix { !$0.isWhitespace })
        guard !state.isEmpty else { return .malformed(truncated(text)) }
        return .entry(Entry(time: time, timestamp: timestamp, hingeState: state))
    }

    /// `text` on one line, cut to ``maxEvidenceLength``.
    static func truncated(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return flat.count > maxEvidenceLength ? String(flat.prefix(maxEvidenceLength - 1)) + "…" : flat
    }
}
