import Foundation
import Logging
import MobileCore
import SwiftyShell

/// One process running on this Mac, as `ps` reports it.
public struct HostProcess: Sendable, Hashable {
    public var processIdentifier: Int32
    /// The arguments joined by spaces, as `ps` prints them; the original quoting is not preserved.
    /// It can contain anything passed on the command line, so avoid logging it.
    public var commandLine: String

    public init(processIdentifier: Int32, commandLine: String) {
        self.processIdentifier = processIdentifier
        self.commandLine = commandLine
    }
}

extension SimulatorManager {
    /// `xcodebuild test` and `test-without-building` runs whose destination names `udid` by `id=`.
    ///
    /// Such a run drives the simulator without taking a ``DeviceClaim``, so callers about to claim
    /// one can check for it. A run that selects its destination by name is not detected, and an
    /// empty result does not reserve the device: a run can start right afterwards.
    public func xcodebuildTestRuns(udid: String) async throws -> [HostProcess] {
        logger.info("Looking for xcodebuild test runs", metadata: ["udid": "\(udid)"])
        let output: ShellOutput
        do {
            // `-ww` keeps `ps` from cutting long command lines to a terminal width.
            output = try await ToolRunner.run(
                Command("ps", arguments: ["-axww", "-o", "pid=,args="]).timeout(.seconds(30)), context: shell)
        } catch {
            logger.error("Listing processes failed", metadata: ["udid": "\(udid)", "error": "\(type(of: error))"])
            throw error
        }
        let runs = Self.parseProcesses(output.stdout).filter { Self.isXcodebuildTestRun($0.commandLine, udid: udid) }
        logger.info("Looked for xcodebuild test runs", metadata: ["udid": "\(udid)", "count": "\(runs.count)"])
        return runs
    }

    static func parseProcesses(_ listing: String) -> [HostProcess] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]) else { return nil }
            return HostProcess(processIdentifier: pid, commandLine: fields[1].trimmingCharacters(in: .whitespaces))
        }
    }

    static func isXcodebuildTestRun(_ commandLine: String, udid: String) -> Bool {
        let words = commandLine.split(whereSeparator: \.isWhitespace)
        guard words.contains(where: { $0 == "xcodebuild" || $0.hasSuffix("/xcodebuild") }),
            words.contains(where: { $0 == "test" || $0 == "test-without-building" })
        else { return false }
        // A destination is `key=value` pairs separated by commas, and its platform value has a space.
        return words.contains { word in
            word.split(separator: ",").contains { $0.caseInsensitiveCompare("id=\(udid)") == .orderedSame }
        }
    }
}
