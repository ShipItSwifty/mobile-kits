import MobileCore
import SwiftyShell
import Testing

@Suite("Sensitive arguments")
struct SensitiveArgumentsTests {
    @Test(
        "Values that can be secret are masked and names stay",
        arguments: [
            (["gradlew", "-PstorePassword=hunter22", ":app:bundle"], ["gradlew", "-PstorePassword=<redacted>", ":app:bundle"]),
            (["gradlew", "-Dkey=a=b", "--tests", "a.B"], ["gradlew", "-Dkey=<redacted>", "--tests", "a.B"]),
            (["flutter", "build", "--dart-define=API=abc"], ["flutter", "build", "--dart-define=API=<redacted>"]),
            (["flutter", "build", "--dart-define", "API=abc"], ["flutter", "build", "--dart-define", "API=<redacted>"]),
            (
                ["xcodebuild", "API_TOKEN=abc", "ONLY_ACTIVE_ARCH=NO", "-destination", "platform=iOS Simulator,id=U"],
                ["xcodebuild", "API_TOKEN=<redacted>", "ONLY_ACTIVE_ARCH=NO", "-destination", "platform=iOS Simulator,id=U"]
            ),
            (
                ["adb", "shell", "am", "start", "-n", "a/.B", "--es", "TOKEN", "'abc'", "-f", "1"],
                ["adb", "shell", "am", "start", "-n", "a/.B", "--es", "TOKEN", "<redacted>", "-f", "1"]
            ),
            (["devicectl", "--environment-variables", #"{"K":"v"}"#], ["devicectl", "--environment-variables", "<redacted>"]),
            (["devicectl", #"--environment-variables={"K":"v"}"#], ["devicectl", "--environment-variables=<redacted>"]),
            (
                ["open", "https://user:pw@example.test/path?code=1#frag"],
                ["open", "https://<redacted>@example.test/path?<redacted>"]
            ),
            (["bundletool", "--ks-pass=pass:abc", "--ks=k.jks"], ["bundletool", "--ks-pass=<redacted>", "--ks=k.jks"]),
            (["tool", "--password", "abc", "--api-key=abc"], ["tool", "--password", "<redacted>", "--api-key=<redacted>"]),
            (["xcrun", "simctl", "bootstatus", "U", "-b"], ["xcrun", "simctl", "bootstatus", "U", "-b"]),
        ])
    func masks(argv: [String], expected: [String]) {
        #expect(SensitiveArguments.redact(argv) == expected)
    }

    @Test("Every error made from a failed command hides the values, and output that repeats them does too")
    func errors() throws {
        let argv = ["gradlew", "-PstorePassword=hunter22-long", "build"]
        let output = ShellOutput(stdout: "", stderr: "wrong password hunter22-long", exitCode: 1)
        let command = CommandSnapshot(displayString: argv.joined(separator: " "))
        let errors: [ShellError] = [
            .exitFailure(command: command, output: output),
            .timeout(command: command, duration: .seconds(5), partialOutput: ShellOutput(stdout: "", exitCode: 0)),
            .spawnError(command: command, reason: "no such file"),
            .outputLimitExceeded(command: command, limit: 1, partialOutput: ShellOutput(stdout: "", exitCode: 0)),
            .canceled(command: command, partialOutput: ShellOutput(stdout: "", exitCode: 0)),
        ]
        for error in errors {
            let mapped = ToolRunner.map(error, argv: argv)
            #expect(!"\(mapped) \(mapped.localizedDescription)".contains("hunter22"), "\(mapped)")
        }
    }
}

@Suite("Build script text")
struct BuildScriptTextTests {
    @Test("Comments go, strings and line numbers stay")
    func comments() {
        let text = "a // one\r\n/* two\n three */ b\nurl = \"https://example.test\" // four\nc = '/* kept */'\n"
        #expect(
            BuildScriptText.withoutComments(text) == "a \n\n b\nurl = \"https://example.test\" \nc = '/* kept */'\n")
        #expect(BuildScriptText.withoutTOMLComments("a = \"#1\" # two\n# three\nb = 1") == "a = \"#1\" \n\nb = 1")
    }
}
