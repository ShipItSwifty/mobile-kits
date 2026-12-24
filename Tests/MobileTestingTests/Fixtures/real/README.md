# Real tool output

Artifacts captured from real runs, replayed by `RealOutputTests`. They exist so parsers are checked against
what the tools actually write, not against hand-written approximations.

| Path | Captured from |
|---|---|
| `gradle-test-retry/build/test-results/test/TEST-probe.ProbeTest.xml` | Gradle 9.8.0 + `org.gradle.test-retry` 1.6.6, JUnit Jupiter. Four tests (pass, always-fail, flaky, `@Disabled`) with `maxRetries = 2`. The report holds **one `testcase` per attempt** (seven entries) and its header counts every attempt. Hostname scrubbed. |
| `gradle-parameterized/` | Gradle 9.8.0 + JUnit Jupiter 6.1.3, no retry plugin. A parameterized test with a custom display name (`check`, three arguments, the first fails) and a `@TestFactory` (`row`, two rows, the first fails). Gradle writes every invocation under the method's name, exactly as a retry plugin writes attempts. Hostname scrubbed; the build script is reduced to what matters. |
| `flutter-machine/*.jsonl` | `flutter test --machine` from a real Flutter app (four scripted tests: pass, skip, flaky, always-fails). `first-attempt` fails two, `rerun-by-name` is `--name` selecting two (event IDs renumber), `flaky-only-first-attempt` fails one, `all-passing` passes. They contain what real output contains: non-JSON text before the events (`Resolving dependencies…`), JSON arrays (VM-service events), a hidden `loading <file>` test, `skipped: true` with `result: success`, and `error` events with stack traces. |
| `jest/*.json` | `jest --json` from a real React Native app (the scripted suite plus the app's own: 40 tests). `first-attempt` fails two, `rerun-by-name` is `--runTestsByPath … --testNamePattern …`, where the unselected tests report `pending`. Jest reports absolute paths, scrubbed to `/project/`. |
| `jest/suite-does-not-compile.json`, `jest/one-suite-does-not-compile.json` | `jest --json` on a project whose only test file, or one of two, requires a missing module. Jest reports `status: "failed"`, a `message`, and no assertion. |
| `swift-test-mixed/` | `events.jsonl` and `xctest.xml` from one `swift test` run (Swift 6.4) of a package with Swift Testing (pass, failing first argument, warning issue, known issue) and XCTest (one of three fails). |
| `swift-test-xctest-only/` | The same reports when only the XCTest tests ran: the event stream has no test. |
| `swift-testing-events/nested-suites.jsonl` | `swift test --event-stream-output-path` (Swift 6.4) on a package with a two-level nested suite (`Outer/Inner`: pass, two failures), a top-level test and a parameterized test with one failing argument. Test IDs carry the full suite path plus a trailing `File.swift:line:column`. |
| `xcresult-clone-failure/` | `xcresulttool get test-results tests/summary --compact` plus the `xcodebuild` log from a run that hit `Failed to clone device named 'iPhone 17'` (exit 65). |
| `xcresult-recovered/` | The same project's serial retry, which passed. Devices include `"platform": "iOS Simulator"`. |
| `xcresult-failure-locations/` | `xcresulttool get test-results tests/summary --compact` from a unit-test run on an iPhone 17e simulator (iOS 27.0): `testPasses`, `testFlaky` (fails at `SmokeTests.swift:42`) and `testAlwaysFailsWhenAsked` (`:46`). The failing `Test Case` nodes carry no location; each has a `Failure Message` child with `sourceLocation` (`filePath`, `lineNumber`). Project path scrubbed to `/project/`. |
| `xcresult-parameterized/`, `xcresult-iterations/`, `xcresult-retry/` | `xcresulttool get test-results tests/summary --compact` (macOS 27.4) for that package run with `xcodebuild test`, with `-test-iterations 3`, and with `-retry-tests-on-failure`. `Arguments` and `Repetition` nodes sit below their `Test Case`, whose own result covers all of them. Device id scrubbed. |

Local paths are scrubbed. To refresh one, re-run the tool and replace the file; the tests state what they expect.
