import Foundation
import Logging
import MobileCore
import SwiftyShell
import XcodeBuildKit

/// Lists the destinations `xcodebuild -showdestinations` reports as valid for a scheme.
///
/// ```swift
/// let destinations = try await DestinationDiscovery(shell: shell)
///     .availableDestinations(scheme: "ExampleApp", workspace: "ExampleApp.xcworkspace")
/// let simulators = destinations.filter(\.isSimulator)
/// ```
///
/// Pass one back to a build with `.custom(destination.specifier.value)` as its
/// ``XcodeDestination``. That value keeps the `arch` and `variant` the row reports, so it selects
/// the same destination even where the Mac lists several under one identifier. To get one row per
/// identifier instead, pass `collapsingVariants: true`.
public struct DestinationDiscovery: Sendable {
    private let shell: ShellContext
    private let timeout: Duration?
    private let logger = Logger.forType(DestinationDiscovery.self)

    /// - Parameter timeout: Limit for the `xcodebuild` run; exceeding it throws
    ///   ``MobileKitError/timedOut(operation:seconds:)``. `nil` waits indefinitely.
    public init(shell: ShellContext = .init(), timeout: Duration? = nil) {
        self.shell = shell
        self.timeout = timeout
    }

    /// The destinations valid for `scheme`, simulators first, each group sorted by name; destinations
    /// that share a name keep the order `xcodebuild` lists them in.
    ///
    /// `xcodebuild` can exit non-zero and still list usable destinations (for example when some
    /// are ineligible); those destinations are returned.
    ///
    /// - Parameters:
    ///   - workspace: The `.xcworkspace`; used when given.
    ///   - project: The `.xcodeproj`; used when there is no workspace.
    ///   - includeGeneric: Include generic build destinations: those `xcodebuild` lists with a
    ///     placeholder identifier, such as `Any iOS Device`, and those it lists with no identifier,
    ///     such as `Any Mac`.
    ///   - collapsingVariants: Keep one row per platform and identifier, for callers that want one
    ///     entry per device. `xcodebuild` lists a Mac once for each architecture and variant it can
    ///     run a product as (`arm64` and `x86_64`, native, Mac Catalyst, Designed for iPad), all under
    ///     one identifier; collapsed, the row kept is the first one listed with no `variant`, else the
    ///     first one listed, so the native destination wins. Its `arch` and `variant` are those of
    ///     that row, so its ``XcodeBuildDestination/specifier`` still selects exactly that
    ///     destination. Generic destinations have no identifier to collapse on and are never merged.
    ///     Defaults to `false`: every row `xcodebuild` lists is returned.
    /// - Throws: ``MobileKitError/commandFailed(command:exitCode:output:)`` when `xcodebuild` exits
    ///   non-zero and its output lists no matching destination.
    public func availableDestinations(
        scheme: String,
        workspace: String? = nil,
        project: String? = nil,
        includeGeneric: Bool = false,
        collapsingVariants: Bool = false
    ) async throws -> [XcodeBuildDestination] {
        var xcodebuild = XcodeBuild(context: shell)
        if let workspace {
            xcodebuild = xcodebuild.workspace(workspace)
        } else if let project {
            xcodebuild = xcodebuild.project(project)
        }
        let family = xcodebuild.option(.scheme(scheme)).option(.quiet).showDestinations()
        let command = family.command()
        logger.info("Discovering destinations", metadata: ["scheme": "\(scheme)"])
        let output = try await ToolRunner.capture(family, timeout: timeout)
        let combined = [output.stdout, output.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        let listed = XcodeBuildDestination.parse(combined).filter { includeGeneric || !$0.isGeneric }
        let destinations = Self.ordered(collapsingVariants ? Self.collapsingVariants(listed) : listed)
        if output.exitCode != 0, destinations.isEmpty {
            logger.error(
                "xcodebuild -showdestinations failed and listed no matching destination",
                metadata: ["scheme": "\(scheme)", "exitCode": "\(output.exitCode)"])
            throw ToolRunner.commandFailed(argv: [command.executableName] + command.arguments, output: output)
        }
        logger.info("Discovered destinations", metadata: ["scheme": "\(scheme)", "count": "\(destinations.count)"])
        return destinations
    }

    /// One row per platform and identifier: the first listed with no variant, else the first listed.
    /// Rows without an identifier are kept as they are, in their listed positions.
    static func collapsingVariants(_ destinations: [XcodeBuildDestination]) -> [XcodeBuildDestination] {
        struct Key: Hashable {
            let platform: XcodeBuildDestinationPlatform
            let identifier: String
        }
        func key(_ destination: XcodeBuildDestination) -> Key? {
            guard let udid = destination.udid, !udid.isEmpty else { return nil }
            return Key(platform: destination.platform, identifier: udid)
        }
        var kept: [Key: Int] = [:]
        for (offset, destination) in destinations.enumerated() {
            guard let key = key(destination) else { continue }
            if let existing = kept[key] {
                if destinations[existing].variant != nil, destination.variant == nil {
                    kept[key] = offset
                }
            } else {
                kept[key] = offset
            }
        }
        return destinations.enumerated().compactMap { offset, destination in
            guard let key = key(destination) else { return destination }
            return kept[key] == offset ? destination : nil
        }
    }

    /// Simulators before other destinations, each group by name, ties in their listed order.
    static func ordered(_ destinations: [XcodeBuildDestination]) -> [XcodeBuildDestination] {
        destinations.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.isSimulator != rhs.element.isSimulator { return lhs.element.isSimulator }
                if lhs.element.name != rhs.element.name { return lhs.element.name < rhs.element.name }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
