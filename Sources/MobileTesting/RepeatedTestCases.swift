import Foundation
import Logging
import MobileCore

/// What several `testcase` entries with one name in a JUnit report stand for.
///
/// Gradle writes the same XML for two different things: the attempts of a test that a retry plugin ran again,
/// and the invocations of a parameterized or dynamic test whose display names it does not report. Reading
/// invocations as attempts would turn a failing first argument into a flaky pass.
public enum RepeatedTestCases: Sendable, Equatable {
    /// Attempts when the Gradle build configures test retries, separate tests otherwise.
    ///
    /// The build scripts, version catalogs, and convention plugins of the project are searched as text for the
    /// `test-retry` plugin or a `maxRetries` setting. Retries applied from outside the project, such as by an
    /// init script, are not found; pass ``attempts`` for those.
    case automatic
    /// Attempts of one test, as a retry plugin writes them: every entry but the last failed. Repeats with any
    /// other pattern stay separate.
    case attempts
    /// Separate tests, each with its own result.
    case separate
}

/// Looks for test retries in a Gradle project's build logic, without running it.
struct GradleRetryConfiguration {
    /// Build-logic files read at most, so a huge `buildSrc` cannot stall result parsing.
    private static let fileLimit = 2000
    private static let scripts = ["build.gradle.kts", "build.gradle", "settings.gradle.kts", "settings.gradle"]

    /// Whether the project at `root` configures retries for the module that wrote `report`.
    static func isPresent(root: URL, report: URL) -> Bool {
        var directories = [root]
        // The module holding the report and the directories between it and the root.
        var directory = report.deletingLastPathComponent().standardizedFileURL
        let base = root.standardizedFileURL.path
        while directory.path.hasPrefix(base + "/") {
            directories.append(directory)
            directory.deleteLastPathComponent()
        }
        var files = directories.flatMap { directory in scripts.map { directory.appendingPathComponent($0) } }
        files += contents(of: root.appendingPathComponent("gradle"), recursive: false)
        for name in ["buildSrc", "build-logic"] + includedBuilds(root: root) {
            files += contents(of: root.appendingPathComponent(name), recursive: true)
        }
        let found = files.first { file in
            BuildScriptText.read(file).map { $0.contains("maxRetries") || $0.contains("test-retry") } ?? false
        }
        Logger.forType(JUnitTestParser.self).debug(
            "Looked for Gradle test retries", metadata: ["files": "\(files.count)", "found": "\(found?.lastPathComponent ?? "none")"])
        return found != nil
    }

    /// Paths `settings.gradle` passes to `includeBuild`.
    private static func includedBuilds(root: URL) -> [String] {
        ["settings.gradle.kts", "settings.gradle"].compactMap { BuildScriptText.read(root.appendingPathComponent($0)) }.flatMap { text in
            text.matches(of: /includeBuild\s*\(?\s*["']([^"']+)["']/).map { String($0.1) }
        }
    }

    private static func contents(of directory: URL, recursive: Bool) -> [URL] {
        let options: FileManager.DirectoryEnumerationOptions =
            recursive ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: options) else {
            return []
        }
        var files: [URL] = []
        while files.count < fileLimit, let url = walker.nextObject() as? URL {
            if url.lastPathComponent == "build" {
                walker.skipDescendants()
            } else if ["gradle", "kts", "kt", "groovy", "java", "toml"].contains(url.pathExtension) {
                files.append(url)
            }
        }
        return files
    }
}
