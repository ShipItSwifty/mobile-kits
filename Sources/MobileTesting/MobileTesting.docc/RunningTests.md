# Running tests and reading results

Test runners return a ``TestExecution``. Inspect its status and parsed run; failing tests remain
in the run, while ``TestExecutionFailure`` means the tool produced no usable test outcomes.

```swift
let execution = try await GradleTestRunner().run(
    task: .unitTest(variant: "debug"),
    in: GradleProject(directory: "/path/to/project")
)
print(execution.run.summary)
```

A tool can also fail for a reason no test shows, such as a module that did not compile while others
were tested. ``TestExecution/isIncomplete`` is then `true` and ``TestExecution/incompleteReason``
says why. Treat such a run as failed even when its summary has no failures.

For an existing artifact, ``NativeResultReader`` detects the format from the path where possible.
Pass `format` and, for ambiguous JUnit files, `runner` when detection is not enough:

```swift
let run = try await NativeResultReader().read(
    "build/test-results/test",
    format: .junit,
    runner: .gradle
)
```

An `.xcresult` requires macOS and Xcode. JUnit, Jest, Flutter machine output, and Swift Testing
event files can be read from either supported host when their files are available.

## Repeated tests

A test that failed and then passed on a retry is reported once, as passed, with its `attempts` and
`flaky` metadata. Xcode, Surefire, and Bazel say in their results which runs were retries. Gradle
does not: its JUnit XML looks the same for the attempts of a retried test and the invocations of a
parameterized one. ``RepeatedTestCases`` decides which it is. By default repeats count as attempts
only when the project's build scripts configure retries, and as separate tests otherwise, so a
failing invocation is never hidden by a later passing one.

## Topics

- ``RepeatedTestCases``

- ``TestExecution``
- ``TestExecutionFailure``
- ``NativeResultReader``
- ``ParsedTestRun``
- ``TestSummary``
