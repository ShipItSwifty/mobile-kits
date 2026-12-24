import Foundation
import Logging
import MobileCore
import ReactNativeKit
import SwiftyShell

/// The package manager a JavaScript project uses, from its lockfile.
public enum JSPackageManager: String, Codable, Sendable, CaseIterable {
    case pnpm
    case yarn
    case bun
    case npm

    /// `pnpm-lock.yaml`, `yarn.lock`, `bun.lock[b]`, else npm.
    public static func detect(in root: String, fileManager: FileManager = .default) -> JSPackageManager {
        let url = URL(fileURLWithPath: root)
        func exists(_ name: String) -> Bool { fileManager.fileExists(atPath: url.appendingPathComponent(name).path) }
        if exists("pnpm-lock.yaml") { return .pnpm }
        if exists("yarn.lock") { return .yarn }
        if exists("bun.lockb") || exists("bun.lock") { return .bun }
        return .npm
    }

    /// How this manager runs a locally installed CLI (`npx`, `yarn`, `pnpm exec`, `bunx`).
    public var packageRunner: JSPackageRunner {
        switch self {
        case .pnpm: .pnpm
        case .yarn: .yarn
        case .bun: .bun
        case .npm: .npx
        }
    }
}

/// A JavaScript project: dependency install and `package.json` scripts, run with the project's
/// own package manager so a project's choices (scripts, manager, lockfile) are respected.
public struct JavaScriptProject: Sendable {
    public let root: String
    public let packageManager: JSPackageManager
    private let shell: ShellContext
    private let logger = Logger.forType(JavaScriptProject.self)

    public init(root: String, shell: ShellContext = .init(), packageManager: JSPackageManager? = nil) {
        self.root = root
        self.shell = shell
        self.packageManager = packageManager ?? .detect(in: root)
    }

    /// The `scripts` entry named `name`, if `package.json` declares it.
    public func script(named name: String) -> String? {
        declaredScripts()?[name] as? String
    }

    /// `package.json`'s `scripts`, or `nil` when the file is missing or unreadable.
    func declaredScripts() -> [String: Any]? {
        let url = URL(fileURLWithPath: root).appendingPathComponent("package.json")
        guard let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["scripts"] as? [String: Any] ?? [:]
    }

    /// Whether the script invokes Jest, so Jest's flags (`--json`, `--testNamePattern`) apply.
    public func scriptUsesJest(_ name: String) -> Bool {
        script(named: name)?.split(whereSeparator: \.isWhitespace).contains { $0 == "jest" || $0.hasSuffix("/jest") } == true
    }

    /// **Mutating**: installs dependencies when `node_modules` is missing.
    public func installDependenciesIfNeeded() async throws {
        guard !FileManager.default.fileExists(atPath: URL(fileURLWithPath: root).appendingPathComponent("node_modules").path) else {
            return
        }
        logger.info("Installing JavaScript dependencies", metadata: ["manager": "\(packageManager.rawValue)", "root": "\(root)"])
        try await ToolRunner.run(
            Command(packageManager.rawValue).args(["install"]).workingDirectory(root).stdout(.discard).timeout(.seconds(1200)),
            context: shell)
    }

    /// The argv ``run(script:arguments:environment:output:timeout:)`` uses: `<manager> run <script> <arguments>`.
    ///
    /// Only npm needs `--` before a script's own arguments. pnpm and Yarn hand it on, and Jest then reads the options
    /// after it as test paths.
    public func runCommand(script name: String, arguments: [String] = []) -> [String] {
        let separator = packageManager == .npm && !arguments.isEmpty ? ["--"] : []
        return [packageManager.rawValue, "run", name] + separator + arguments
    }

    /// Runs a `package.json` script (``runCommand(script:arguments:)``) and returns its
    /// output whatever the exit status: a failing test script is a result, not an error.
    ///
    /// - Parameters:
    ///   - output: Where the script's output goes while it runs; captured by default.
    ///   - timeout: Limit for the script; exceeding it throws ``MobileKitError/timedOut(operation:seconds:)``.
    /// - Throws: `MobileKitError.notFound` when `package.json` has no such script.
    public func run(
        script name: String, arguments: [String] = [], environment: [String: String] = [:], output: BuildOutput = .init(),
        timeout: Duration? = nil
    ) async throws -> ShellOutput {
        try await installDependenciesIfNeeded()
        // Refuse only a readable package.json that lacks the script; an unreadable one is left to
        // the package manager, whose error names the actual problem.
        if let scripts = declaredScripts(), scripts[name] == nil {
            throw MobileKitError.notFound("No '\(name)' script in \(root)/package.json")
        }
        let command = Command(packageManager.rawValue)
            .args(Array(runCommand(script: name, arguments: arguments).dropFirst()))
            .workingDirectory(root)
            .env(environment)
            .stdout(output.stdout)
            .stderr(output.stderr)
            .outputLimit(0)
            .timeout(timeout)
        do {
            return try await command.run(in: shell)
        } catch let ShellError.exitFailure(_, output) {
            return output
        } catch let error as ShellError {
            throw ToolRunner.map(error, argv: [command.executableName] + command.arguments)
        }
    }
}
