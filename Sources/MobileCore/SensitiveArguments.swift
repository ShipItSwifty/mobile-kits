import Foundation
import SwiftyShell

/// Hides values that can hold credentials when an argv is put in an error, a log, or evidence.
///
/// The argv a process runs with is never changed. Names stay readable, so a report still says which
/// property or extra was passed. Masked are:
/// - Gradle and JVM properties (`-Pname=value`, `-Dname=value`) and Dart defines;
/// - `NAME=value` build settings and environment assignments;
/// - intent extras (`--es name value` and the other `--e…` options);
/// - `--environment-variables` payloads;
/// - the query, fragment, and user info of URLs;
/// - the value of an option whose name says it is a password, secret, token, or key.
///
/// `YES`, `NO`, `true`, and `false` stay as they are: they say how a tool was configured and hold no secret.
package enum SensitiveArguments {
    package static let mask = "<redacted>"

    /// `argv` with sensitive values masked.
    package static func redact(_ argv: [String]) -> [String] {
        scan(argv).argv
    }

    /// `text` with every value masked in `argv` replaced, for tool output that repeats its arguments.
    ///
    /// Short values are left alone, since replacing them would garble unrelated words.
    package static func redact(output text: String, of argv: [String]) -> String {
        scan(argv).values.filter { $0.count >= 8 }.sorted { $0.count > $1.count }
            .reduce(text) { $0.replacingOccurrences(of: $1, with: mask) }
    }

    /// `error` with the argv it carries masked. The case and any captured output stay the same.
    package static func redact(_ error: ShellError, argv: [String]) -> ShellError {
        let masked = redact(argv)
        guard masked != argv else { return error }
        let command = CommandSnapshot(displayString: masked.joined(separator: " "))
        switch error {
        case .exitFailure(_, let output): return .exitFailure(command: command, output: output)
        case .timeout(_, let duration, let output): return .timeout(command: command, duration: duration, partialOutput: output)
        case .decodingError(_, let stream): return .decodingError(command: command, stream: stream)
        case .parsingError(_, let reason): return .parsingError(command: command, reason: reason)
        case .outputLimitExceeded(_, let limit, let output):
            return .outputLimitExceeded(command: command, limit: limit, partialOutput: output)
        case .canceled(_, let output): return .canceled(command: command, partialOutput: output)
        case .spawnError(_, let reason): return .spawnError(command: command, reason: reason)
        case .invalidConfiguration, .commandNotFound, .workflowConditionFailed: return error
        }
    }

    // MARK: - Rules

    private static let intentExtras: Set<String> = [
        "-e", "--es", "--ez", "--ei", "--el", "--ef", "--ed", "--eu", "--ecn", "--eia", "--eial", "--ela", "--elal", "--efa", "--efal",
        "--eda", "--edal", "--esa", "--esal",
    ]
    /// Options whose value contains `=` without being an assignment.
    private static let structuredOptions: Set<String> = ["-destination", "-o"]

    private static func scan(_ argv: [String]) -> (argv: [String], values: [String]) {
        var result: [String] = []
        var values: [String] = []
        func hide(_ value: some StringProtocol) -> String {
            let value = String(value)
            let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            if bare.isEmpty || ["YES", "NO", "true", "false"].contains(bare) { return value }
            values.append(bare)
            return mask
        }
        for (index, argument) in argv.enumerated() {
            let previous = index > 0 ? argv[index - 1] : ""
            if index > 1, intentExtras.contains(argv[index - 2]) {
                result.append(hide(argument))
            } else if previous == "--environment-variables" || namesSecret(previous) {
                result.append(hide(argument))
            } else if index > 0, !structuredOptions.contains(previous), let equals = assignment(in: argument) {
                result.append(argument[...equals] + hide(argument[argument.index(after: equals)...]))
            } else if let url = sensitiveURLParts(in: argument) {
                var text = argument
                for part in url { text = text.replacingOccurrences(of: part, with: hide(part)) }
                result.append(text)
            } else {
                result.append(argument)
            }
        }
        return (result, values)
    }

    /// The `=` of a property, define, or `NAME=value` assignment.
    private static func assignment(in argument: String) -> String.Index? {
        guard let equals = argument.firstIndex(of: "=") else { return nil }
        let name = argument[..<equals]
        if name.hasPrefix("-P") || name.hasPrefix("-D") || name == "--environment-variables" { return equals }
        if name.hasPrefix("-") {
            // `--dart-define=NAME=value` keeps the define's own name.
            if name == "--dart-define" {
                let rest = argument.index(after: equals)
                return argument[rest...].firstIndex(of: "=") ?? equals
            }
            return namesSecret(String(name)) ? equals : nil
        }
        return name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])*$"#, options: .regularExpression) != nil ? equals : nil
    }

    private static func namesSecret(_ option: String) -> Bool {
        option.hasPrefix("-")
            && !option.contains { "=:/".contains($0) }
            && option.range(
                of: "passw|passphrase|(^-*|-|key|store)pass$|secret|token|api-?key$", options: [.regularExpression, .caseInsensitive])
                != nil
    }

    /// The user info and everything from the query on, of a URL argument.
    private static func sensitiveURLParts(in argument: String) -> [String]? {
        guard let scheme = argument.range(of: "://") else { return nil }
        let rest = argument[scheme.upperBound...]
        var parts: [String] = []
        let authority = rest.prefix { !"/?#".contains($0) }
        if let at = authority.lastIndex(of: "@"), at > authority.startIndex { parts.append(String(authority[..<at])) }
        if let start = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let query = rest[rest.index(after: start)...].drop { $0 == "'" || $0 == "\"" }
            let trimmed = query.last == "'" || query.last == "\"" ? query.dropLast() : query
            if !trimmed.isEmpty { parts.append(String(trimmed)) }
        }
        return parts.isEmpty ? nil : parts
    }
}
