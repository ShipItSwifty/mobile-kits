import Foundation
import Logging
import MobileCore

/// Where a fact came from, so a person (or agent) can check it.
public struct Evidence: Codable, Sendable, Hashable {
    /// Path relative to the inspected root.
    public var path: String
    public var line: Int?
    /// What was found there, e.g. `kotlin("multiplatform")`.
    public var detail: String?

    public init(path: String, line: Int? = nil, detail: String? = nil) {
        self.path = path
        self.line = line
        self.detail = detail
    }
}

/// How much a fact can be trusted.
public enum EvidenceStrength: String, Codable, Sendable, Comparable {
    /// A marker, name, or layout convention.
    case heuristic
    /// A parsed declaration or structured file.
    case declared

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs == .heuristic && rhs == .declared }
}

/// A fact with its evidence.
public struct Finding<Value: Sendable & Hashable>: Sendable, Hashable {
    public var value: Value
    public var evidence: [Evidence]
    public var strength: EvidenceStrength

    public init(_ value: Value, evidence: [Evidence], strength: EvidenceStrength) {
        self.value = value
        self.evidence = evidence
        self.strength = strength
    }
}

extension Finding: Codable where Value: Codable {}

/// A Gradle module and the Android identifiers its build file declares.
public struct GradleModule: Codable, Sendable, Hashable {
    /// `:app`.
    public var path: String
    /// Directory relative to the root.
    public var directory: String
    public var appliesAndroidApplication: Bool
    public var appliesAndroidLibrary: Bool
    public var appliesKotlinMultiplatform: Bool
    /// `namespace = "…"`: the R/BuildConfig package, not necessarily the installed id.
    public var namespace: String?
    /// `applicationId = "…"` in `defaultConfig`: the installed package, before any flavor's own id or suffix. `nil`
    /// when computed, inherited, or set by flavors only.
    public var applicationID: String?
    /// `testApplicationId`, else `<applicationId>.test` when an application id is declared.
    public var testApplicationID: String?
}

/// What the build tools in a repository are, without running any of them.
public struct RepositoryInspection: Sendable {
    public var root: String
    /// Every framework with evidence; a repository can hold several (an RN app with a native module).
    public var frameworks: [Finding<AppFramework>]
    /// Every build backend with evidence.
    public var backends: [Finding<BuildBackend>]
    /// `.xcodeproj` bundles, relative paths.
    public var xcodeProjects: [String]
    /// `.xcworkspace` bundles not nested in a project.
    public var xcodeWorkspaces: [String]
    public var testPlans: [String]
    /// Directories with a `Package.swift`.
    public var swiftPackages: [String]
    /// Directories with `settings.gradle[.kts]`.
    public var gradleRoots: [String]
    public var gradleModules: [GradleModule]
    /// `project.yml` (XcodeGen) and `Project.swift`/`Workspace.swift` (Tuist) manifests.
    public var projectGenerators: [Finding<String>]
    /// Directories whose name ends in `UITests` or `Tests`, as candidates; target membership is
    /// unresolved until a project tool confirms it.
    public var testDirectories: [String]
    public var limitations: [String]

    /// The framework existing tooling treats as the app's: Flutter, then React Native, then KMP,
    /// else native. Use ``frameworks`` to see every candidate.
    public var primaryFramework: AppFramework {
        for candidate in [AppFramework.flutter, .reactNative, .kmp] where frameworks.contains(where: { $0.value == candidate }) {
            return candidate
        }
        return .native
    }
}

/// Read-only inspection of a repository: files are read, never executed. Evaluating
/// `Package.swift`, Gradle scripts, or Tuist manifests runs repository code, so it is never
/// done here (use the build tools explicitly when that is wanted).
public struct RepositoryInspector: Sendable {
    public var excludedDirectories: Set<String>
    /// Stops walking below this depth, so a huge monorepo cannot stall inspection.
    public var maximumDepth: Int
    public var maximumFiles: Int
    private let logger = Logger.forType(RepositoryInspector.self)

    public static let defaultExclusions: Set<String> = [
        ".git", ".build", ".build-linux", "build", "DerivedData", "Pods", "node_modules", ".swiftpm", ".gradle", "vendor",
        "Carthage", ".dart_tool", "bazel-out", "bazel-bin", "bazel-testlogs",
    ]

    public init(excludedDirectories: Set<String> = Self.defaultExclusions, maximumDepth: Int = 8, maximumFiles: Int = 50_000) {
        self.excludedDirectories = excludedDirectories
        self.maximumDepth = maximumDepth
        self.maximumFiles = maximumFiles
    }

    public func inspect(_ rootPath: String) -> RepositoryInspection {
        let inspected = InspectionRoot(rootPath)
        let root = inspected.url
        logger.info("Inspecting repository", metadata: ["root": "\(root.path)"])
        var result = RepositoryInspection(
            root: URL(fileURLWithPath: rootPath).standardizedFileURL.path, frameworks: [], backends: [], xcodeProjects: [],
            xcodeWorkspaces: [], testPlans: [], swiftPackages: [],
            gradleRoots: [], gradleModules: [], projectGenerators: [], testDirectories: [], limitations: [])
        var frameworks: [AppFramework: [Evidence]] = [:]
        var backends: [BuildBackend: [Evidence]] = [:]
        var visited = 0
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            result.limitations.append("Cannot read \(root.path)")
            return result
        }
        while let url = walker.nextObject() as? URL {
            visited += 1
            if visited > maximumFiles {
                result.limitations.append("Stopped after \(maximumFiles) entries; deeper projects are not listed")
                break
            }
            let name = url.lastPathComponent
            let relative = inspected.relativePath(of: url)
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDirectory {
                if excludedDirectories.contains(name) || (name.hasPrefix(".") && name != ".") {
                    walker.skipDescendants()
                    continue
                }
                if relative.split(separator: "/").count >= maximumDepth { walker.skipDescendants() }
                switch url.pathExtension {
                case "xcodeproj":
                    result.xcodeProjects.append(relative)
                    backends[.xcodebuild, default: []].append(Evidence(path: relative))
                    walker.skipDescendants()
                    continue
                case "xcworkspace":
                    result.xcodeWorkspaces.append(relative)
                    backends[.xcodebuild, default: []].append(Evidence(path: relative))
                    walker.skipDescendants()
                    continue
                default: break
                }
                if name.hasSuffix("UITests") || name.hasSuffix("Tests") || name == "integration_test" || name == "androidTest" {
                    result.testDirectories.append(relative)
                }
                if name == "commonMain", url.deletingLastPathComponent().lastPathComponent == "src" {
                    frameworks[.kmp, default: []].append(Evidence(path: relative, detail: "commonMain source set"))
                }
                continue
            }
            let directory = (relative as NSString).deletingLastPathComponent
            switch name {
            case "Package.swift" where directory.split(separator: "/").last == "Tuist":
                // Tuist's own dependency manifest, not a Swift package of the app.
                result.projectGenerators.append(Finding("tuist", evidence: [Evidence(path: relative)], strength: .declared))
            case "Package.swift":
                result.swiftPackages.append(directory.isEmpty ? "." : directory)
                backends[.swiftPM, default: []].append(Evidence(path: relative))
            case "settings.gradle", "settings.gradle.kts":
                result.gradleRoots.append(directory.isEmpty ? "." : directory)
                backends[.gradle, default: []].append(Evidence(path: relative))
                result.gradleModules += Self.gradleModules(settings: url, root: inspected)
            case "pubspec.yaml":
                let pubspec = FlutterPubspec(url)
                if pubspec.isApp {
                    frameworks[.flutter, default: []].append(Evidence(path: relative, line: pubspec.flutterLine, detail: "flutter:"))
                }
                if pubspec.isApp || pubspec.isPlugin {
                    backends[.flutter, default: []].append(Evidence(path: relative, line: pubspec.flutterLine))
                }
            case "package.json":
                if !ReactNativeRule.isVendored(directory),
                    let dependency = ReactNativeRule.dependency(url, includingDevelopment: directory.isEmpty)
                {
                    frameworks[.reactNative, default: []].append(Evidence(path: relative, detail: dependency))
                    backends[.reactNative, default: []].append(Evidence(path: relative, detail: dependency))
                }
            case "build.gradle", "build.gradle.kts":
                if let script = GradlePlugins.read(directory: url.deletingLastPathComponent(), root: inspected), script.file == name,
                    let line = script.plugins.lines[GradlePlugins.kotlinMultiplatform]
                {
                    frameworks[.kmp, default: []].append(Evidence(path: relative, line: line, detail: "Kotlin Multiplatform plugin"))
                }
            case "MODULE.bazel", "WORKSPACE", "WORKSPACE.bazel":
                backends[.bazel, default: []].append(Evidence(path: relative))
            case "project.yml":
                result.projectGenerators.append(Finding("xcodegen", evidence: [Evidence(path: relative)], strength: .heuristic))
            case "Project.swift", "Workspace.swift":
                result.projectGenerators.append(Finding("tuist", evidence: [Evidence(path: relative)], strength: .declared))
            default:
                if url.pathExtension == "xctestplan" { result.testPlans.append(relative) }
            }
        }
        // Swift and Kotlin native apps are "native" when nothing cross-platform was found next to them.
        if frameworks.isEmpty, !result.xcodeProjects.isEmpty || !result.gradleRoots.isEmpty || !result.swiftPackages.isEmpty {
            frameworks[.native] = (result.xcodeProjects + result.gradleRoots.map { $0 + "/settings.gradle" }).map { Evidence(path: $0) }
        }
        if frameworks.isEmpty, backends.isEmpty { result.limitations.append("No project files were found in \(result.root)") }
        result.frameworks = frameworks.keys.sorted { $0.rawValue < $1.rawValue }.map {
            Finding($0, evidence: frameworks[$0] ?? [], strength: $0 == .native ? .heuristic : .declared)
        }
        result.backends = backends.keys.sorted { $0.rawValue < $1.rawValue }.map {
            Finding($0, evidence: backends[$0] ?? [], strength: .declared)
        }
        for keyPath in [
            \RepositoryInspection.xcodeProjects, \.xcodeWorkspaces, \.testPlans, \.swiftPackages, \.gradleRoots, \.testDirectories,
        ] {
            result[keyPath: keyPath].sort()
        }
        logger.info(
            "Repository inspected",
            metadata: ["frameworks": "\(result.frameworks.map(\.value.rawValue))", "projects": "\(result.xcodeProjects.count)"])
        return result
    }

    // MARK: - File readers

    /// Modules from `include(":app", ":feature:login")` / `include ':app'` in a settings file.
    /// Computed includes are not evaluated; they are simply absent.
    static func gradleModules(settings: URL, root: InspectionRoot) -> [GradleModule] {
        GradleSettings.modules(settings).map { gradleModule(path: $0.path, directory: $0.directory, root: root) }
    }

    static func gradleModule(path: String, directory: URL, root: InspectionRoot) -> GradleModule {
        let script = GradlePlugins.read(directory: directory, root: root)
        let text = script?.text ?? ""
        func literal(_ key: String, in text: String) -> String? {
            let pattern = #"\b"# + key + #"\s*=?\s*["']([^"'$]+)["']"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                let range = Range(match.range(at: 1), in: text)
            else { return nil }
            return String(text[range])
        }
        // A product flavor can set its own id, so only the default configuration's counts as the module's.
        func defaultConfig(_ key: String) -> String? {
            GradleSettings.block("defaultConfig", in: text).flatMap { literal(key, in: $0) } ?? literal(#"defaultConfig\."# + key, in: text)
        }
        func applies(_ id: String) -> Bool { script?.plugins.applies(id) == true }
        let applicationID = defaultConfig("applicationId")
        return GradleModule(
            path: path,
            directory: root.relativePath(of: directory),
            appliesAndroidApplication: applies(GradlePlugins.androidApplication),
            appliesAndroidLibrary: applies(GradlePlugins.androidLibrary),
            appliesKotlinMultiplatform: applies(GradlePlugins.kotlinMultiplatform),
            namespace: literal("namespace", in: text),
            applicationID: applicationID,
            testApplicationID: defaultConfig("testApplicationId") ?? applicationID.map { $0 + ".test" })
    }
}
