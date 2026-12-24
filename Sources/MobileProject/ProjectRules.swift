import Foundation
import MobileCore

/// An inspected directory and the paths of what is below it.
///
/// The directory may be reached through a symbolic link, which a directory enumerator does not follow, and macOS
/// spells some paths both `/var/…` and `/private/var/…`.
struct InspectionRoot {
    /// The directory with symbolic links resolved.
    let url: URL

    init(_ path: String) {
        url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    /// `child`'s path below the root, empty for the root itself.
    func relativePath(of child: URL) -> String {
        let path = Self.normalized(child.path)
        let base = Self.normalized(url.path)
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path == base ? "" : path
    }

    private static func normalized(_ path: String) -> String {
        ["/private/var/", "/private/tmp/", "/private/etc/"].contains { path.hasPrefix($0) }
            ? String(path.dropFirst("/private".count)) : path
    }
}

/// What a `pubspec.yaml` describes.
struct FlutterPubspec {
    /// The line that shows the package uses Flutter, `nil` when it does not.
    var flutterLine: Int?
    /// A `flutter:` section with `plugin:`: a plugin package for apps to depend on, not an app.
    var isPlugin = false
    /// Whether the package is an app: it has a `flutter:` section, or depends on the Flutter SDK and has an entry
    /// point or a platform project.
    var isApp = false

    init(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        /// Keys enclosing the current line, with their indentation.
        var stack: [(indent: Int, key: String)] = []
        var section: Int?
        var dependency: Int?
        for (index, raw) in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
        {
            let content = raw.prefix { $0 != "#" }
            guard let colon = content.firstIndex(of: ":") else { continue }
            let indent = content.prefix { $0 == " " }.count
            let key = content[..<colon].trimmingCharacters(in: .whitespaces)
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            stack.append((indent, key))
            switch stack.map(\.key) {
            case ["flutter"]: section = index + 1
            case ["flutter", "plugin"]: isPlugin = true
            case ["dependencies", "flutter", "sdk"]: dependency = index + 1
            default: break
            }
        }
        flutterLine = section ?? dependency
        let directory = url.deletingLastPathComponent()
        let hasAppFiles = ["lib/main.dart", "ios", "android"].contains {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        isApp = !isPlugin && (section != nil || dependency != nil && hasAppFiles)
    }
}

/// The React Native rule shared by ``FrameworkDetector`` and ``RepositoryInspector``.
enum ReactNativeRule {
    /// Directories that hold other people's code. A binding shipped inside a native SDK says nothing about the app.
    private static let vendored: Set<String> = [
        "thirdparty", "third_party", "third-party", "vendor", "vendored", "external", "externals",
    ]

    static func isVendored(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { vendored.contains($0.lowercased()) }
    }

    /// `react-native 0.80.0` or `expo 52.0.0` when `package.json` depends on it.
    ///
    /// - Parameter includingDevelopment: Whether `devDependencies` count. Libraries list React Native there to test
    ///   against, so only the inspected directory's own file is read that way.
    static func dependency(_ url: URL, includingDevelopment: Bool) -> String? {
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let sections = ["dependencies"] + (includingDevelopment ? ["devDependencies"] : [])
        for name in ["react-native", "expo"] {
            for section in sections {
                if let version = (json[section] as? [String: Any])?[name] { return "\(name) \(version)" }
            }
        }
        return nil
    }
}

/// The plugins a Gradle build script applies, read as text.
struct GradlePlugins {
    static let kotlinMultiplatform = "org.jetbrains.kotlin.multiplatform"
    static let androidApplication = "com.android.application"
    static let androidLibrary = "com.android.library"

    /// The line that applies each plugin id. Plugins declared with `apply false` are left out.
    private(set) var lines: [String: Int] = [:]

    /// - Parameters:
    ///   - text: A build script without comments.
    ///   - catalog: Plugin ids by normalized version-catalog alias.
    init(_ text: String, catalog: [String: String]) {
        let direct = /\bid\s*\(?\s*["']([^"']+)["']|\bapply\s*\(?\s*plugin\s*[:=]\s*["']([^"']+)["']|\bapply\s*\(\s*["']([^"']+)["']/
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            for statement in line.split(separator: ";") {
                guard statement.firstMatch(of: /\bapply\s*\(?\s*false/) == nil else { continue }
                for match in statement.matches(of: direct) {
                    if let id = match.1 ?? match.2 ?? match.3 { add(String(id), line: index + 1) }
                }
                for match in statement.matches(of: /\bkotlin\s*\(\s*["']([^"']+)["']/) {
                    add("org.jetbrains.kotlin." + match.1, line: index + 1)
                }
                for match in statement.matches(of: /\balias\s*\(?\s*\w+\.plugins\.([\w.]+)/) {
                    let alias = Self.normalized(match.1)
                    if let id = catalog[alias] ?? Self.conventional[alias] { add(id, line: index + 1) }
                }
            }
        }
    }

    func applies(_ id: String) -> Bool { lines[id] != nil }

    private mutating func add(_ id: String, line: Int) {
        if lines[id] == nil { lines[id] = line }
    }

    /// Aliases the project templates use, for a catalog that is published or generated and so not in the repository.
    private static let conventional = [
        "kotlinmultiplatform": kotlinMultiplatform, "androidapplication": androidApplication, "androidlibrary": androidLibrary,
    ]

    /// Gradle turns `-`, `_`, and `.` in an alias into accessor segments, so they are interchangeable.
    private static func normalized(_ alias: some StringProtocol) -> String {
        alias.lowercased().filter { !"-_.".contains($0) }
    }

    /// Reads the script in `directory`, with the version catalogs of the nearest enclosing Gradle build.
    static func read(directory: URL, root: InspectionRoot) -> (plugins: GradlePlugins, text: String, file: String)? {
        for file in ["build.gradle.kts", "build.gradle"] {
            guard let text = BuildScriptText.read(directory.appendingPathComponent(file)) else { continue }
            return (GradlePlugins(text, catalog: catalog(for: directory, root: root)), text, file)
        }
        return nil
    }

    private static func catalog(for directory: URL, root: InspectionRoot) -> [String: String] {
        var directory = directory
        while true {
            let gradle = directory.appendingPathComponent("gradle")
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: gradle.path)) ?? []).filter {
                $0.hasSuffix(".versions.toml")
            }
            if !names.isEmpty {
                return names.sorted().compactMap { BuildScriptText.read(gradle.appendingPathComponent($0)) }
                    .reduce(into: [:]) { $0.merge(plugins(inCatalog: $1)) { first, _ in first } }
            }
            let relative = root.relativePath(of: directory)
            guard !relative.isEmpty, !relative.hasPrefix("/") else { return [:] }
            directory.deleteLastPathComponent()
        }
    }

    /// The `[plugins]` table: `alias = { id = "…", version = "…" }` or `alias = "id:version"`.
    static func plugins(inCatalog text: String) -> [String: String] {
        var result: [String: String] = [:]
        var inPlugins = false
        for line in text.split(separator: "\n") {
            if let table = line.wholeMatch(of: /\s*\[([^\]]+)\]\s*/) {
                inPlugins = table.1 == "plugins"
            } else if inPlugins, let entry = line.firstMatch(of: /^\s*["']?([\w.-]+)["']?\s*=\s*(?:\{.*?\bid\s*=\s*)?["']([^"':]+)/) {
                result[normalized(entry.1)] = String(entry.2)
            }
        }
        return result
    }
}

/// What a Gradle settings file and the build scripts of its modules declare. Nothing is evaluated.
enum GradleSettings {
    /// Module paths (`:app`) with their directories, from `include` and any `projectDir` that moves one.
    /// Computed includes are absent.
    static func modules(_ settings: URL) -> [(path: String, directory: URL)] {
        guard let text = BuildScriptText.read(settings) else { return [] }
        let base = settings.deletingLastPathComponent()
        let assignment =
            /project\s*\(\s*["']([^"']+)["']\s*\)\s*\.\s*projectDir\s*=\s*(?:file\s*\(|(?:new\s+)?File\s*\(\s*(?:settingsDir|rootDir|rootProject\.projectDir)\s*,)\s*["']([^"'$]+)["']/
        let moved = Dictionary(text.matches(of: assignment).map { (String($0.1), String($0.2)) }) { $1 }
        return text.matches(of: /\binclude\b\s*\(?\s*((?:["'][^"']+["']\s*,?\s*)+)/).flatMap { statement in
            statement.1.matches(of: /["']([^"'$]+)["']/).map { module in
                let path = module.1.hasPrefix(":") ? String(module.1) : ":" + module.1
                let location = moved[path] ?? path.split(separator: ":").joined(separator: "/")
                return (path, URL(fileURLWithPath: location, relativeTo: base).standardized.absoluteURL)
            }
        }
    }

    /// The body of the first `name { … }` block in `text`, without its braces.
    static func block(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: "\\b" + name + "\\s*\\{", options: .regularExpression) else { return nil }
        var depth = 1
        var quote: Character?
        for index in text[start.upperBound...].indices {
            let character = text[index]
            if let open = quote {
                if character == open || character.isNewline { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return String(text[start.upperBound..<index]) }
            }
        }
        return nil
    }
}
