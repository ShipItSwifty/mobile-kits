import Foundation

/// Reads Gradle scripts and version catalogs as text, without running them.
package enum BuildScriptText {
    /// `text` without `//` and `/* */` comments (Kotlin, Groovy). Strings and line breaks are kept,
    /// so a URL in a string survives and line numbers still match the file.
    package static func withoutComments(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        // Normalized so a CRLF pair, one Character in Swift, cannot hide a line end.
        let characters = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var index = 0
        /// The quote that closes the current string: one or three characters.
        var quote: [Character]?
        func matches(_ token: [Character], at position: Int) -> Bool {
            position + token.count <= characters.count && Array(characters[position..<position + token.count]) == token
        }
        while index < characters.count {
            let character = characters[index]
            if let open = quote {
                if character == "\\", open.count == 1, index + 1 < characters.count {
                    result.append(contentsOf: characters[index...index + 1])
                    index += 2
                } else if matches(open, at: index) {
                    result.append(contentsOf: open)
                    index += open.count
                    quote = nil
                } else {
                    // A single-quoted string never spans lines, so an odd quote cannot swallow the file.
                    if character == "\n", open.count == 1 { quote = nil }
                    result.append(character)
                    index += 1
                }
            } else if matches(["/", "/"], at: index) {
                while index < characters.count, characters[index] != "\n" { index += 1 }
            } else if matches(["/", "*"], at: index) {
                index += 2
                while index < characters.count, !matches(["*", "/"], at: index) {
                    if characters[index] == "\n" { result.append("\n") }
                    index += 1
                }
                index += 2
            } else if character == "\"" || character == "'" {
                let open: [Character] =
                    matches([character, character, character], at: index) ? [character, character, character] : [character]
                quote = open
                result.append(contentsOf: open)
                index += open.count
            } else {
                result.append(character)
                index += 1
            }
        }
        return result
    }

    /// TOML `text` without its `#` comments.
    package static func withoutTOMLComments(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var quote: Character?
            for index in line.indices {
                let character = line[index]
                if let open = quote {
                    if character == open { quote = nil }
                } else if character == "\"" || character == "'" {
                    quote = character
                } else if character == "#" {
                    return String(line[..<index])
                }
            }
            return String(line)
        }.joined(separator: "\n")
    }

    /// The file at `url` without comments, or `nil` when it cannot be read.
    package static func read(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return url.pathExtension == "toml" ? withoutTOMLComments(text) : withoutComments(text)
    }
}
