#if os(macOS)
import Foundation
import MobileCore
import Logging
import SwiftyShell
import XcrunKit

/// Parses iOS test results from an `.xcresult` bundle using `xcresulttool`.
///
/// Each test is one ``ParsedTestCase`` per device and configuration, with the result Xcode gave the test. A
/// parameterized test's arguments and a repeated test's iterations are not separate cases: one failing argument
/// fails its test. A test that passed after a failed iteration (`-retry-tests-on-failure`) is flaky and records
/// its `attempts`. An expected failure (`XCTExpectFailure`, `withKnownIssue`) counts as passed and carries
/// `expected_failure` in its metadata.
///
/// The parser intentionally walks the compact JSON emitted by the current
/// `xcresulttool get test-results summary/tests` commands rather than relying on
/// one generated schema type. This keeps the parser more resilient across Xcode
/// releases while still extracting the stable data ShipIt needs for reruns and
/// reporting.
public struct IOSXCResultTestParser: Sendable {
    private let shell: ShellContext
    private let logger: Logger
    private let timeout: Duration
    private let maxConcurrentReads: Int

    /// - Parameters:
    ///   - timeout: Limit for each `xcresulttool` invocation; a stuck read throws
    ///     ``MobileKitError/timedOut(operation:seconds:)``.
    ///   - maxConcurrentReads: How many per-test `test-details` reads run at once for bundles with
    ///     several devices or configurations. The first summary and tests reads stay serial.
    public init(
        shell: ShellContext,
        timeout: Duration = .seconds(120),
        maxConcurrentReads: Int = 6,
        logger: Logger? = nil
    ) {
        self.shell = shell
        self.timeout = timeout
        self.maxConcurrentReads = max(1, maxConcurrentReads)
        self.logger = logger ?? Logger.forType(IOSXCResultTestParser.self)
    }

    /// Parses a `.xcresult` bundle into a normalized test run.
    public func parse(xcresultPath: String) async throws -> ParsedTestRun {
        // xcresulttool may initialize its result database on first read; serialize these reads.
        let summary = try await runXCResultTool("summary") { $0.testResultsSummary(path: xcresultPath, compact: true) }
        let tests = try await runXCResultTool("tests") { $0.testResultsTests(path: xcresultPath, compact: true) }
        let summaryJSON = try decodeJSON(summary.stdout, source: xcresultPath, command: "summary")
        var testsJSON = try decodeJSON(tests.stdout, source: xcresultPath, command: "tests")

        // Aggregate test nodes collapse configurations. Read each test's runs when dimensions vary.
        if let object = testsJSON.objectValue,
            (object.array(for: "testPlanConfigurations")?.count ?? 0) > 1 || (object.array(for: "devices")?.count ?? 0) > 1
        {
            testsJSON = try await enrichRuns(testsJSON, path: xcresultPath)
        }
        let extractor = XCResultTestExtractor(logger: logger)
        let extracted = extractor.extract(fromTestsJSON: testsJSON, summaryJSON: summaryJSON)

        return ParsedTestRun(
            runner: .xcodebuild,
            framework: .native,
            source: xcresultPath,
            destinations: extracted.destinations,
            summary: extracted.summary,
            suites: extracted.suites,
            testCases: extracted.testCases,
            diagnostics: extracted.diagnostics
        )
    }

    private func enrichRuns(_ value: JSONValue, path: String) async throws -> JSONValue {
        let ids = Self.testCaseIDs(in: value)
        guard !ids.isEmpty else { return value }
        logger.info("Reading per-test runs", metadata: ["tests": "\(ids.count)", "concurrency": "\(maxConcurrentReads)"])
        let runs = try await fetchRuns(ids: ids, path: path)
        logger.info("Read per-test runs", metadata: ["tests": "\(runs.count)"])
        return Self.splice(runs, into: value)
    }

    /// Fetches `test-details` for every id, at most `maxConcurrentReads` at a time.
    private func fetchRuns(ids: [String], path: String) async throws -> [String: [JSONValue]] {
        try await withThrowingTaskGroup(of: (String, [JSONValue]).self) { group in
            var results: [String: [JSONValue]] = [:]
            var iterator = ids.makeIterator()
            func addNext(_ group: inout ThrowingTaskGroup<(String, [JSONValue]), Error>) {
                guard let id = iterator.next() else { return }
                group.addTask { (id, try await self.readRuns(id: id, path: path)) }
            }
            for _ in 0..<min(maxConcurrentReads, ids.count) { addNext(&group) }
            while let (id, runs) = try await group.next() {
                results[id] = runs
                addNext(&group)
            }
            return results
        }
    }

    private func readRuns(id: String, path: String) async throws -> [JSONValue] {
        let output = try await runXCResultTool("test-details") { $0.testDetails(testID: id, path: path, compact: true) }
        let details = try decodeJSON(output.stdout, source: path, command: "test-details")
        return details.objectValue?.array(for: "testRuns") ?? []
    }

    /// Identifiers of every test-case node, in document order, without duplicates.
    static func testCaseIDs(in value: JSONValue) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        func walk(_ value: JSONValue) {
            switch value {
            case .object(let object):
                if object.string(for: "nodeType") == "Test Case", let id = object.string(for: "nodeIdentifier") {
                    if seen.insert(id).inserted { ids.append(id) }
                } else {
                    for key in object.keys.sorted() { if let child = object[key] { walk(child) } }
                }
            case .array(let values): values.forEach(walk)
            default: break
            }
        }
        walk(value)
        return ids
    }

    /// Replaces the children of each test-case node that has a non-empty run list.
    static func splice(_ runs: [String: [JSONValue]], into value: JSONValue) -> JSONValue {
        switch value {
        case .object(var object):
            if object.string(for: "nodeType") == "Test Case", let id = object.string(for: "nodeIdentifier") {
                if let found = runs[id], !found.isEmpty { object["children"] = .array(found) }
            } else {
                for key in object.keys.sorted() { if let child = object[key] { object[key] = splice(runs, into: child) } }
            }
            return .object(object)
        case .array(let values):
            return .array(values.map { splice(runs, into: $0) })
        default:
            return value
        }
    }

    private func runXCResultTool(_ read: String, _ operation: (XCResultTool) -> XCResultTool) async throws -> ShellOutput {
        let command = operation(XCResultTool(context: shell)).command().timeout(timeout)
        logger.debug("Running xcresulttool", metadata: ["subcommand": "get test-results \(read)"])
        return try await ToolRunner.run(command, context: shell)
    }

    private func decodeJSON(_ text: String, source: String, command: String) throws -> JSONValue {
        guard let data = text.data(using: .utf8) else {
            throw MobileKitError.unexpectedOutput(tool: "xcresulttool", detail: "\(command) output is not valid UTF-8")
        }

        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw MobileKitError.unexpectedOutput(
                tool: "xcresulttool", detail: "\(command) JSON for \(source) did not decode: \(error.localizedDescription)")
        }
    }
}

extension IOSXCResultTestParser: TestResultParser {
    public func parse(_ input: String) async throws -> ParsedTestRun {
        try await parse(xcresultPath: input)
    }
}

private struct XCResultTestExtractor: Sendable {
    let logger: Logger

    func extract(fromTestsJSON testsJSON: JSONValue, summaryJSON: JSONValue) -> ExtractedRun {
        var suitesByID: [String: ParsedTestSuite] = [:]
        var testCasesByID: [String: ParsedTestCase] = [:]
        var diagnostics: [ParsingDiagnostic] = []

        // Each device the result bundle lists is a destination; tests refer to theirs by device ID or name.
        var destinations: [TestDestination] = []
        var destinationByDevice: [String: TestDestination] = [:]
        for device in testsJSON.objectValue?.array(for: "devices") ?? [] {
            guard let device = device.objectValue else { continue }
            let destination = TestDestination.xcode(platformName: device.string(for: "platform"), name: device.string(for: "deviceName"))
            if !destinations.contains(destination) { destinations.append(destination) }
            if let id = device.string(for: "deviceId") { destinationByDevice[id] = destination }
            if let name = device.string(for: "deviceName") { destinationByDevice[name] = destination }
        }
        var dimensions: [String: JSONValue] = [:]
        if let devices = testsJSON.objectValue?.array(for: "devices"), devices.count == 1, let device = devices.first?.objectValue {
            dimensions["_device"] = device["deviceName"]
            dimensions["_deviceID"] = device["deviceId"]
            dimensions["_runtime"] = device["osVersion"]
        }
        if let configurations = testsJSON.objectValue?.array(for: "testPlanConfigurations"), configurations.count == 1 {
            dimensions["_configuration"] = configurations.first?.objectValue?["configurationName"]
        }
        let nodes = collectObjects(from: testsJSON, context: dimensions)
        for node in nodes {
            let nodeType = node.string(for: "nodeType") ?? node.string(for: "type") ?? node.string(for: "kind")
            let identifier =
                node.string(for: "_testIdentifier")
                ?? node.string(for: "nodeIdentifier")
                ?? node.string(for: "identifier")
                ?? node.string(for: "id")
                ?? node.string(for: "testIdentifierURL")
                ?? node.string(for: "name")

            let children =
                node.array(for: "subtests")
                ?? node.array(for: "children")
                ?? node.array(for: "tests")
                ?? []

            if !children.isEmpty {
                let suiteName = node.string(for: "name") ?? identifier ?? "Unnamed Suite"
                let suiteID = "xcresult-suite:\(identifier ?? suiteName)"
                let childIDs = children.compactMap { child -> String? in
                    guard let childObject = child.objectValue else { return nil }
                    let childIdentifier =
                        childObject.string(for: "identifier")
                        ?? childObject.string(for: "id")
                        ?? childObject.string(for: "testIdentifierURL")
                        ?? childObject.string(for: "name")
                    return childIdentifier.map { "xcresult-case:\($0)" }
                }

                suitesByID[suiteID] = ParsedTestSuite(
                    name: suiteName,
                    stableID: suiteID,
                    file: node.string(for: "sourceFileName"),
                    testCaseIDs: childIDs
                )
            }

            if let nodeType,
                ["Test Plan", "Test Suite", "Unit test bundle", "UI test bundle", "Failure Message"].contains(nodeType)
                    || (["Device", "Test Plan Configuration"].contains(nodeType)
                        && children.contains(where: { child in
                            ["Test Case Run", "Device", "Test Plan Configuration"].contains(
                                child.objectValue?.string(for: "nodeType") ?? "")
                        }))
            {
                continue
            }
            guard let identifier, let status = status(of: node, type: nodeType) else { continue }

            let suiteName = node.string(for: "parentName") ?? inferredSuiteName(from: identifier)
            let selector = onlyTestingSelector(from: identifier).map { value in
                if identifier.split(separator: "/").count < 3, let target = node.string(for: "_testTarget") { return target + "/" + value }
                return value
            }
            // The first failure below the node supplies both the message and, when the node has none, the location.
            // It is nested when an argument or a repetition failed.
            let failure = firstFailureMessage(below: node)
            let failureMessage = status == .failed || status == .errored ? failure : nil
            let repetitions = repetitions(below: node)
            let flaky = status == .passed && repetitions.failed
            let dimensions = [node.string(for: "_configuration"), node.string(for: "_device")].compactMap { $0 }
            let stableID = "xcresult-case:\(identifier)" + (dimensions.isEmpty ? "" : ":" + dimensions.joined(separator: ":"))

            let parsed = ParsedTestCase(
                stableID: stableID,
                suite: suiteName,
                name: displayName(from: identifier),
                status: status,
                durationSeconds: node.double(for: "durationInSeconds") ?? node.double(for: "duration")
                    ?? node.double(for: "durationSeconds"),
                message: node.string(for: "failureText") ?? node.string(for: "summary") ?? node.string(for: "message")
                    ?? failureMessage?.string(for: "name"),
                file: node.string(for: "sourceFileName") ?? node.object(for: "sourceLocation")?.string(for: "filePath")
                    ?? failureMessage?.object(for: "sourceLocation")?.string(for: "filePath"),
                line: node.int(for: "sourceLineNumber") ?? node.int(for: "lineNumber")
                    ?? node.object(for: "sourceLocation")?.int(for: "lineNumber")
                    ?? failureMessage?.object(for: "sourceLocation")?.int(for: "lineNumber"),
                rerunSelector: selector.map(TestRerunSelector.xcodeOnlyTesting),
                metadata: [
                    "configuration": node.string(for: "_configuration"), "device": node.string(for: "_device"),
                    "device_id": node.string(for: "_deviceID"), "runtime": node.string(for: "_runtime"),
                    "expected_failure": isExpectedFailure(node) ? "true" : nil, "flaky": flaky ? "true" : nil,
                    "first_failure": flaky ? failure?.string(for: "name").map { String($0.prefix(500)) } : nil,
                ].compactMapValues { $0 },
                attempts: repetitions.failed ? repetitions.count : nil,
                totalDurationSeconds: repetitions.failed ? repetitions.seconds : nil,
                destinationID: (node.string(for: "_deviceID").flatMap { destinationByDevice[$0] }
                    ?? node.string(for: "_device").flatMap { destinationByDevice[$0] })?.id
            )
            // Two nodes for one test and environment are runs of the same test: the worse one decides.
            if let known = testCasesByID[stableID], severity(known.status) >= severity(parsed.status) { continue }
            testCasesByID[stableID] = parsed
        }

        if testCasesByID.isEmpty {
            diagnostics.append(
                ParsingDiagnostic(
                    severity: .warning,
                    message: "xcresulttool test structure did not expose individual test cases."
                )
            )
        }

        var summary = summarize(testCases: Array(testCasesByID.values), summaryJSON: summaryJSON)
        // The bundle's own failure count is a second source: a failure the tree did not show must not read as a pass.
        let failing = summary.failed + summary.errored
        let declared = summaryJSON.objectValue?.int(for: "failedTests") ?? 0
        let environments =
            (
                testsJSON.objectValue?.array(for: "devices")?.count ?? 0,
                testsJSON.objectValue?.array(for: "testPlanConfigurations")?.count ?? 0
            )
        if declared > failing, failing == 0 || environments.0 <= 1 && environments.1 <= 1 {
            logger.warning("Result bundle declares more failures than its tests show", metadata: ["declared": "\(declared)"])
            diagnostics.append(
                ParsingDiagnostic(
                    severity: failing == 0 ? .error : .warning,
                    message: "The result bundle declares \(declared) failed tests but its test tree shows \(failing)."))
            summary = TestSummary(
                passed: summary.passed, failed: declared - summary.errored, skipped: summary.skipped, flaky: summary.flaky,
                errored: summary.errored)
        }
        let suites = suitesByID.values.sorted { $0.name < $1.name }
        let testCases = testCasesByID.values.sorted { $0.stableID < $1.stableID }

        return ExtractedRun(summary: summary, suites: suites, testCases: testCases, diagnostics: diagnostics, destinations: destinations)
    }

    private func summarize(testCases: [ParsedTestCase], summaryJSON: JSONValue) -> TestSummary {
        let flaky = testCases.filter { $0.metadata?["flaky"] == "true" }.count
        if testCases.contains(where: { $0.metadata?["configuration"] != nil || $0.metadata?["device"] != nil }) {
            return .init(
                passed: testCases.filter { $0.status == .passed }.count, failed: testCases.filter { $0.status == .failed }.count,
                skipped: testCases.filter { $0.status == .skipped }.count, flaky: flaky,
                errored: testCases.filter { $0.status == .errored }.count)
        }
        if let object = summaryJSON.objectValue {
            let metrics = object.object(for: "metrics") ?? object.object(for: "summary") ?? object
            let passed =
                metrics.int(for: "passedTests").map { $0 + (metrics.int(for: "expectedFailures") ?? 0) }
                ?? metrics.int(for: "testsCount")
                .flatMap { total in
                    let skipped = metrics.int(for: "skippedTests") ?? metrics.int(for: "testsSkippedCount") ?? 0
                    let failed = metrics.int(for: "failedTests") ?? metrics.int(for: "testsFailedCount") ?? 0
                    return max(total - skipped - failed, 0)
                }
            let failed = max(
                metrics.int(for: "failedTests") ?? metrics.int(for: "testsFailedCount") ?? 0,
                testCases.filter { $0.status == .failed }.count)
            let skipped =
                metrics.int(for: "skippedTests") ?? metrics.int(for: "testsSkippedCount")
                ?? testCases.filter { $0.status == .skipped }.count
            let errored = metrics.int(for: "testsErroredCount") ?? testCases.filter { $0.status == .errored }.count
            return TestSummary(
                passed: passed ?? testCases.filter { $0.status == .passed }.count,
                failed: failed,
                skipped: skipped,
                flaky: flaky,
                errored: errored
            )
        }

        return TestSummary(
            passed: testCases.filter { $0.status == .passed }.count,
            failed: testCases.filter { $0.status == .failed }.count,
            skipped: testCases.filter { $0.status == .skipped }.count,
            flaky: flaky,
            errored: testCases.filter { $0.status == .errored }.count
        )
    }

    /// The node's own result, which Xcode derives from everything below it. A test without one takes the worst
    /// result of its arguments or repetitions.
    private func status(of node: [String: JSONValue], type: String?) -> TestCaseStatus? {
        if let own = reportedStatus(of: node, type: type) { return own }
        guard type == "Test Case" || type == "Test Case Run" else { return nil }
        return descendants(of: node).filter { ["Arguments", "Repetition"].contains($0.string(for: "nodeType") ?? "") }
            .compactMap { reportedStatus(of: $0, type: "Test Case Run") }.max { severity($0) < severity($1) }
    }

    private func severity(_ status: TestCaseStatus) -> Int {
        switch status {
        case .failed: 3
        case .errored: 2
        case .passed, .flaky: 1
        case .skipped: 0
        }
    }

    private func statusText(of node: [String: JSONValue]) -> String? {
        (node.string(for: "testStatus") ?? node.string(for: "status") ?? node.string(for: "result") ?? node.string(for: "outcome"))?
            .lowercased()
    }

    private func isExpectedFailure(_ node: [String: JSONValue]) -> Bool { statusText(of: node) == "expected failure" }

    /// Every node below `node`, in document order.
    private func descendants(of node: [String: JSONValue]) -> [[String: JSONValue]] {
        (node.array(for: "children") ?? []).compactMap(\.objectValue).flatMap { [$0] + descendants(of: $0) }
    }

    private func firstFailureMessage(below node: [String: JSONValue]) -> [String: JSONValue]? {
        descendants(of: node).first { $0.string(for: "nodeType") == "Failure Message" }
    }

    /// How often the test ran when repetitions are recorded, whether one failed, and the time all took. Each argument
    /// of a parameterized test repeats on its own, so the count is that of the most repeated one.
    private func repetitions(below node: [String: JSONValue]) -> (count: Int, failed: Bool, seconds: Double) {
        var result = (count: 0, failed: false, seconds: 0.0)
        for parent in [node] + descendants(of: node) {
            let runs = (parent.array(for: "children") ?? []).compactMap(\.objectValue).filter { $0.string(for: "nodeType") == "Repetition" }
            result.count = max(result.count, runs.count)
            result.failed = result.failed || runs.contains { reportedStatus(of: $0, type: "Repetition") == .failed }
            result.seconds += runs.reduce(0) { $0 + ($1.double(for: "durationInSeconds") ?? 0) }
        }
        return result
    }

    private func reportedStatus(of node: [String: JSONValue], type: String?) -> TestCaseStatus? {
        switch statusText(of: node) {
        case "success", "passed", "expected failure": return .passed
        case "failure", "failed": return .failed
        case "skipped": return .skipped
        case "error", "errored": return .errored
        // Xcode reports a test it has no result for, such as one the runner never finished, as "unknown".
        case "unknown" where type == "Test Case" || type == "Test Case Run": return .errored
        default: return nil
        }
    }

    /// The nodes that can describe a suite or a test. Below a test case only its runs per device and configuration
    /// count; arguments, repetitions, and messages are details of the test.
    private func collectObjects(
        from value: JSONValue, context: [String: JSONValue] = [:], insideTestCase: Bool = false
    ) -> [[String: JSONValue]] {
        let runTypes = ["Test Case Run", "Test Plan Configuration", "Device"]
        switch value {
        case .object(let raw):
            var inherited = context
            let type = raw.string(for: "nodeType")
            if type == "Test Plan Configuration" { inherited["_configuration"] = raw["name"] }
            if let configuration = raw["configurationName"] { inherited["_configuration"] = configuration }
            if let device = raw["deviceName"] { inherited["_device"] = device }
            if type == "Device" { inherited["_device"] = raw["name"] }
            if type == "UI test bundle" || type == "Unit test bundle" { inherited["_testTarget"] = raw["name"] }
            if type == "Test Case" { inherited["_testIdentifier"] = raw["nodeIdentifier"] ?? raw["identifier"] }
            var object = raw
            for (key, value) in inherited { object[key] = value }
            let children = raw.values.flatMap {
                collectObjects(from: $0, context: inherited, insideTestCase: insideTestCase || type == "Test Case")
            }
            if type == "Test Case" { return children.contains { $0.string(for: "result") != nil } ? children : [object] }
            if insideTestCase, !runTypes.contains(type ?? "") { return children }
            return [object] + children
        case .array(let array): return array.flatMap { collectObjects(from: $0, context: context, insideTestCase: insideTestCase) }
        default: return []
        }
    }

    private func displayName(from identifier: String) -> String {
        if let last = identifier.split(separator: "/").last {
            return String(last)
        }
        return identifier
    }

    private func inferredSuiteName(from identifier: String) -> String? {
        let parts = identifier.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return parts.dropLast().joined(separator: "/")
    }

    private func onlyTestingSelector(from identifier: String) -> String? {
        let parts = identifier.split(separator: "/")
        guard parts.count >= 3 else { return identifier }
        return "\(parts[0])/\(parts[1])/\(parts[2])"
    }
}

private struct ExtractedRun: Sendable {
    let summary: TestSummary
    let suites: [ParsedTestSuite]
    let testCases: [ParsedTestCase]
    let diagnostics: [ParsingDiagnostic]
    let destinations: [TestDestination]
}

extension Dictionary where Key == String, Value == JSONValue {
    fileprivate func string(for key: String) -> String? {
        self[key]?.stringValue
    }

    fileprivate func int(for key: String) -> Int? {
        self[key]?.intValue
    }

    fileprivate func double(for key: String) -> Double? {
        if let double = self[key]?.doubleValue {
            return double
        }
        if let int = self[key]?.intValue {
            return Double(int)
        }
        return nil
    }

    fileprivate func object(for key: String) -> [String: JSONValue]? {
        self[key]?.objectValue
    }

    fileprivate func array(for key: String) -> [JSONValue]? {
        self[key]?.arrayValue
    }
}
#endif
