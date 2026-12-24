import Foundation
import MobileCore

/// Decides an app directory's framework from its own files, without walking the repository.
///
/// Precedence (first match wins):
/// 1. `pubspec.yaml` of an app: a top-level `flutter:` key, or a dependency on the Flutter SDK next to app files →
///    `.flutter`. A plugin package (`flutter: plugin:`) is not an app.
/// 2. `package.json` depending on `react-native` or `expo` → `.reactNative`
/// 3. a build script that applies the Kotlin Multiplatform plugin, directly or through a version-catalog alias, or a
///    `src/commonMain` source set, in the directory, a first-level directory, or a module that `settings.gradle[.kts]`
///    includes → `.kmp`. Declaring the plugin (`apply false`, or a catalog entry alone) does not count.
///
/// Returns `nil` when none match, meaning a native app. ``RepositoryInspector`` applies the same rules to every
/// project anywhere in a repository.
public enum FrameworkDetector {
    public static func detect(in directory: String, fileManager: FileManager = .default) -> AppFramework? {
        let root = InspectionRoot(directory)
        if FlutterPubspec(root.url.appendingPathComponent("pubspec.yaml")).isApp { return .flutter }
        if ReactNativeRule.dependency(root.url.appendingPathComponent("package.json"), includingDevelopment: true) != nil {
            return .reactNative
        }
        let children = ((try? fileManager.contentsOfDirectory(atPath: root.url.path)) ?? []).sorted().filter { !$0.hasPrefix(".") }
            .map { root.url.appendingPathComponent($0) }
        let included = ["settings.gradle.kts", "settings.gradle"]
            .flatMap { GradleSettings.modules(root.url.appendingPathComponent($0)) }.map(\.directory)
        let isKMP = ([root.url] + children + included).contains { module in
            GradlePlugins.read(directory: module, root: root)?.plugins.applies(GradlePlugins.kotlinMultiplatform) == true
                || fileManager.fileExists(atPath: module.appendingPathComponent("src/commonMain").path)
        }
        return isKMP ? .kmp : nil
    }
}
