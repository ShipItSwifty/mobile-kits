import BazelKit
import FlutterKit
import Foundation
import GradleKit
import Logging
import MobileBuild
import MobileCore
import SwiftPMKit
import SwiftyShell
import XcodeBuildKit

/// The result of running tests once.
///
/// Failing tests are a result, not an error: ``run`` holds them and ``exitCode`` is non-zero.
/// Runners throw only when nothing usable came back (the build failed, the runner crashed, or it
/// exited 0 without reporting a single outcome).
public struct TestExecution: Sendable {
    public enum Status: Sendable, Equatable {
        /// Tests ran and reported outcomes.
        case completed
        /// The tool legitimately had nothing to run (Gradle `NO-SOURCE`); never a pass.
        case notExecuted(reason: String)
    }

    public var run: ParsedTestRun
    public var status: Status
    public var exitCode: Int32
    public var output: ShellOutput
    /// The argv that ran, for evidence. Property, build setting, and other possibly secret values are masked.
    public var command: [String]
    /// Result bundles, JUnit directories, and event files the run wrote.
    public var artifacts: [String]
    public var durationSeconds: Double
    /// Why the run may not have covered every test, or `nil` when nothing suggests that.
    ///
    /// Set when the tool failed although no reported test did (a crash after the first results, a coverage
    /// threshold, a failed dependency), so the outcomes in ``run`` are not the whole story. ``run`` carries the same
    /// text as an error diagnostic.
    public private(set) var incompleteReason: String?

    /// Whether ``incompleteReason`` is set. Such a run is not a pass even with no failing test.
    public var isIncomplete: Bool { incompleteReason != nil }

    /// - Parameter failure: A failure outside the tests that the runner found in the tool's output.
    init(
        run: ParsedTestRun, status: Status, exitCode: Int32, output: ShellOutput, command: [String], artifacts: [String],
        durationSeconds: Double, failure: String? = nil
    ) {
        self.run = run
        self.status = status
        self.exitCode = exitCode
        self.output = output
        self.command = command
        self.artifacts = artifacts
        self.durationSeconds = durationSeconds
        if let failure {
            incompleteReason = failure
        } else if exitCode != 0, run.summary.failed + run.summary.errored == 0 {
            incompleteReason = "The test command exited \(exitCode) but reported no failing test; the results may be incomplete"
        }
        guard let incompleteReason else { return }
        Logger.forType(TestExecution.self).warning("Test run may be incomplete", metadata: ["exitCode": "\(exitCode)"])
        self.run = ParsedTestRun(
            runner: run.runner, framework: run.framework, source: run.source, destinations: run.destinations, summary: run.summary,
            suites: run.suites, testCases: run.testCases,
            diagnostics: run.diagnostics + [.init(severity: .error, message: incompleteReason)])
    }
}

/// Tests ran but reported nothing: a crash, a build failure, or a misconfigured runner.
public struct TestExecutionFailure: Error, Sendable, LocalizedError {
    public var command: [String]
    public var exitCode: Int32
    public var output: ShellOutput
    public var reason: String

    public var errorDescription: String? { "\(reason) (exit \(exitCode))" }

    public var log: String { [output.stdout, output.stderr].filter { !$0.isEmpty }.joined(separator: "\n") }
}

/// Runs `family`, returning its output whatever the exit status, the argv that is safe to report, and
/// the elapsed time.
func execute<Family: RunnableCommandFamily>(
    _ family: Family, timeout: Duration? = nil
) async throws -> (ShellOutput, [String], Double) {
    let logger = Logger.forType(TestExecution.self)
    let command = family.command().outputLimit(0).timeout(timeout)
    let argv = [command.executableName] + command.arguments
    let clock = ContinuousClock()
    let start = clock.now
    logger.info("Running test command", metadata: ["tool": "\(command.executableName)", "arguments": "\(command.arguments.count)"])
    let output: ShellOutput
    do {
        output = try await command.run(in: family.context)
    } catch let ShellError.exitFailure(_, captured) {
        output = captured
    } catch let shellError as ShellError {
        let error = ToolRunner.map(shellError, argv: argv)
        logger.error("Test command did not finish", metadata: ["tool": "\(command.executableName)", "error": "\(error)"])
        throw error
    }
    let elapsed = (clock.now - start).components
    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    logger.info(
        "Test command finished",
        metadata: ["tool": "\(command.executableName)", "exitCode": "\(output.exitCode)", "seconds": "\(seconds)"])
    return (output, SensitiveArguments.redact(argv), seconds)
}

// MARK: - Xcode

/// Which tests an Xcode run includes.
public struct XcodeTestSelection: Sendable, Equatable {
    public var testPlan: String?
    /// `-only-testing:` identifiers such as `AppTests/LoginTests/testValid`.
    public var onlyTesting: [String]
    public var skipTesting: [String]
    public var onlyTestConfigurations: [String]

    public init(testPlan: String? = nil, onlyTesting: [String] = [], skipTesting: [String] = [], onlyTestConfigurations: [String] = []) {
        self.testPlan = testPlan
        self.onlyTesting = onlyTesting
        self.skipTesting = skipTesting
        self.onlyTestConfigurations = onlyTestConfigurations
    }

    var options: [XcodeBuildOption] {
        (testPlan.map { [.testPlan($0)] } ?? []) + onlyTesting.map { .onlyTesting($0) } + skipTesting.map { .skipTesting($0) }
            + onlyTestConfigurations.map { .onlyTestConfiguration($0) }
    }
}

/// Xcode's parallel-testing switches, as typed values instead of raw options.
public struct XcodeParallelTesting: Sendable, Equatable {
    /// `-parallel-testing-enabled YES|NO`; `nil` leaves the scheme's or test plan's setting.
    public var enabled: Bool?
    /// `-parallel-testing-worker-count`: workers per destination.
    public var workerCount: Int?
    /// `-maximum-parallel-testing-workers`: an upper bound when Xcode chooses the count.
    public var maximumWorkers: Int?

    public init(enabled: Bool? = nil, workerCount: Int? = nil, maximumWorkers: Int? = nil) {
        self.enabled = enabled
        self.workerCount = workerCount
        self.maximumWorkers = maximumWorkers
    }

    var options: [XcodeBuildOption] {
        var options: [XcodeBuildOption] = []
        if let enabled { options.append(.parallelTestingEnabled(enabled)) }
        if let workerCount { options.append(.parallelTestingWorkerCount(workerCount)) }
        if let maximumWorkers { options.append(.maximumParallelTestingWorkers(maximumWorkers)) }
        return options
    }
}

/// Runs XCTest and Swift Testing bundles with `xcodebuild` and reads the result bundle.
public struct XcodeTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let timeout: Duration?
    private let logger = Logger.forType(XcodeTestRunner.self)

    /// - Parameter timeout: Limit for the test command; exceeding it throws
    ///   ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(shell: ShellContext = .init(), output: BuildOutput = .init(), timeout: Duration? = nil) {
        self.shell = shell
        self.output = output
        self.timeout = timeout
    }

    /// `xcodebuild test`, building first.
    ///
    /// - Parameters:
    ///   - resultBundlePath: Must not exist yet; an existing one throws `MobileKitError.invalidRequest`.
    ///   - parallel: Parallel-testing switches appended to the request.
    public func test(
        _ request: XcodeBuildRequest,
        selection: XcodeTestSelection = .init(),
        parallel: XcodeParallelTesting? = nil,
        resultBundlePath: String
    ) async throws -> TestExecution {
        var resolved = request
        resolved.resultBundlePath = resultBundlePath
        resolved.additionalOptions += selection.options + (parallel?.options ?? [])
        logger.info("xcodebuild test", metadata: ["scheme": "\(request.scheme)", "bundle": "\(resultBundlePath)"])
        return try await run(XcodeBuilder(shell: shell, output: output).command(for: resolved).test(), resultBundlePath: resultBundlePath)
    }

    /// `xcodebuild test-without-building -xctestrun <file>`, reusing a `build-for-testing` product.
    public func testWithoutBuilding(
        xctestrun: String,
        destination: XcodeDestination,
        selection: XcodeTestSelection = .init(),
        parallel: XcodeParallelTesting? = nil,
        resultBundlePath: String,
        additionalOptions: [XcodeBuildOption] = []
    ) async throws -> TestExecution {
        try await testWithoutBuilding(
            xctestrun: xctestrun, destinations: [destination], selection: selection, parallel: parallel,
            resultBundlePath: resultBundlePath, additionalOptions: additionalOptions)
    }

    /// `xcodebuild test-without-building -xctestrun <file>` on several destinations at once.
    ///
    /// - Throws: ``MobileKitError/invalidRequest(_:)`` when `destinations` is empty.
    public func testWithoutBuilding(
        xctestrun: String,
        destinations: [XcodeDestination],
        selection: XcodeTestSelection = .init(),
        parallel: XcodeParallelTesting? = nil,
        resultBundlePath: String,
        additionalOptions: [XcodeBuildOption] = []
    ) async throws -> TestExecution {
        logger.info(
            "xcodebuild test-without-building",
            metadata: ["xctestrun": "\(xctestrun)", "destinations": "\(destinations.count)", "bundle": "\(resultBundlePath)"])
        return try await testWithoutBuilding(
            input: .xctestrun(xctestrun), destinations: destinations, selection: selection, parallel: parallel,
            resultBundlePath: resultBundlePath, additionalOptions: additionalOptions)
    }

    /// `xcodebuild test-without-building -testProductsPath <bundle>`, reusing the `.xctestproducts`
    /// bundle `XcodeBuilder.buildForTesting` wrote.
    public func testWithoutBuilding(
        testProducts: String,
        destination: XcodeDestination,
        selection: XcodeTestSelection = .init(),
        parallel: XcodeParallelTesting? = nil,
        resultBundlePath: String,
        additionalOptions: [XcodeBuildOption] = []
    ) async throws -> TestExecution {
        try await testWithoutBuilding(
            testProducts: testProducts, destinations: [destination], selection: selection, parallel: parallel,
            resultBundlePath: resultBundlePath, additionalOptions: additionalOptions)
    }

    /// `xcodebuild test-without-building -testProductsPath <bundle>` on several destinations at once.
    ///
    /// - Throws: ``MobileKitError/invalidRequest(_:)`` when `destinations` is empty.
    public func testWithoutBuilding(
        testProducts: String,
        destinations: [XcodeDestination],
        selection: XcodeTestSelection = .init(),
        parallel: XcodeParallelTesting? = nil,
        resultBundlePath: String,
        additionalOptions: [XcodeBuildOption] = []
    ) async throws -> TestExecution {
        logger.info(
            "xcodebuild test-without-building",
            metadata: ["products": "\(testProducts)", "destinations": "\(destinations.count)", "bundle": "\(resultBundlePath)"])
        return try await testWithoutBuilding(
            input: .testProductsPath(testProducts), destinations: destinations, selection: selection, parallel: parallel,
            resultBundlePath: resultBundlePath, additionalOptions: additionalOptions)
    }

    private func testWithoutBuilding(
        input: XcodeBuildOption,
        destinations: [XcodeDestination],
        selection: XcodeTestSelection,
        parallel: XcodeParallelTesting?,
        resultBundlePath: String,
        additionalOptions: [XcodeBuildOption]
    ) async throws -> TestExecution {
        guard !destinations.isEmpty else {
            throw MobileKitError.invalidRequest("test-without-building needs at least one destination")
        }
        var xcodebuild = XcodeBuild(context: shell)
            .settingStdoutDestination(output.stdout)
            .settingStderrDestination(output.stderr)
            .option(input)
        for destination in destinations { xcodebuild = xcodebuild.option(.destination(destination.buildSpecifier)) }
        xcodebuild = xcodebuild.option(.resultBundlePath(resultBundlePath))
        for option in selection.options + (parallel?.options ?? []) + additionalOptions { xcodebuild = xcodebuild.option(option) }
        return try await run(xcodebuild.testWithoutBuilding(), resultBundlePath: resultBundlePath)
    }

    private func run(_ family: XcodeBuild, resultBundlePath: String) async throws -> TestExecution {
        // xcodebuild would refuse to run and leave the old bundle, whose results would then be read as this run's.
        guard !FileManager.default.fileExists(atPath: resultBundlePath) else {
            logger.error("Result bundle already exists", metadata: ["bundle": "\(resultBundlePath)"])
            throw MobileKitError.invalidRequest("A result bundle already exists at \(resultBundlePath)")
        }
        let (log, argv, duration) = try await execute(family, timeout: timeout)
        guard FileManager.default.fileExists(atPath: resultBundlePath) else {
            throw TestExecutionFailure(
                command: argv, exitCode: log.exitCode, output: log,
                reason: XcodeBuildLogSummary.parse(log.stdout).resultLine ?? "xcodebuild wrote no result bundle")
        }
        #if os(macOS)
        // xcresulttool can fail on a bundle xcodebuild has only just finished writing; give it a moment.
        var parsed: ParsedTestRun?
        var readError: Error?
        for attempt in 1...3 {
            do {
                parsed = try await IOSXCResultTestParser(shell: shell).parse(xcresultPath: resultBundlePath)
                break
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                readError = error
                if attempt < 3 { try await Task.sleep(for: .milliseconds(250 * attempt)) }
            }
        }
        guard let parsed else {
            throw TestExecutionFailure(
                command: argv, exitCode: log.exitCode, output: log,
                reason: "Could not read the result bundle: \(readError.map { String(describing: $0) } ?? "unknown error")")
        }
        guard parsed.hasResults else {
            throw TestExecutionFailure(
                command: argv, exitCode: log.exitCode, output: log, reason: "The result bundle holds no test outcomes")
        }
        return TestExecution(
            run: parsed, status: .completed, exitCode: log.exitCode, output: log, command: argv, artifacts: [resultBundlePath],
            durationSeconds: duration)
        #else
        throw MobileKitError.unsupportedHost("Reading .xcresult bundles requires macOS and Xcode.")
        #endif
    }
}

// MARK: - Gradle

/// Where Gradle test tasks write JUnit XML, and how to tell a task that had nothing to run.
public enum GradleTestResults {
    /// `<module>/build/test-results/<task>` for JVM unit tests and
    /// `<module>/build/outputs/androidTest-results/connected` for connected tests. Android's aggregate `test`
    /// writes to its variants' directories (`testDebugUnitTest`), and `allTests` to one per target. A
    /// module-qualified task (`:app:testDebugUnitTest`) looks in that module only; an
    /// unqualified one in every module.
    public static func reportDirectories(projectDirectory: String, task: String) -> [URL] {
        let parts = task.split(separator: ":").map(String.init)
        guard let taskName = parts.last else { return [] }
        let root = URL(fileURLWithPath: projectDirectory).standardizedFileURL
        let connected = taskName.hasPrefix("connected")
        func isDirectory(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        func results(inBuild build: URL) -> [URL] {
            guard !connected else {
                return [build.appendingPathComponent("outputs/androidTest-results/connected", isDirectory: true)].filter(isDirectory)
            }
            let reports = build.appendingPathComponent("test-results", isDirectory: true)
            guard taskName == "test" || taskName == "allTests" else {
                return [reports.appendingPathComponent(taskName, isDirectory: true)].filter(isDirectory)
            }
            return ((try? FileManager.default.contentsOfDirectory(atPath: reports.path)) ?? []).sorted()
                .filter { $0 == taskName || (taskName == "test" ? $0.hasPrefix("test") && $0.hasSuffix("UnitTest") : $0.hasSuffix("Test")) }
                .map { reports.appendingPathComponent($0, isDirectory: true) }.filter(isDirectory)
        }
        if parts.count > 1 {
            let module = root.appendingPathComponent(parts.dropLast().joined(separator: "/"), isDirectory: true)
            return results(inBuild: module.appendingPathComponent("build", isDirectory: true))
        }
        var found: [URL] = []
        let dependencies: Set<String> = ["node_modules", "Pods", "DerivedData", "vendor"]
        guard
            let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        while let url = walker.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if url.lastPathComponent == "build" {
                found += results(inBuild: url)
                walker.skipDescendants()
            } else if dependencies.contains(url.lastPathComponent) {
                walker.skipDescendants()
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// `true` when Gradle reported `NO-SOURCE` or `SKIPPED` for exactly this test task: a
    /// legitimate empty run. Other tasks reporting `NO-SOURCE` say nothing about the tests.
    public static func taskHadNothingToRun(_ log: String, task: String) -> Bool {
        let parts = task.split(separator: ":").map(String.init)
        guard let leaf = parts.last else { return false }
        let name =
            parts.count > 1
            ? ":" + parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: ":")
            : "(?:\\S*:)?" + NSRegularExpression.escapedPattern(for: leaf)
        return log.range(of: "(?m)^> Task " + name + " (?:NO-SOURCE|SKIPPED)\\s*$", options: .regularExpression) != nil
    }

    /// Tasks Gradle reported as `FAILED` that are not among `testTasks`, such as a module that did not compile.
    /// With `--continue` the other modules' results still arrive, so their failures alone do not show it.
    static func failedOtherTasks(_ log: String, testTasks: Set<String>) -> [String] {
        log.split(whereSeparator: \.isNewline).compactMap { line in
            guard let match = line.wholeMatch(of: /> Task (\S+) FAILED\s*/) else { return nil }
            let leaf = match.1.split(separator: ":").last.map(String.init) ?? ""
            return testTasks.contains(leaf) || leaf.hasPrefix("connected") ? nil : String(match.1)
        }
    }

    /// Every report directory for `task`, merged into one run; `nil` when none exist.
    ///
    /// - Parameter repeatedCases: What several entries with one name are. See ``RepeatedTestCases``.
    public static func read(
        projectDirectory: String,
        task: String,
        framework: AppFramework? = nil,
        runner: TestRunner = .gradle,
        repeatedCases: RepeatedTestCases = .automatic
    ) async throws -> ParsedTestRun? {
        let directories = reportDirectories(projectDirectory: projectDirectory, task: task)
        guard !directories.isEmpty else { return nil }
        var runs: [ParsedTestRun] = []
        for directory in directories {
            runs.append(
                try await JUnitTestParser().parse(
                    reportDirectory: directory.path, runner: runner, framework: framework, identityRoot: projectDirectory,
                    repeatedCases: repeatedCases))
        }
        let destinations = runs.flatMap(\.destinations).reduce(into: [TestDestination]()) { if !$0.contains($1) { $0.append($1) } }
        return ParsedTestRun(
            runner: runner, framework: framework, source: projectDirectory, destinations: destinations,
            summary: TestSummary(
                passed: runs.reduce(0) { $0 + $1.summary.passed }, failed: runs.reduce(0) { $0 + $1.summary.failed },
                skipped: runs.reduce(0) { $0 + $1.summary.skipped }, flaky: runs.reduce(0) { $0 + $1.summary.flaky },
                errored: runs.reduce(0) { $0 + $1.summary.errored }),
            suites: runs.flatMap(\.suites), testCases: runs.flatMap(\.testCases), diagnostics: runs.flatMap(\.diagnostics))
    }
}

/// Runs Gradle test tasks (JVM unit tests, connected instrumentation, KMP targets) and reads
/// their JUnit XML.
public struct GradleTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let timeout: Duration?
    private let logger = Logger.forType(GradleTestRunner.self)

    /// - Parameter timeout: Limit for the test command; exceeding it throws
    ///   ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(shell: ShellContext = .init(), output: BuildOutput = .init(), timeout: Duration? = nil) {
        self.shell = shell
        self.output = output
        self.timeout = timeout
    }

    /// Runs one test task.
    ///
    /// - Parameters:
    ///   - filters: `--tests` patterns; task options, so they follow the task. Connected tests
    ///     select with `-Pandroid.testInstrumentationRunnerArguments.class=` instead, through
    ///     `project.properties`.
    ///   - continueAfterFailure: `--continue`, so independent modules finish before failures are read.
    public func run(
        task: GradleTask,
        filters: [String] = [],
        in project: GradleProject,
        framework: AppFramework? = nil,
        continueAfterFailure: Bool = false
    ) async throws -> TestExecution {
        // Results from a previous run must never be read as this run's.
        for directory in GradleTestResults.reportDirectories(projectDirectory: project.directory, task: task.name) {
            try? FileManager.default.removeItem(at: directory)
        }
        logger.info("Gradle test task", metadata: ["task": "\(task.name)", "filters": "\(filters.count)"])
        var gradle = GradleBuilder(shell: shell, output: output).command(for: project).task(
            filters.isEmpty ? task : task.filteringTests(filters))
        if continueAfterFailure { gradle = gradle.flag(.continueAfterFailure) }
        let (log, argv, duration) = try await execute(gradle, timeout: timeout)
        let artifacts = GradleTestResults.reportDirectories(projectDirectory: project.directory, task: task.name).map(\.path)
        if let run = try await GradleTestResults.read(projectDirectory: project.directory, task: task.name, framework: framework),
            run.hasResults
        {
            let testTasks = Set(
                artifacts.map { ($0 as NSString).lastPathComponent } + [task.name.split(separator: ":").last.map(String.init) ?? ""])
            let failed = GradleTestResults.failedOtherTasks(log.stdout + "\n" + log.stderr, testTasks: testTasks)
            return TestExecution(
                run: run, status: .completed, exitCode: log.exitCode, output: log, command: argv, artifacts: artifacts,
                durationSeconds: duration,
                failure: log.exitCode == 0 || failed.isEmpty
                    ? nil : "Gradle failed outside the tests, so some may not have run: \(failed.joined(separator: ", "))")
        }
        if log.exitCode == 0,
            GradleTestResults.taskHadNothingToRun(log.stdout, task: task.name)
                || GradleTestResults.taskHadNothingToRun(log.stderr, task: task.name)
        {
            let empty = ParsedTestRun(
                runner: .gradle, framework: framework, source: "gradle", summary: .init(),
                diagnostics: [.init(severity: .info, message: "Gradle reported NO-SOURCE/SKIPPED: the test task had no tests to run")])
            return TestExecution(
                run: empty, status: .notExecuted(reason: "\(task.name) had no tests to run"), exitCode: 0, output: log,
                command: argv, artifacts: [], durationSeconds: duration)
        }
        throw TestExecutionFailure(
            command: argv, exitCode: log.exitCode, output: log,
            reason: log.exitCode == 0
                ? "Gradle task '\(task.name)' exited 0 but wrote no JUnit XML"
                : GradleLogSummary.parse(stdout: log.stdout, stderr: log.stderr).resultLine
                    ?? "Gradle task '\(task.name)' failed before reporting tests")
    }
}

// MARK: - SwiftPM

/// Runs `swift test` and reads both of its reports: the event stream for Swift Testing and the xUnit file for XCTest.
public struct SwiftPMTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let timeout: Duration?

    /// - Parameter timeout: Limit for the test command; exceeding it throws
    ///   ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(shell: ShellContext = .init(), output: BuildOutput = .init(), timeout: Duration? = nil) {
        self.shell = shell
        self.output = output
        self.timeout = timeout
    }

    /// - Parameter outputDirectory: Receives `events.jsonl`, `xctest.xml` (XCTest's report; with Swift Testing
    ///   also enabled, `swift test` writes its report to `xctest-swift-testing.xml` beside it), and an
    ///   `attachments` directory, which this creates because `swift test` rejects one that does not exist.
    public func run(
        packagePath: String,
        outputDirectory: String,
        scratchPath: String? = nil,
        filter: String? = nil,
        skip: String? = nil,
        coverage: Bool = false,
        skipBuild: Bool = false,
        workers: Int? = nil,
        environment: [String: String] = [:]
    ) async throws -> TestExecution {
        let directory = URL(fileURLWithPath: outputDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let events = directory.appendingPathComponent("events.jsonl").path
        let xunit = directory.appendingPathComponent("xctest.xml").path
        // Results from a previous run must never be read as this run's.
        for stale in [events, xunit, directory.appendingPathComponent("xctest-swift-testing.xml").path] {
            try? FileManager.default.removeItem(atPath: stale)
        }
        let attachments = directory.appendingPathComponent("attachments")
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let family = SwiftPM(context: shell)
            .settingStdoutDestination(output.stdout)
            .settingStderrDestination(output.stderr)
            .packagePath(packagePath)
            .scratchPath(scratchPath)
            .test(
                parallel: .enabled(workers: workers), eventStreamOutputPath: events,
                xunitOutput: xunit,
                attachmentsPath: attachments.path, codeCoverage: coverage ? true : nil,
                skipBuild: skipBuild, filter: filter.map { [$0] } ?? [], skip: skip.map { [$0] } ?? []
            )
            .env(environment)
        let (log, argv, duration) = try await execute(family, timeout: timeout)
        // `swift test` leaves out, or leaves empty, the report of a library that has no tests.
        let reports = [events, xunit].filter {
            ((try? FileManager.default.attributesOfItem(atPath: $0)[.size]) as? Int ?? 0) > 0
        }
        var runs: [ParsedTestRun] = []
        for report in reports {
            do {
                runs.append(
                    report == events
                        ? try SwiftEventParser().parse(path: report)
                        : try await JUnitTestParser().parse(reportDirectory: report, runner: .swiftTest, framework: .native))
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                // One readable report must not hide that the other is broken.
                throw TestExecutionFailure(
                    command: argv, exitCode: log.exitCode, output: log,
                    reason: "Could not read \((report as NSString).lastPathComponent): \(error.localizedDescription)")
            }
        }
        runs = runs.filter(\.hasResults)
        guard !runs.isEmpty else {
            throw TestExecutionFailure(command: argv, exitCode: log.exitCode, output: log, reason: "swift test reported no test outcomes")
        }
        // Not `merging`, which prefixes identities by input: the two libraries' identities cannot clash, and a
        // test keeps its own whether or not the package also uses the other library.
        let run = ParsedTestRun(
            runner: .swiftTest, framework: .native, source: events,
            summary: TestSummary(
                passed: runs.reduce(0) { $0 + $1.summary.passed }, failed: runs.reduce(0) { $0 + $1.summary.failed },
                skipped: runs.reduce(0) { $0 + $1.summary.skipped }, flaky: runs.reduce(0) { $0 + $1.summary.flaky },
                errored: runs.reduce(0) { $0 + $1.summary.errored }),
            suites: runs.flatMap(\.suites), testCases: runs.flatMap(\.testCases), diagnostics: runs.flatMap(\.diagnostics))
        return TestExecution(
            run: run, status: .completed, exitCode: log.exitCode, output: log, command: argv, artifacts: reports,
            durationSeconds: duration)
    }
}

// MARK: - Flutter

/// Runs `flutter test` (unit and widget tests on the host) and `integration_test` on a device.
public struct FlutterTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let executable: (path: String, prefix: [String])
    private let timeout: Duration?

    /// - Parameters:
    ///   - output: Where the test output goes while it runs. Streaming it must keep
    ///     `--machine` output parseable, so echo to stderr (``BuildOutput/streamingToStderr``)
    ///     rather than stdout when stdout is machine-read.
    ///   - timeout: Limit for the test command; exceeding it throws
    ///     ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(
        shell: ShellContext = .init(), output: BuildOutput = .init(), executable: (path: String, prefix: [String]) = ("flutter", []),
        timeout: Duration? = nil
    ) {
        self.shell = shell
        self.output = output
        self.executable = executable
        self.timeout = timeout
    }

    private func flutter(_ directory: String) -> Flutter {
        Flutter(context: shell, commandLine: executable)
            .settingStdoutDestination(output.stdout)
            .settingStderrDestination(output.stderr)
            .workingDirectory(directory)
    }

    /// Unit and widget tests, `--machine` output parsed.
    public func runUnitTests(in directory: String, name: String? = nil, coverage: Bool = false) async throws -> TestExecution {
        try await parse(flutter(directory).test(machine: true, coverage: coverage, name: name), destination: TestDestination.host())
    }

    /// `integration_test` on a device or simulator.
    public func runIntegrationTests(
        in directory: String,
        device: String,
        platform: TestPlatform,
        paths: [String] = ["integration_test"],
        name: String? = nil
    ) async throws -> TestExecution {
        try await parse(
            flutter(directory).test(paths: paths, device: device, machine: true, name: name),
            destination: TestDestination(platform: platform, name: device))
    }

    private func parse(_ family: Flutter, destination: TestDestination) async throws -> TestExecution {
        let (log, argv, duration) = try await execute(family, timeout: timeout)
        let parsed = try await FlutterMachineOutputParser().parse(machineOutput: log.stdout)
        guard parsed.hasResults else {
            throw TestExecutionFailure(command: argv, exitCode: log.exitCode, output: log, reason: "flutter test reported no test outcomes")
        }
        let run = ParsedTestRun(
            runner: parsed.runner, framework: .flutter, source: parsed.source,
            destinations: parsed.destinations.isEmpty ? [destination] : parsed.destinations, summary: parsed.summary,
            suites: parsed.suites,
            testCases: parsed.testCases.map { $0.destinationID == nil ? $0.copy(destinationID: .some(destination.id)) : $0 },
            diagnostics: parsed.diagnostics)
        return TestExecution(
            run: run, status: .completed, exitCode: log.exitCode, output: log, command: argv, artifacts: [], durationSeconds: duration)
    }
}

// MARK: - Jest

/// Runs a JavaScript project's test script, reading Jest's JSON report when the script is Jest.
public struct JestTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let timeout: Duration?

    /// - Parameters:
    ///   - output: Where the script's output goes while it runs, for example
    ///     ``BuildOutput/streamingToStderr``.
    ///   - timeout: Limit for the test command; exceeding it throws
    ///     ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(shell: ShellContext = .init(), output: BuildOutput = .init(), timeout: Duration? = nil) {
        self.shell = shell
        self.output = output
        self.timeout = timeout
    }

    /// Runs `package.json`'s `script` (default `test`) with `--json --outputFile`.
    ///
    /// - Parameters:
    ///   - selection: Test files and an exact full-name pattern, for targeted reruns.
    public func run(
        project: JavaScriptProject,
        script: String = "test",
        selection: (files: [String], namePattern: String)? = nil,
        framework: AppFramework? = .reactNative
    ) async throws -> TestExecution {
        guard project.scriptUsesJest(script) else {
            throw MobileKitError.invalidRequest("The '\(script)' script does not run Jest, so its results cannot be read")
        }
        let report = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: report) }
        var arguments = ["--json", "--outputFile", report.path]
        if let selection {
            arguments += ["--runTestsByPath"] + selection.files.sorted() + ["--testNamePattern", selection.namePattern]
        }
        let clock = ContinuousClock()
        let start = clock.now
        let log = try await project.run(script: script, arguments: arguments, output: output, timeout: timeout)
        let elapsed = (clock.now - start).components
        let argv = SensitiveArguments.redact(project.runCommand(script: script, arguments: arguments))
        guard FileManager.default.fileExists(atPath: report.path),
            let run = try? await JestJSONTestParser().parse(jsonFilePath: report.path, framework: framework, identityRoot: project.root),
            run.hasResults
        else {
            throw TestExecutionFailure(command: argv, exitCode: log.exitCode, output: log, reason: "Jest wrote no test results")
        }
        return TestExecution(
            run: run, status: .completed, exitCode: log.exitCode, output: log, command: argv, artifacts: [],
            durationSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }
}

// MARK: - Bazel

/// Runs `bazel test` and reads every test action's JUnit XML from the build event stream.
public struct BazelTestRunner: Sendable {
    private let shell: ShellContext
    private let output: BuildOutput
    private let executablePath: String
    private let timeout: Duration?

    /// - Parameter timeout: Limit for the `bazel test` command; exceeding it throws
    ///   ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(
        shell: ShellContext = .init(), output: BuildOutput = .init(), executablePath: String = "bazel", timeout: Duration? = nil
    ) {
        self.shell = shell
        self.output = output
        self.executablePath = executablePath
        self.timeout = timeout
    }

    /// - Parameter testFilter: `--test_filter`, passed to each test runner.
    public func run(
        _ targets: [String], in workspace: String, options: [BazelOption] = [], testFilter: String? = nil
    ) async throws
        -> TestExecution
    {
        let events = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bep-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: events) }
        let family = Bazel(context: shell, executablePath: executablePath)
            .settingStdoutDestination(output.stdout)
            .settingStderrDestination(output.stderr)
            .test(targets)
            .options(options + [.buildEventJSONFile(events.path)] + (testFilter.map { [.testFilter($0)] } ?? []))
            .workingDirectory(workspace)
        let (log, argv, duration) = try await execute(family, timeout: timeout)
        let stream = BuildEventStream.parse((try? String(contentsOf: events, encoding: .utf8)) ?? "")
        // The last attempt of each test decides its outcome; earlier attempts are retries.
        let finalAttempts = Dictionary(grouping: stream.tests, by: { "\($0.label)#\($0.run)#\($0.shard)" })
            .compactMap { $0.value.max { $0.attempt < $1.attempt } }
            .sorted { $0.label < $1.label }
        var runs: [ParsedTestRun] = []
        for test in finalAttempts {
            for file in test.junitFiles where FileManager.default.fileExists(atPath: file) {
                let parsed = try await JUnitTestParser().parse(reportDirectory: file, runner: .other("bazel"))
                runs.append(parsed)
            }
        }
        guard !runs.isEmpty else {
            throw TestExecutionFailure(
                command: argv, exitCode: log.exitCode, output: log, reason: "bazel test reported no JUnit results in its build events")
        }
        let merged = ParsedTestRun.merging(runs, source: workspace)
        return TestExecution(
            run: merged, status: .completed, exitCode: log.exitCode, output: log, command: argv,
            artifacts: finalAttempts.flatMap(\.junitFiles), durationSeconds: duration)
    }
}
