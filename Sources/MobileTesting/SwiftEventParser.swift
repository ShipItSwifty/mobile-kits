import Foundation
import MobileCore

/// Reads Swift Testing's saved event stream without interpreting human console output.
///
/// Only issues that fail a test count as failures: known issues and warnings do not. A failing issue that no test
/// function owns, such as one a suite's trait recorded, becomes an errored test case of its own.
public struct SwiftEventParser: Sendable {
    public init() {}
    /// - Parameters:
    ///   - path: Path to the saved Swift Testing event stream.
    ///   - destination: Where the tests ran, when the caller knows. A saved event stream does not say.
    /// - Throws: When the file holds no events or a line other than the last is not JSON. A last line cut short, as
    ///   a crash leaves it, is a diagnostic, and the tests that had not finished are errored.
    public func parse(path: String, destination: TestDestination? = nil) throws -> ParsedTestRun {
        struct State {
            var id: String
            var name: String
            var file: String?
            var line: Int?
            var started: Double?
            var ended: Double?
            var failed = false
            var skipped = false
            var messages: [String] = []
        }
        var states: [String: State] = [:]
        var recognized = false
        var diagnostics: [ParsingDiagnostic] = []
        // Failing issues by the suite (or the whole run) that recorded them.
        var unowned: [String: [String]] = [:]
        // Records are separated by line feeds only. Messages can hold other Unicode line separators.
        let lines = try Data(contentsOf: URL(fileURLWithPath: path)).split(separator: UInt8(ascii: "\n"))
        for (index, line) in lines.enumerated() {
            let decoded: Any
            do {
                decoded = try JSONSerialization.jsonObject(with: Data(line))
            } catch  where index == lines.count - 1 && recognized {
                diagnostics.append(
                    .init(severity: .error, message: "The event stream ends in the middle of a record; the run was cut short", source: path)
                )
                break
            }
            guard let record = decoded as? [String: Any], let payload = record["payload"] as? [String: Any] else { continue }
            recognized = true
            if record["kind"] as? String == "test", payload["kind"] as? String == "function", let id = payload["id"] as? String {
                let location = payload["sourceLocation"] as? [String: Any]
                states[id] = State(
                    id: id, name: payload["displayName"] as? String ?? payload["name"] as? String ?? id,
                    file: location?["filePath"] as? String, line: location?["line"] as? Int)
            }
            if record["kind"] as? String == "event", let id = payload["testID"] as? String, var state = states[id] {
                let instant = (payload["instant"] as? [String: Any])?["absolute"] as? Double
                switch payload["kind"] as? String {
                case "testStarted": state.started = instant
                case "testEnded": state.ended = instant
                case "testSkipped": state.skipped = true
                case "issueRecorded":
                    let issue = payload["issue"] as? [String: Any]
                    if Self.isFailure(issue) {
                        state.failed = true
                        state.messages += Self.messages(payload, issue: issue)
                    }
                default: break
                }
                states[id] = state
            } else if record["kind"] as? String == "event", payload["kind"] as? String == "issueRecorded" {
                let issue = payload["issue"] as? [String: Any]
                if Self.isFailure(issue) {
                    unowned[payload["testID"] as? String ?? "", default: []] += Self.messages(payload, issue: issue)
                }
            }
        }
        guard recognized else { throw MobileKitError.invalidRequest("No Swift Testing event records in \(path)") }
        let functions = states.values.filter { $0.started != nil || $0.skipped }.map { state in
            let selector = Self.selector(forTestID: state.id)
            return ParsedTestCase(
                stableID: "swift-case:" + selector, name: state.name,
                status: state.skipped ? .skipped : state.failed ? .failed : state.ended == nil ? .errored : .passed,
                durationSeconds: state.ended.flatMap { end in state.started.map { max(0, end - $0) } },
                message: state.messages.isEmpty
                    ? (state.ended == nil && !state.skipped ? "Test did not finish" : nil) : state.messages.joined(separator: "\n"),
                file: state.file, line: state.line, rerunSelector: .swiftTestFilter(selector),
                attempts: 1, destinationID: destination?.id)
        }
        let others = unowned.map { id, messages in
            let selector = Self.selector(forTestID: id)
            return ParsedTestCase(
                stableID: "swift-case:" + (id.isEmpty ? "<run>" : selector), name: id.isEmpty ? "Test run" : selector, status: .errored,
                message: messages.joined(separator: "\n"),
                rerunSelector: id.isEmpty ? .unsupported(rawIdentifier: "Test run") : .swiftTestFilter(selector), attempts: 1,
                destinationID: destination?.id)
        }
        let cases = (functions + others).sorted { $0.stableID < $1.stableID }
        return ParsedTestRun(
            runner: .swiftTest, framework: .native, source: path, destinations: destination.map { [$0] } ?? [],
            summary: .init(
                passed: cases.filter { $0.status == .passed }.count, failed: cases.filter { $0.status == .failed }.count,
                skipped: cases.filter { $0.status == .skipped }.count, errored: cases.filter { $0.status == .errored }.count),
            testCases: cases, diagnostics: diagnostics)
    }

    /// Whether a recorded issue fails its test. Swift 6.3 and later say so; before that every issue that is not
    /// known and not a warning does.
    private static func isFailure(_ issue: [String: Any]?) -> Bool {
        if let isFailure = issue?["isFailure"] as? Bool { return isFailure }
        return issue?["isKnown"] as? Bool != true && issue?["severity"] as? String != "warning"
    }

    private static func messages(_ payload: [String: Any], issue: [String: Any]?) -> [String] {
        (payload["messages"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            + [issue?["comment"] as? String].compactMap { $0 }
    }

    /// The stable identity and `swift test --filter` selector for a Swift Testing test ID.
    ///
    /// IDs are `<Module>.<Suite>/<Nested suite>/…/<function>()/<File>.swift:<line>:<column>`. The suite path can be
    /// any depth, so every component is kept except the trailing source location: it moves whenever code above the
    /// test changes, which would give the same test a new identity.
    static func selector(forTestID id: String) -> String {
        var components = id.split(separator: "/", omittingEmptySubsequences: false)
        if components.count > 1, let last = components.last,
            last.range(of: #"\.swift:\d+:\d+$"#, options: .regularExpression) != nil
        {
            components.removeLast()
        }
        return components.joined(separator: "/")
    }
}
