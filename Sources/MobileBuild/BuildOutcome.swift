import Foundation
import Logging
import MobileCore
import SwiftyShell

/// What a build produced.
public struct BuildArtifact: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// An `.app` bundle (simulator or device).
        case app
        case ipa
        case xcarchive
        case dsym
        case xctestrun
        /// An `.xctestproducts` bundle from `build-for-testing -testProductsPath`.
        case xctestproducts
        case framework
        case xcframework
        case apk
        /// An Android test APK (`androidTest`).
        case testAPK = "test_apk"
        case aab
        /// A JavaScript bundle (React Native `main.jsbundle` / `index.android.bundle`).
        case jsBundle = "js_bundle"
        case executable
        case other
    }

    public var kind: Kind
    public var path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// How build output is handled while a build runs.
public struct BuildOutput: Sendable {
    public var stdout: OutputDestination
    public var stderr: OutputDestination

    public init(stdout: OutputDestination = .capture, stderr: OutputDestination = .capture) {
        self.stdout = stdout
        self.stderr = stderr
    }

    /// Writes each stream's full log to a file and keeps only the last `tailBytes` of it in memory,
    /// for long CI builds whose complete output is too large to hold.
    ///
    /// ``BuildOutcome/output`` then holds the tail, which still carries the result line and the
    /// final errors, so summaries and ``BuildFailure`` keep working.
    ///
    /// - Parameters:
    ///   - stdoutPath: File that receives the full standard output.
    ///   - stderrPath: File that receives the full standard error; `stdoutPath` when `nil`, so one
    ///     file holds the interleaved log.
    ///   - tailBytes: Bytes kept in memory per stream.
    ///   - echo: Also stream live to this process's own stderr, as ``streamingToStderr`` does.
    public static func logged(
        stdoutPath: String, stderrPath: String? = nil, tailBytes: Int = 256 * 1024, echo: Bool = false
    ) -> BuildOutput {
        let errorPath = stderrPath ?? stdoutPath
        return BuildOutput(
            stdout: .log(path: stdoutPath, append: false, tailBytes: tailBytes, tee: echo ? .stderr : nil),
            stderr: .log(path: errorPath, append: errorPath == stdoutPath, tailBytes: tailBytes, tee: echo ? .stderr : nil))
    }

    /// Captured and echoed live (`.tee`), for long builds a person is watching.
    public static let streaming = BuildOutput(stdout: .tee, stderr: .tee)
    /// Captured and echoed to stderr, keeping stdout free for machine-readable output.
    public static let streamingToStderr = BuildOutput(stdout: .teeTo(.stderr), stderr: .teeTo(.stderr))
}

/// The result of a build step.
public struct BuildOutcome: Sendable {
    public var backend: BuildBackend
    /// Artifacts the tool reported, in a stable order. Where a tool records none (Gradle bundles, exported
    /// IPAs), they are the files it wrote to its output directory, and ``diagnostics`` explains any that
    /// this build may not have written.
    public var artifacts: [BuildArtifact]
    public var warnings: Int
    public var errors: Int
    /// `** BUILD SUCCEEDED **`, `BUILD SUCCESSFUL in 4s`, ….
    public var resultLine: String?
    public var durationSeconds: Double
    public var output: ShellOutput
    public var diagnostics: [String]

    public init(
        backend: BuildBackend,
        artifacts: [BuildArtifact] = [],
        warnings: Int = 0,
        errors: Int = 0,
        resultLine: String? = nil,
        durationSeconds: Double = 0,
        output: ShellOutput,
        diagnostics: [String] = []
    ) {
        self.backend = backend
        self.artifacts = artifacts
        self.warnings = warnings
        self.errors = errors
        self.resultLine = resultLine
        self.durationSeconds = durationSeconds
        self.output = output
        self.diagnostics = diagnostics
    }

    /// The artifacts of one kind.
    public func artifacts(_ kind: BuildArtifact.Kind) -> [String] {
        artifacts.filter { $0.kind == kind }.map(\.path)
    }
}

/// A build that ran and failed. Carries the full log for the caller to report.
public struct BuildFailure: Error, Sendable, LocalizedError {
    public var backend: BuildBackend
    /// The argv that ran, with `-P` property, build setting, and other possibly secret values masked.
    public var command: [String]
    public var exitCode: Int32
    public var output: ShellOutput
    public var summary: String?

    public var errorDescription: String? {
        "\(backend.rawValue) build failed (exit \(exitCode))\(summary.map { ": \($0)" } ?? "")"
    }

    /// stdout then stderr, without empty streams.
    public var log: String {
        [output.stdout, output.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// The result marker and diagnostic counts of an `xcodebuild` log.
public struct XcodeBuildLogSummary: Sendable, Equatable {
    public var resultLine: String?
    public var warningCount: Int
    public var errorCount: Int

    public init(resultLine: String? = nil, warningCount: Int = 0, errorCount: Int = 0) {
        self.resultLine = resultLine
        self.warningCount = warningCount
        self.errorCount = errorCount
    }

    /// Reads both streams without joining them: standard output's result line wins and the counts
    /// add up.
    public static func parse(stdout: String, stderr: String) -> XcodeBuildLogSummary {
        let out = parse(stdout)
        let err = parse(stderr)
        return XcodeBuildLogSummary(
            resultLine: out.resultLine ?? err.resultLine, warningCount: out.warningCount + err.warningCount,
            errorCount: out.errorCount + err.errorCount)
    }

    /// Reads `** BUILD SUCCEEDED **`-style markers and clang/swift `file:line:col: warning:` lines.
    ///
    /// xcodebuild prints one marker per action (`clean build` prints two), so the last one is the result.
    public static func parse(_ log: String) -> XcodeBuildLogSummary {
        var summary = XcodeBuildLogSummary()
        for rawLine in log.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("**"), line.hasSuffix("**"),
                line.contains("SUCCEEDED") || line.contains("FAILED")
            {
                summary.resultLine = line
            }
            if line.contains(": warning:") { summary.warningCount += 1 }
            if line.contains(": error:") { summary.errorCount += 1 }
        }
        return summary
    }
}

/// The result line, task counts, and build-scan URL of a Gradle log.
public struct GradleLogSummary: Sendable, Equatable {
    public var resultLine: String?
    public var actionableTasksLine: String?
    public var buildScanURL: String?
    public var warningCount: Int

    public init(resultLine: String? = nil, actionableTasksLine: String? = nil, buildScanURL: String? = nil, warningCount: Int = 0) {
        self.resultLine = resultLine
        self.actionableTasksLine = actionableTasksLine
        self.buildScanURL = buildScanURL
        self.warningCount = warningCount
    }

    /// Reads both streams without joining them: the first match of each line kind wins (standard
    /// output first) and the warning counts add up.
    public static func parse(stdout: String, stderr: String) -> GradleLogSummary {
        let out = parse(stdout)
        let err = parse(stderr)
        return GradleLogSummary(
            resultLine: out.resultLine ?? err.resultLine, actionableTasksLine: out.actionableTasksLine ?? err.actionableTasksLine,
            buildScanURL: out.buildScanURL ?? err.buildScanURL, warningCount: out.warningCount + err.warningCount)
    }

    public static func parse(_ log: String) -> GradleLogSummary {
        var summary = GradleLogSummary()
        for rawLine in log.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if summary.resultLine == nil, line.contains("BUILD SUCCESSFUL") || line.contains("BUILD FAILED") {
                summary.resultLine = line
            }
            if summary.actionableTasksLine == nil, line.contains("actionable task") {
                summary.actionableTasksLine = line
            }
            if summary.buildScanURL == nil {
                summary.buildScanURL = line.split(separator: " ").map(String.init).first {
                    ($0.hasPrefix("https://") || $0.hasPrefix("http://")) && $0.contains("/s/")
                }
            }
            // Kotlin `w: file.kt:…` and javac/AGP `warning:` lines.
            if line.hasPrefix("w: ") || line.contains("warning:") { summary.warningCount += 1 }
        }
        return summary
    }
}

/// Runs a build family, timing it and turning a non-zero exit into a ``BuildFailure``.
func runBuild<Family: RunnableCommandFamily>(
    _ family: Family,
    backend: BuildBackend,
    timeout: Duration? = nil,
    summarize: (ShellOutput) -> String? = { _ in nil }
) async throws -> (ShellOutput, Double) {
    let logger = Logger.forType(BuildFailure.self)
    let command = family.command().timeout(timeout)
    let argv = [command.executableName] + command.arguments
    let clock = ContinuousClock()
    let start = clock.now
    logger.info("Running build command", metadata: ["backend": "\(backend.rawValue)", "arguments": "\(command.arguments.count)"])
    do {
        let output = try await command.outputLimit(0).run(in: family.context)
        let elapsed = (clock.now - start).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        logger.info("Build command finished", metadata: ["backend": "\(backend.rawValue)", "seconds": "\(seconds)"])
        return (output, seconds)
    } catch let ShellError.exitFailure(_, output) {
        logger.error("Build command failed", metadata: ["backend": "\(backend.rawValue)", "exitCode": "\(output.exitCode)"])
        throw BuildFailure(
            backend: backend, command: SensitiveArguments.redact(argv), exitCode: output.exitCode, output: output,
            summary: summarize(output))
    } catch let shellError as ShellError {
        let error = ToolRunner.map(shellError, argv: argv)
        logger.error("Build command did not finish", metadata: ["backend": "\(backend.rawValue)", "error": "\(error)"])
        throw error
    }
}
