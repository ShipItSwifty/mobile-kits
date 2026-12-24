import Foundation
import GradleKit
import MobileBuild
import MobileCore
import SwiftyShell
import TestCommons
import Testing

@testable import MobileTesting

/// Real reports whose failures are easy to lose: parameterized, repeated, and crashed tests.
@Suite("Result accuracy on real output")
struct RealResultAccuracyTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/real")

    private func test(_ name: String, in run: ParsedTestRun) throws -> ParsedTestCase {
        try #require(run.testCases.first { $0.name == name }, "no test named \(name)")
    }

    // MARK: xcresult

    #if os(macOS)
    private func parse(summary: String, tests: String) async throws -> ParsedTestRun {
        let executor = MockExecutor { command, _ in
            ShellOutput(stdout: command.arguments.contains("summary") ? summary : tests, exitCode: 0)
        }
        return try await IOSXCResultTestParser(shell: ShellContext(executor: executor)).parse(xcresultPath: "real.xcresult")
    }

    private func parse(_ directory: String) async throws -> ParsedTestRun {
        func text(_ name: String) throws -> String {
            try String(contentsOf: Self.root.appendingPathComponent("\(directory)/\(name).json"), encoding: .utf8)
        }
        return try await parse(summary: text("summary"), tests: text("tests"))
    }

    @Test("One failing argument fails a parameterized test, however many later arguments pass")
    func parameterized() async throws {
        let run = try await parse("xcresult-parameterized")
        #expect(run.testCases.count == 7, "arguments are not tests of their own")
        #expect(run.summary == .init(passed: 5, failed: 2))
        let failing = try test("firstArgumentFails(value:)", in: run)
        #expect(failing.status == .failed)
        #expect(failing.message?.contains("value != 1") == true)
        #expect(failing.file == "/project/Tests/ProbeTests/ProbeTests.swift")
        #expect(failing.line == 9)
        #expect(failing.attempts == nil)
        #expect(try test("knownIssue()", in: run).status == .passed)
        #expect(try test("knownIssue()", in: run).metadata?["expected_failure"] == "true")
        #expect(run.diagnostics.isEmpty)
    }

    @Test("A test that fails one of its iterations failed")
    func iterations() async throws {
        let run = try await parse("xcresult-iterations")
        #expect(run.summary == .init(passed: 2, failed: 1))
        let failing = try test("testFailsFirstIterationOnly()", in: run)
        #expect(failing.status == .failed)
        #expect(failing.attempts == 3)
        #expect(failing.message == "failed - first iteration fails")
        #expect(try test("testPasses()", in: run).attempts == nil, "repeating a passing test does not make it flaky")
    }

    @Test("A test that passed on a retry is flaky, with its first failure")
    func retried() async throws {
        let run = try await parse("xcresult-retry")
        #expect(run.summary == .init(passed: 3, flaky: 1))
        let flaky = try test("testFailsFirstIterationOnly()", in: run)
        #expect(flaky.status == .passed)
        #expect(flaky.attempts == 2)
        #expect(flaky.message == nil)
        #expect(flaky.metadata?["flaky"] == "true")
        #expect(flaky.metadata?["first_failure"] == "failed - first iteration fails")
        #expect(try #require(flaky.totalDurationSeconds) > 0.004)
    }

    @Test("Failures the summary declares but the tests do not show are never dropped")
    func declaredFailures() async throws {
        let tests = """
            {"testNodes": [{"nodeType": "Test Case", "name": "a()", "nodeIdentifier": "S/a()", "result": "Passed"}],
             "devices": [{"deviceName": "iPhone", "deviceId": "D"}], "testPlanConfigurations": [{"configurationName": "C"}]}
            """
        let run = try await parse(summary: #"{"failedTests": 1, "passedTests": 1}"#, tests: tests)
        #expect(run.summary == .init(passed: 1, failed: 1))
        #expect(run.diagnostics.contains { $0.severity == .error })
    }

    @Test("A test Xcode has no result for is errored")
    func unknownResult() async throws {
        let tests = #"{"testNodes": [{"nodeType": "Test Case", "name": "a()", "nodeIdentifier": "S/a()", "result": "unknown"}]}"#
        #expect(try await parse(summary: "{}", tests: tests).summary.errored == 1)
    }
    #endif

    // MARK: JUnit

    @Test("Without a retry plugin, repeated Gradle entries are separate invocations and keep their failures")
    func gradleParameterized() async throws {
        let project = Self.root.appendingPathComponent("gradle-parameterized")
        let run = try #require(try await GradleTestResults.read(projectDirectory: project.path, task: ":test"))
        #expect(run.summary == .init(passed: 3, failed: 2))
        #expect(run.testCases.filter { $0.status == .failed }.map(\.name).sorted() == ["check", "row"])
        #expect(Set(run.testCases.map(\.stableID)).count == 5)
        let offline = try await NativeResultReader().read(project.appendingPathComponent("build/test-results/test").path)
        #expect(offline.summary == run.summary)
    }

    @Test("A caller can say what repeats are; only the shape of a retry is ever folded")
    func explicitRepeats() async throws {
        let directory = Self.root.appendingPathComponent("gradle-parameterized/build/test-results/test").path
        let attempts = try await JUnitTestParser().parse(reportDirectory: directory, repeatedCases: .attempts)
        #expect(try test("row", in: attempts).attempts == 2, "failed, then passed")
        #expect(attempts.testCases.filter { $0.name == "check" }.count == 3, "a retry stops at the first pass")
        let retried = Self.root.appendingPathComponent("gradle-test-retry/build/test-results/test").path
        let separate = try await JUnitTestParser().parse(reportDirectory: retried, repeatedCases: .separate)
        #expect(separate.testCases.count == 7)
    }

    @Test(
        "Retries are found where a build configures them", arguments: ["build-logic/src/main/kotlin/tests.gradle.kts", "app/build.gradle"])
    func retryConfiguration(path: String) throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let report = scratch.url.appendingPathComponent("app/build/test-results/test/TEST-a.xml")
        #expect(!GradleRetryConfiguration.isPresent(root: scratch.url, report: report))
        let script = scratch.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("// maxRetries = 2\n".utf8).write(to: script)
        #expect(!GradleRetryConfiguration.isPresent(root: scratch.url, report: report))
        try Data("retry { maxRetries = 2 }\n".utf8).write(to: script)
        #expect(GradleRetryConfiguration.isPresent(root: scratch.url, report: report))
    }

    // MARK: Jest

    @Test("A test file that did not compile is an errored test with Jest's message", arguments: [true, false])
    func jestBrokenSuite(alone: Bool) async throws {
        let name = alone ? "suite-does-not-compile" : "one-suite-does-not-compile"
        let run = try await JestJSONTestParser().parse(
            jsonFilePath: Self.root.appendingPathComponent("jest/\(name).json").path, identityRoot: "/project")
        #expect(run.summary == .init(passed: alone ? 0 : 1, errored: 1))
        #expect(run.hasResults)
        let broken = try #require(run.testCases.first { $0.status == .errored })
        #expect(broken.suite == "__tests__/broken.test.js")
        #expect(broken.message?.contains("Cannot find module './does-not-exist'") == true)
        #expect(broken.rerunSelector == .unsupported(rawIdentifier: "__tests__/broken.test.js"))
    }

    // MARK: Swift Testing events

    private static let events = root.appendingPathComponent("swift-test-mixed/events.jsonl")

    private func parseEvents(_ transform: (String) -> String) throws -> ParsedTestRun {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let file = scratch.url.appendingPathComponent("events.jsonl")
        try transform(String(contentsOf: Self.events, encoding: .utf8)).write(to: file, atomically: true, encoding: .utf8)
        return try SwiftEventParser().parse(path: file.path)
    }

    @Test("A warning and a known issue do not fail a test")
    func swiftWarnings() throws {
        let run = try SwiftEventParser().parse(path: Self.events.path)
        #expect(run.summary == .init(passed: 3, failed: 1))
        #expect(run.testCases.first { $0.status == .failed }?.name == "firstArgumentFails(value:)")
    }

    @Test("A stream cut short keeps what finished and errors what did not")
    func swiftTruncated() throws {
        let run = try parseEvents { text in
            // Up to the middle of the record that ends the last two tests.
            let end = text.range(of: #""kind":"testEnded""#).map { text.index($0.lowerBound, offsetBy: 10) } ?? text.endIndex
            return String(text[..<end])
        }
        #expect(run.summary.errored > 0)
        #expect(run.summary.failed == 1)
        #expect(run.diagnostics.contains { $0.severity == .error })
        #expect(throws: (any Error).self) { try parseEvents { $0.replacingOccurrences(of: "\n", with: "\n{broken\n") } }
    }

    @Test("A message with a Unicode line separator does not split its record")
    func swiftLineSeparators() throws {
        let run = try parseEvents { $0.replacingOccurrences(of: "Expectation failed", with: "Expectation\u{2028}failed") }
        #expect(run.summary == .init(passed: 3, failed: 1))
    }

    @Test("A failing issue that no test function owns is not lost")
    func swiftSuiteIssue() throws {
        let run = try parseEvents { text in
            text + #"{"kind":"event","payload":{"issue":{"isFailure":true},"kind":"issueRecorded","messages":[{"text":"setup failed"}],"#
                + #""testID":"ProbeTests.ParamSuite"},"version":"6.4.0"}"# + "\n"
        }
        let issue = try #require(run.testCases.first { $0.status == .errored })
        #expect(issue.name == "ProbeTests.ParamSuite")
        #expect(issue.message == "setup failed")
        #expect(run.summary.errored == 1)
    }
}

@Suite("Runner accuracy")
struct RunnerAccuracyTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/real")

    /// An executor that writes the reports a real `swift test` left in `directory`.
    private func swiftTest(_ directory: String, exitCode: Int32) -> SwiftPMTestRunner {
        let source = Self.fixtures.appendingPathComponent(directory)
        return SwiftPMTestRunner(
            shell: ShellContext(
                executor: MockExecutor { command, _ in
                    let option = try #require(command.arguments.first { $0.hasPrefix("--event-stream-output-path=") })
                    let events = URL(fileURLWithPath: String(option.dropFirst("--event-stream-output-path=".count)))
                    for name in ["events.jsonl", "xctest.xml"] {
                        try Data(contentsOf: source.appendingPathComponent(name)).write(
                            to: events.deletingLastPathComponent().appendingPathComponent(name))
                    }
                    return ShellOutput(exitCode: exitCode)
                }))
    }

    @Test("swift test reports XCTest failures next to Swift Testing's")
    func swiftPMMixed() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let execution = try await swiftTest("swift-test-mixed", exitCode: 1).run(packagePath: ".", outputDirectory: scratch.url.path)
        #expect(execution.run.summary == .init(passed: 5, failed: 2))
        let legacy = try #require(execution.run.testCases.first { $0.name == "testFailsFirstIterationOnly" })
        #expect(legacy.status == .failed)
        #expect(legacy.rerunSelector == .swiftTestFilter("ProbeTests.LegacyTests/testFailsFirstIterationOnly"))
        #expect(!legacy.stableID.hasPrefix("input-"))
        #expect(!execution.isIncomplete)
    }

    @Test("A package with only XCTest tests has results")
    func swiftPMXCTestOnly() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let execution = try await swiftTest("swift-test-xctest-only", exitCode: 0).run(
            packagePath: ".", outputDirectory: scratch.url.path)
        #expect(execution.run.summary == .init(passed: 3))
    }

    @Test("Reports of an earlier swift test run are never read as this run's")
    func swiftPMStaleReports() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        for name in ["events.jsonl", "xctest.xml"] {
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent("swift-test-xctest-only/\(name)"), to: scratch.url.appendingPathComponent(name))
        }
        let runner = SwiftPMTestRunner(shell: ShellContext(executor: MockExecutor { _, _ in ShellOutput(exitCode: 1) }))
        await #expect(throws: TestExecutionFailure.self) { try await runner.run(packagePath: ".", outputDirectory: scratch.url.path) }
    }

    @Test("An existing result bundle is refused before xcodebuild runs")
    func existingResultBundle() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let bundle = scratch.url.appendingPathComponent("old.xcresult")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let executor = MockExecutor(stdout: "")
        await #expect(throws: MobileKitError.self) {
            try await XcodeTestRunner(shell: ShellContext(executor: executor)).testWithoutBuilding(
                xctestrun: "/tmp/App.xctestrun", destination: .simulator(udid: "U"), resultBundlePath: bundle.path)
        }
        #expect(executor.recordedCommands.isEmpty)
    }

    private func gradle(_ log: String, exitCode: Int32, task: String, reports: [String: String]) async throws -> TestExecution {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let root = scratch.url
        let executor = MockExecutor { _, _ in
            for (directory, xml) in reports {
                let url = root.appendingPathComponent(directory)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data(xml.utf8).write(to: url.appendingPathComponent("TEST-a.xml"))
            }
            return ShellOutput(stdout: log, exitCode: exitCode)
        }
        return try await GradleTestRunner(shell: ShellContext(executor: executor)).run(
            task: GradleTask(task), in: GradleProject(directory: root.path), continueAfterFailure: true)
    }

    private static let passing = #"<testsuite name="a.T" tests="1"><testcase name="ok" classname="a.T"/></testsuite>"#
    private static let failing =
        #"<testsuite name="a.T" tests="1" failures="1"><testcase name="no" classname="a.T"><failure message="x"/></testcase></testsuite>"#

    @Test("A command that failed without a failing test is an incomplete run, not a pass")
    func incomplete() async throws {
        let execution = try await gradle(
            "BUILD FAILED in 1s\n", exitCode: 1, task: ":app:testDebugUnitTest",
            reports: ["app/build/test-results/testDebugUnitTest": Self.passing])
        #expect(execution.isIncomplete)
        #expect(execution.run.diagnostics.contains { $0.severity == .error && $0.message == execution.incompleteReason })
        #expect(execution.run.summary == .init(passed: 1))
    }

    @Test("A module that did not compile is named even when another module's tests failed")
    func incompleteWithFailures() async throws {
        let log = "> Task :lib:compileDebugKotlin FAILED\n> Task :app:testDebugUnitTest FAILED\nBUILD FAILED in 1s\n"
        let reports = ["app/build/test-results/testDebugUnitTest": Self.failing]
        let execution = try await gradle(log, exitCode: 1, task: "testDebugUnitTest", reports: reports)
        #expect(execution.incompleteReason?.contains(":lib:compileDebugKotlin") == true)
        #expect(execution.incompleteReason?.contains(":app:") == false)
        let complete = try await gradle(
            "> Task :app:testDebugUnitTest FAILED\nBUILD FAILED\n", exitCode: 1, task: "testDebugUnitTest", reports: reports)
        #expect(!complete.isIncomplete)
    }

    @Test("An aggregate test task reads the results of the variant tasks it runs")
    func aggregateTask() async throws {
        let execution = try await gradle(
            "> Task :app:testReleaseUnitTest FAILED\nBUILD FAILED\n", exitCode: 1, task: ":app:test",
            reports: ["app/build/test-results/testDebugUnitTest": Self.passing, "app/build/test-results/testReleaseUnitTest": Self.failing])
        #expect(execution.run.summary == .init(passed: 1, failed: 1))
        #expect(!execution.isIncomplete)
    }

    @Test("Jest's evidence is the command that ran, and only npm gets a separator", arguments: JSPackageManager.allCases)
    func jestSeparator(manager: JSPackageManager) async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try Data(#"{"scripts": {"test": "jest"}}"#.utf8).write(to: scratch.url.appendingPathComponent("package.json"))
        try FileManager.default.createDirectory(at: scratch.url.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        let report = try Data(contentsOf: Self.fixtures.appendingPathComponent("jest/one-suite-does-not-compile.json"))
        let executor = MockExecutor { command, _ in
            let index = try #require(command.arguments.firstIndex(of: "--outputFile"))
            try report.write(to: URL(fileURLWithPath: command.arguments[index + 1]))
            return ShellOutput(exitCode: 1)
        }
        let shell = ShellContext(executor: executor)
        let execution = try await JestTestRunner(shell: shell).run(
            project: JavaScriptProject(root: scratch.url.path, shell: shell, packageManager: manager))
        let command = try #require(executor.recordedCommands.last)
        #expect(command.arguments.contains("--") == (manager == .npm))
        #expect(execution.command == [command.executableName] + command.arguments)
        #expect(execution.run.summary.errored == 1)
    }
}
