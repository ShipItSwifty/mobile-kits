import Foundation
import GradleKit

/// One result Gradle left under a module's `build/outputs`: a bundle, or the APKs one `output-metadata.json` lists.
struct GradleOutput {
    var kind: BuildArtifact.Kind
    /// `freeRelease`, without the `AndroidTest` suffix of an instrumentation variant.
    var variant: String
    var paths: [String]
    var modified: Date
    /// Whether it was written since the build started. An up-to-date task leaves its output untouched.
    var fresh: Bool

    var artifacts: [BuildArtifact] { paths.map { BuildArtifact(kind: kind, path: $0) } }

    /// The variant `file` belongs to: what its metadata records, else its directory. Older APK metadata omits
    /// `variantName`, and bundles have no metadata; their paths are `apk/<flavor>/<buildType>` and `bundle/<variant>`.
    static func variant(of file: URL, metadata: [String: Any]?) -> String {
        var name: String
        if let recorded = metadata?["variantName"] as? String {
            name = recorded
        } else {
            let folder = file.pathExtension == "aab" ? "bundle" : "apk"
            guard let range = file.path.range(of: "/build/outputs/\(folder)/") else { return "" }
            let parts = file.path[range.upperBound...].split(separator: "/").dropLast().filter { $0 != "androidTest" }.map(String.init)
            name = (parts.prefix(1) + parts.dropFirst().map(\.capitalizedFirst)).joined()
        }
        if name.hasSuffix("AndroidTest") { name.removeLast("AndroidTest".count) }
        return name
    }

    /// Every output of `module`. In a directory holding several bundles only the ones this build wrote are
    /// returned: AGP does not remove a bundle whose name, such as one with the version in it, has changed since.
    /// When this build wrote none, nothing says which is current, so all are returned, newest first.
    static func all(inModule module: URL, builtSince date: Date, diagnostics: inout [String]) -> [GradleOutput] {
        let outputs = module.appendingPathComponent("build/outputs")
        guard let files = FileManager.default.enumerator(at: outputs, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        var results: [GradleOutput] = []
        var bundles: [String: [GradleOutput]] = [:]
        for case let file as URL in files {
            let isMetadata = file.lastPathComponent == "output-metadata.json"
            guard isMetadata || file.pathExtension == "aab" else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture
            let metadata = isMetadata ? GradleBuilder.readMetadata(file) : nil
            let output = GradleOutput(
                kind: !isMetadata ? .aab : file.path.contains("/androidTest/") ? .testAPK : .apk,
                variant: variant(of: file, metadata: metadata),
                paths: isMetadata ? GradleBuilder.apkPaths(in: metadata, next: file) : [file.path],
                modified: modified, fresh: modified >= date.addingTimeInterval(-1))
            if isMetadata {
                results.append(output)
            } else {
                bundles[file.deletingLastPathComponent().path, default: []].append(output)
            }
        }
        // The file system lists files in no particular order.
        results.sort { ($0.paths.first ?? "") < ($1.paths.first ?? "") }
        for (directory, found) in bundles.sorted(by: { $0.key < $1.key }) {
            let fresh = found.filter(\.fresh)
            if found.count == 1 || !fresh.isEmpty {
                results += found.count == 1 ? found : fresh.sorted { $0.paths[0] < $1.paths[0] }
            } else {
                let newestFirst = found.sorted { ($0.modified, $0.paths[0]) > ($1.modified, $1.paths[0]) }
                results += newestFirst
                diagnostics.append(
                    "\(directory) holds \(found.count) bundles and this build wrote none of them; reporting all, newest first: "
                        + newestFirst.map { ($0.paths[0] as NSString).lastPathComponent }.joined(separator: ", "))
            }
        }
        return results
    }
}

/// What a requested Gradle task writes in one module, and which of the module's outputs that is.
///
/// Outputs are selected by variant rather than by age, because an up-to-date task writes nothing.
struct GradleOutputSelection {
    let task: GradleTask
    /// The output kind the task builds; `nil` for a task that is not an assemble or bundle task.
    let kind: BuildArtifact.Kind?
    /// `Release`, `FreeRelease`, or empty for every variant.
    let variant: String
    /// The module path the task names, or `nil` for a task that runs in every module.
    let modulePath: String?

    init(task: GradleTask) {
        self.task = task
        let parts = task.name.split(separator: ":").map(String.init)
        modulePath = parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
        let name = parts.last ?? ""
        if name == "build" {
            (kind, variant) = (.apk, "")
        } else if let rest = Self.suffix(of: name, after: "assemble") {
            let isTest = rest.hasSuffix("AndroidTest")
            (kind, variant) = (isTest ? .testAPK : .apk, isTest ? String(rest.dropLast("AndroidTest".count)) : rest)
        } else if let rest = Self.suffix(of: name, after: "bundle") {
            (kind, variant) = (.aab, rest)
        } else {
            (kind, variant) = (nil, "")
        }
    }

    /// `Release` for `assembleRelease`; `nil` when `name` is not `prefix` followed by a variant or nothing.
    private static func suffix(of name: String, after prefix: String) -> String? {
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        return rest.first?.isLowercase == true ? nil : String(rest)
    }

    /// The outputs in one module that this task builds.
    ///
    /// A task can name a whole variant (`assembleFreeRelease`), or only a build type or flavor, which builds every
    /// variant with it (`assembleRelease` in a project with flavors). A project that customizes variant names in a
    /// way neither covers gets the outputs this build wrote.
    func select(from outputs: [GradleOutput], diagnostics: inout [String]) -> [GradleOutput] {
        guard let kind else { return outputs.filter(\.fresh) }
        let candidates = outputs.filter { $0.kind == kind }
        guard !variant.isEmpty else { return candidates }
        let exact = candidates.filter { $0.variant.lowercased() == variant.lowercased() }
        if !exact.isEmpty { return exact }
        let partial = candidates.filter { Self.variant($0.variant, contains: variant) }
        if !partial.isEmpty {
            let untouched = partial.filter { !$0.fresh }.map(\.variant).sorted()
            if !untouched.isEmpty {
                diagnostics.append("\(task.name) did not write the \(untouched.joined(separator: ", ")) output; reporting the existing one")
            }
            return partial
        }
        let fresh = candidates.filter(\.fresh)
        if !fresh.isEmpty {
            diagnostics.append(
                "No output is recorded for \(task.name); reporting what this build wrote: "
                    + fresh.map(\.variant).sorted().joined(separator: ", "))
        }
        return fresh
    }

    /// Whether `requested` is a whole part of a camel-case variant name: `Release` or `Free` in `freeRelease`, but
    /// not `Free` in `freemiumRelease`.
    static func variant(_ name: String, contains requested: String) -> Bool {
        let name = name.capitalizedFirst
        let requested = requested.capitalizedFirst
        var start = name.startIndex
        while let range = name.range(of: requested, range: start..<name.endIndex) {
            if range.upperBound == name.endIndex || !name[range.upperBound].isLowercase { return true }
            start = name.index(after: range.lowerBound)
        }
        return false
    }
}

extension String {
    /// The string with its first character in upper case and the rest unchanged.
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
