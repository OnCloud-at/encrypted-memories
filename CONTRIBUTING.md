# Contributing to Encrypted Memories

Thank you for helping improve Encrypted Memories. Keep each pull request focused, testable, and safe for all supported Apple platforms.

## Before you start

- Search existing issues and pull requests.
- Open an issue before a large feature or architecture change.
- Never include credentials, private user data, signing files, or local build output.
- You license your contribution under the project's license: the AGPL-3.0 with the additional permission for application stores that the README states.
- PR authors never set app versions, build numbers, release tags, or release notes. Maintainers own releases.
- Coding agents also follow `AGENTS.md`.

## Planning

GitHub issues and milestones hold all planned work. People and coding agents use the same process.

- Each milestone is a release: the next maintenance release, or a feature release such as 1.5 or 2.0.
- Versions follow semantic versioning. A release with a new user-facing feature raises the minor version, for example 1.1.0. A release with only fixes raises the patch version, for example 1.1.1.
- Find the issue before you start. Open one when the work has none.
- Reference the issue in the pull request, for example `Closes #98`.
- Record design decisions and remaining work in the issue, not only in the pull request.
- The `labs` label marks work that ships behind a Labs flag. It stays inert in App Store builds until the maintainers widen the audience.

## Secrets and private data

The repository is public, and a pull request keeps every commit you push, even when a later commit removes a line again.

- Never commit credentials, keys, tokens, certificates, provisioning profiles, or `.env` files.
- Never commit personal data: real names, host names, local paths, device identifiers, or private network addresses. This includes commit metadata.
- Use your GitHub noreply address as commit email, and run `git config --global user.useConfigOnly true`, so Git never derives an address from your machine name.
- CI accepts only the noreply addresses of the account that opens the pull request (`<id>+<login>@users.noreply.github.com` or `<login>@users.noreply.github.com`) and `noreply@github.com` for the committer. A noreply address of another login credits that person's account. Every attribution trailer (`Co-authored-by`, `Signed-off-by`, `Reviewed-by`, `Tested-by`, and similar `-by` keys) must carry the author's own address and must not name a tool.
- Check each commit before you push, not only the final result. CI scans every commit of a pull request, and GitHub push protection blocks known secret formats.

## Architecture rules

- Put shared behavior in `Packages/EncryptedMemoriesKit`.
- Keep platform targets limited to native UI and unavoidable platform adapters.
- Implement each supported feature for macOS, iOS, and iPadOS.
- State an actual platform limitation in the pull request when parity is impossible.
- Do not duplicate business logic across platform targets.
- Prefer a smaller implementation when it preserves behavior and makes regressions less likely.
- Treat `project.yml` as the project source. Do not commit the generated Xcode project.
- Update the pinned SDK patch set when a Proton SDK change modifies vendored code.

The package uses feature modules and shared cores. A feature module owns reusable state, policy, and behavior. The macOS and mobile apps own native presentation and system integration.

## Tests

Every change that alters behavior comes with tests. A test earns its place only when it gives a signal, so keep the suite small and fast.

A test gives:

- A deterministic result. The same code gives the same result on every run and on every machine.
- A result in less than 0.2 seconds.
- A failure only when a real behavior breaks.

What to add:

- A new feature: unit tests for its shared logic in `Packages/EncryptedMemoriesKit`, and one UI test in `iOSUITests` for each user journey. A journey is a path that a person takes through the app to reach a goal. Do not add one UI test for each tap or screen.
- A bug fix: one regression test that fails without the fix and passes with it. Do not add one test for each variant of the same bug.
- A refactor without a behavior change: the existing tests stay green. Add a test first when the changed code has none.
- Test behavior through the code under test. Do not add tests that search source files for code text; they break on renames and stay green when the behavior breaks. Module import rules in `CoreArchitectureGateTests` and build-configuration checks in `ProjectHygieneTests` are the exceptions.

What not to test:

- Layout, pixels, and sweeps over text sizes, window sizes, or rotations.
  The installed-upgrade journeys use the rendered-pixel assertions required by Release upgrade verification.
- Behavior of the framework or the operating system.
- What the type system already states, such as the cases of an enum or the default value of a property.
- Mocks and call counts. Check the result, not how often a fake ran.
- Implementation details, such as private names or the order of internal calls.
- Scale and measure tests. Do not use `measure` blocks, benchmarks, or loops over more than 1,000 items. Test one case for each decision.

Time in tests:

- Inject a clock, and advance a test clock in the test. Never wait on a real clock.
- Do not use `Task.sleep`, `Thread.sleep`, `sleep`, an expectation with a timeout, or a polling loop with a deadline.
- The element wait of an XCUITest (`waitForExistence`, `waitForNonExistence`) is the one exception. It is allowed in a directory whose name ends in `UITests`, such as `iOSUITests`, because a UI test drives another process and has no clock to inject.
- A wait that must succeed on a hosted runner (the first launch, the first photo of the library, a sheet that opens) uses
  `waitForHostedExistence()` of the UI test target. After an action closes a visible control, use
  `waitForHostedDisappearance()` and check the destination. Both helpers check immediately and allow 300 seconds.
  Keep the separate confirmation checks for dialogs. Use a short window to prove that something does not appear.
- In `iOSTests`, use `.hostedTimeLimit` for the whole test. Let `pollUntil` and `yieldUntil` use their default limit for a required state.
- For a negative test, trigger the event that would cause the unwanted change. Check the result after the app acknowledges it.
  If the test needs an observation window, give it a short limit. A successful absence check uses the entire window.

Run `python3 -B .github/scripts/check_test_rules.py --worktree` from the repository root before a commit.
It checks staged edits, unstaged edits and new test files against `HEAD`. It ignores files that Git ignores.
It leaves the index unchanged. CI checks the whole pull request against its merge base.

The hygiene job checks these rules on the lines that a pull request adds to Swift test files. It does not check lines that exist already. It does not check a line that the change only moves, re-indents, or renames with its file. The check prints the file, the line, and the rule of each finding:

- `real-clock-sleep`, `wait-with-timeout`, `real-clock-elapsed`, `polling-deadline`: a wait or an elapsed-time check on a real clock.
  The check also detects common delays through a run loop, timer or dispatch queue.
- `fixed-yields` flags a literal loop that only calls `Task.yield()`. Wait for a signal from the operation.
- `hosted-state-wait` checks direct UI assertions, a result asserted on the next line, and a guard that calls `XCTFail`.
  The UI helper checks the element immediately. The shared dialog limit also applies to dialog actions.
  In hosted app tests, the check flags explicit test limits and common positive checks with a literal polling timeout.
- `long-absence-wait` flags a negative UI assertion that uses the shared limit or a literal window of 60 seconds or more.
  A reviewer still checks compound conditions, indirect waits and durations held in variables.
- `measure-block`, `slow-test-name`: a `measure` block, or a test whose name starts with `measure`, `performance`, or `benchmark`.
- `pixel-or-ocr`: a pixel buffer comparison or text recognition.
- `copied-ui-text`: a UI test in `iOSUITests` that finds an element by its visible text, although the app sets an accessibility
  identifier next to the accessibility label with that text. Use the identifier, for example `app.settingsButton`. The upgrade
  journey of old releases is excluded, because a published release may lack a newer identifier.
- `large-loop`: a loop over more than 1,000 items. The check sees only a number that is written in the loop line, such as `0..<5000`. A reviewer applies the rule to a bound that a constant holds.

A deliberate exception is a comment that the pull request adds, on the same line or alone on the line above: `// test-rule-exception: <reason of at least 20 characters>`. The check prints each exception, and the reviewer judges it. A reason like "needed" does not pass.

The check also counts the test functions that the pull request adds and removes. A pull request that adds more than 25 tests needs the label `test-budget` and one sentence in the pull request text that explains why. A maintainer sets the label.

The job summaries of the package tests and the hosted iOS tests list the ten slowest tests. The sum of all test durations of each job has a baseline in `.github/test-duration-baseline.json`. A step reports a warning when the sum grows by more than 10 percent over the baseline. A maintainer sets a new baseline from the log of a green run:

```bash
python3 .github/scripts/report_test_durations.py <log> --label package --baseline .github/test-duration-baseline.json --update-baseline
```

The hosted package job can repeat failed tests once. A local run keeps the first result.
The script selects failed XCTest cases by module, class and method. For Swift Testing it uses the full test ID from the
6.4.0 event stream. A parameterized test repeats with all its arguments. The selection can include up to 20 cases.
The script starts a new process without a rebuild. Each selected test must pass exactly once with the same argument rows.
A failed log capture, an interrupted test process or an incomplete result fails the job.

Both iOS test steps check the result bundle after a successful process exit.
The aggregate result must be `Passed`. At least one test must pass and none may fail.
The total must equal the sum of passes, failures, skips and expected failures.
Use the aggregate counts for this check. A device can count each iteration of a repeated test.

## Pull request scope

- Use one pull request for one coherent change.
- Explain the user-visible result and the supported platforms.
- List the tests that you ran.
- State how many tests the pull request adds and removes.
- Identify any manual check that remains.
- Keep unrelated formatting and refactors out of the pull request.
- Do not weaken a test to hide an application defect.

GitHub runs repository hygiene, Swift style, package tests, iOS app tests, and both platform builds. The iOS UI tests run locally before you submit the pull request (see Local verification). A maintainer reviews the result before merge.

## Own your pull request

You own your pull request until a maintainer merges or closes it. A review can take time, and a fix that is not urgent can wait for a later release.

- Keep your branch current with `main` while the pull request waits.
- Rebase onto `main` when `main` moves on, and resolve every conflict yourself.
- Run the local gates again after a rebase, then push the updated branch.
- Answer review comments and push the requested changes.

## Local verification

Run focused tests while you work. Before you request review, run these local checks:

- the focused tests of the code that you changed;
- the style check of the changed files: `BASE_SHA=<base> HEAD_SHA=<head> ./scripts/verify-swift-style.sh`;
- the shell build of each app that your change touches (see below);
- the iOS UI tests, when the change touches a path of the local UI gate (see below);
- the device runs that CI does not do: the iPhone Duo simulator, iPad, repeated runs of a flaky test,
  macOS runtime behavior, and mutation runs.

Run the full local gates only when your change touches storage, a migration, backup, or deletion:

```bash
./scripts/verify-tests.sh
./scripts/verify-ios-app-tests.sh
./scripts/verify-ios-app-tests.sh ui
./scripts/verify-universal-core.sh fast
```

A pull request that changes storage paths lists the evidence in its text: mutation evidence with one row
per safety guard, an independent review, and the full local gates above.

A pull request runs repository hygiene and the Swift style check on Linux. The merge queue runs the package
tests, the iOS app tests and both platform builds before the merge. Changes only to `Wiki/**`, `site/**`,
the root `README.md` or `SECURITY.md` skip these macOS jobs when the queue uses ALLGREEN and no Swift file changed;
all other changes run them.
For every gate that you did not run locally, write "covered by the merge queue" in the pull request. The iOS UI
tests are the exception: the merge queue never runs them (issues #1134 and #1197). The worker `iOS UI verification`
stays in the workflow and finishes as skipped. The required check `iOS UI tests` runs on Linux, confirms that the
worker was skipped by the path policy, and finishes as success, so the required checks stay satisfied.

If GitHub cancels a Mac job before it starts, a Linux job checks the assignment in the same merge group.
Only the first attempt can request one replacement for each affected Mac. The replacement runs the same steps on the
same commit. The required checks wait for its results. They still fail if a required result is missing.
No job requeues a pull request or changes a branch rule.

The package worker runs the Debug and SDK tests while the macOS worker compiles the package tests in Release.
The Swift package and architecture checks each require both results. A Release error stops the macOS app shell build.

The iOS worker builds all required package products for iOS and macOS before it starts the simulator.
Each platform uses its own temporary Xcode scheme. The architecture check requires both build results.
The check reads the dependency graph in the Xcode result bundle. It requires both the product and its module.
Xcode can silently omit an unknown scheme entry, even when it reports a successful build.

The local UI gate: run `./scripts/verify-ios-app-tests.sh ui` before you submit the pull request, on the default
iPhone simulator and on the iPhone Duo (see below), when the change touches `iOSApp`, `iOSWidget`, the `Shared` files that `project.yml` compiles into the app, `iOSUITests`, `VendorPatches`, a
workflow file, `project.yml`, a package manifest, the UI test tooling, a `Resources` bundle of a package, or a package
module that the iOS app or a UI module reaches. `is_ui_relevant` and `UI_RELEVANT_MODULES` in
`.github/scripts/queue_path_policy.py` define these paths once. To check a branch, fetch first and then run
`BASE_SHA="$(git merge-base origin/main HEAD)" HEAD_SHA=HEAD GITHUB_OUTPUT=/dev/null python3 .github/scripts/queue_path_policy.py`;
the merge base keeps newer changes of `main` out of the diff, so the result covers only your own changes.
The line `local UI gate applies` means that the gate applies. State the UI test run and its result in the pull request.

`ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=1 ./scripts/verify-tests.sh` skips the vendored SDK tests for a quick local run.
CI refuses this switch, and the gate before review runs without it.

The hosted package tests and the hosted iOS tests run a failed test once more, because a loaded runner makes a timing test
fail once (`ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS=1` for `verify-tests.sh`; `-retry-tests-on-failure -test-iterations 2`
for `xcodebuild`). The local gates keep the retry off, so a flaky test fails on your Mac. A test that fails twice, a crash,
and a build error still fail the job. The job summary and a warning of the run name every test that passed only on a retry;
fix such a test and do not leave it.

An attempt of the hosted iOS test run that takes longer than 60 minutes ends with its process group
(`.github/scripts/run_with_timeout_retry.py`). The wrapper runs one new iteration per case only when the
complete log and the result bundle agree that every case finished its first iteration without a failure.
Recorded failure, incomplete evidence, or an exit from the command itself prevents the replacement run.
If the command exits by itself, the step keeps its exit status. A warning lists each process that outlives the command.
The step limit of 125 minutes holds both attempts. The job summary and a warning name the retry. Before the retry,
the wrapper renames the first result bundle to `-attempt1.xcresult`. The job does not upload that bundle.
A test that passes only on a retry passes the queue and shows in the warnings. A race that fails in a fraction of the runs can
pass the queue this way, so fix each test that the warnings name.

The UI wrapper can repeat one failed runner start. It requires exit 65 and a complete log with no test case.
It accepts a runner bootstrap error or a Busy refusal from SpringBoard for the UI runner itself.
If Xcode wrote a result bundle, it must contain zero cases or one synthetic runner failure that matches the log.
An unreadable bundle or a different result prevents the retry.
It keeps the first log and reports the retry. A case result, an interrupted command or a failed log capture prevents this retry.
The job summary lists slow UI attempts and tests that passed after a failed iteration.
When XCTest cannot match an interrupting system alert, the summary names the test and omits the dialog text.
Check the preceding test for a late permission request before you increase a wait.
The offline backup and installed upgrade tests allow a SpringBoard notification banner to disappear on its own.
They wait up to ten seconds only for `NotificationShortLookView`. They never tap the banner.
System alerts, sheets, dialogs, unknown interruptions and persistent banners still fail these tests.
For a missing animation notification, the report measures the gap from the preceding XCTest idle wait.
It reports the total in a warning even when the test passes. The summary identifies the affected tests.
The report also warns about five or more identical element queries that span at least 30 seconds without an action.
It lists the longest interval per test and omits the element text. Check the wait and its expected result.
A slow runner can also cause this pattern. These warnings do not change the test result.
The result bundle determines the verdict. The timing report cannot trigger a retry or change that verdict.

The UI wrapper also ends a run that has a broad regression. After 8 different failed test cases in a row (no passed case
in between; `UI_TEST_FAIL_FAST_AFTER`, and 0 turns this off) it ends the test command with its process group and exits with
status 123 (`.github/scripts/stop_after_failed_cases.py`). The group gets TERM and up to 10 seconds to shut down
before KILL. The error annotation and the summary name the failed cases. The result bundle can be incomplete.
A manual run of `Pull request verification` uses this wrapper. The local UI gate runs the suite without it.

`./scripts/verify-ios-app-tests.sh ui` runs the UI tests. They launch the app in the simulator on an offline test
account and tap through it. They need no Proton account and no network. Add a UI test when you add a user action.
On the iOS 26.5 runtime XCTest reports elements as not hittable that a touch reaches; tap such an element by coordinate with
`tapOnScreen` (or press it with `pressOnScreen`) of the UI test target instead of `tap()`.
The iOS app tests and UI tests need a Mac with Apple silicon: the Proton Drive SDK has no x86_64 iOS Simulator build.

Run the platform shell build when your change affects that app:

```bash
./scripts/verify-macos-app-shell.sh
./scripts/verify-ios-app-shell.sh
```

Use the shared build root documented in the README. Do not create build caches in the repository or `/private/tmp`.

## Release ownership

A pull request must not set an app version, build number, release tag, or release notes.
After tested changes reach `main`, a maintainer publishes a GitHub Release.

- `v1.2.0-beta.1` and `v1.2.0-rc.1` publish only to internal TestFlight.
- `v1.2.0` submits iOS and macOS to App Review and selects automatic release after approval.

Automation derives one shared Apple build number from the immutable GitHub Release ID and validates it with App Store Connect before starting Xcode. Separate prerelease and stable releases get new builds even on the same source commit. Keep beta tags and their notes unchanged as release history; publish a new stable release instead of renaming a beta. Retrying the same release reuses its build number. Releases through `v1.0.2-beta.3` retain their previously uploaded, commit-derived numbers.

Write owner-written notes under `## English`. This is the only required release-notes section.
Keep notes short and understandable to app users. For a maintenance release, `Bug fixes and performance improvements.` is enough; technical details belong in the pull request.
Without platform subsections, English applies to both platforms.
Optional `### All Platforms`, `### iOS and iPadOS`, and `### macOS` subsections let each platform receive shared text plus its specific text.

`## Deutsch` is optional and uses the same structure. English is used for `de-DE` when German is absent.

Automation sends only extracted owner text to Apple. It never sends contributor names, pull request lists, or generated changelog text.
Contributors have no release-note work.

Before stable replacement, automation waits for both new builds.
It validates both platform plans before it changes either review submission.
It removes lower active review versions independently per platform only in Apple-removable states.
It waits for `DEVELOPER_REJECTED`, updates the same version record, and starts a new review submission.
It does not delete that record or create a fallback for that platform when Apple rejects the update.
It refuses equal or newer active versions or unsafe states.

The manual `External TestFlight` workflow runs from `main` with one published release tag.
It reuses existing builds and never rebuilds or uploads.
It also adds the builds to the internal group, so an external beta is always an internal beta, too.
It enables the public link of the external group and shows the link in the job summary.
It uses the `testflight-external` environment.
`TESTFLIGHT_EXTERNAL_GROUP_NAME` optionally overrides `External Testers`.
Stable and prerelease release tags can be promoted externally.

## Release upgrade verification

The Apple release workflow finishes both distribution builds before it tests installed upgrades.
Both uploads depend on successful upgrade tests on iOS Simulator and macOS.
This gate runs for stable releases and prereleases. It does not add a pull request check.
Full verification runs in the merge queue.

The gate uses the candidate's GitHub publication time. It selects stable predecessors published in the preceding 70 days.
It always includes the previous stable release, even after a longer gap.
A prerelease also includes the last published beta within the window.
The gate budgets 48 cases. If the sources need more, it keeps the newest complete sets of twelve, including the selected beta.
The summary lists omitted sources and the rotation. The release ID modulo the number of systems determines the rotation.
Each source must contain its own upgrade entry.
Every stable release from `minimumPublicRelease` in `Tests/UpgradeFixtureTests/Fixtures/releases.json` on stays supported.
The summary names each one that only its recorded states cover. The package tests open those states on every merge.
It warns about a supported release with neither an installed upgrade nor recorded states. Record its states before it leaves the window.

The test apps use Release optimization and the exact release commit, with
`ENCRYPTED_MEMORIES_UPGRADE_TEST` set only for these separate builds.
The archive and upload configurations never enable the synthetic account.
Storage, migrations, and task algorithms run through their existing implementations.
Only macOS upgrade probes admit devices without Metal 3 under
`#if ENCRYPTED_MEMORIES_UPGRADE_TEST && os(macOS)`; shipping hardware admission stays unchanged.
The journey logs the real Metal devices and their Metal 3 support. It retains the production
grid and all rendered-pixel assertions, so failed rendering still fails the gate.
The macOS journey does not click a visible window of another process at normal or modal-panel level.
A system dialog can cover a Settings tab. The journey first waits for the tab's frame.
If the control is covered, the journey moves only its own Settings window.
It chooses a title-bar position that is clear at both ends of the drag and avoids the window controls.
It plans 32 points of clearance for the control and checks the actual position after the drag.
The control must be unobstructed and hittable before the click.
A covered library control fails the journey.
The pixel checks use a photo that no foreign window covers.
After submitting a search on macOS, the journey presses Tab to close the suggestions.
It checks the query text, all eight results and the photo pixels together.
Metadata parity means exact string equality of `CFBundleShortVersionString` and `CFBundleVersion`
with each published GitHub release's authoritative version and build number.
The shared release identity helper and the existing build-number helper supply both archive and probe values.
Each built, cached, and installed probe must match before its old or new journey phase starts.
Evidence records the expected release, source commit, and actual bundle values.
These journeys also verify commit, storage, and task paths. External authentication-header
acceptance remains unverified. Tracked versions and build numbers remain unchanged.
Synthetic photos, inference, and a loopback server replace external inputs and services.
The server records uploads independently of app data. Duplicate uploads fail the journey.
The journey kills the old app during backup claim, remote receipt, and local completion;
model download, install record, and promotion; index embedding and commits; and thumbnail loading and storage.
The new app must load the saved session, retain preferences, and finish the work through the native UI.

The backup journey starts from consent that is already saved on disk.
At the held task boundary, it waits within the existing preparation budget for
`photoBackup.enabled.v1 == true` in the exact owned app container's preferences.
Missing consent or unreadable preferences fail the gate. The task remains held until SIGKILL.
The journey compares the saved consent before the kill, after install-over, and after UI verification.
It neither writes preferences nor enables backup in the replacement app.

Each source runs its own `scripts/update-proton-sdk.sh` in separate source and SDK scratch directories.
Xcode can reuse the candidate's package downloads within the same upgrade job.
Both generated projects must have identical, nonempty `Package.resolved` files.
Each build still resolves its pinned versions and uses separate package checkouts and DerivedData.
If the pins differ or the candidate cache is unavailable, the build uses its own download cache.
Only completed builds enter the cache, keyed by source, toolchain, architecture, platform, and test-build inputs.
The standalone upgrade target uses a synchronized source folder. The harness replaces its files before each test build.
This keeps a cached project in sync with added, renamed or removed UI helpers.
A typical cold run needs two app builds per platform; cached historical products remove one build per source.
Release metadata also keys the cache,
so distinct releases on one commit cannot reuse the wrong version or build number.

The upgrade gate divides the work between jobs to keep the estimated time and disk use within the configured limits.
The prepare job builds the jobs from the one list of interruption points in `scripts/upgrade-test/run_journey.py`
(`--list-points`) and the selected sources (`.github/scripts/release_upgrade.py`).
Each source runs each point once. Every release rotates the starting position, even when no source exceeds the cap.
The order is older iOS, newer iOS, then each eligible Mac. Three systems each get one point per task and source.
A defect that appears at one point on only one platform can escape this gate.
The planner first checks whether one point fits with all sources in one job.
If this fails, it divides the releases into the fewest batches of equal or nearly equal size that fit.
Each batch needs a stable source.
The planner then divides the points into jobs for each batch.
When the sources divide evenly, the planner can combine adjacent point groups and split their sources between the same jobs.
This reduces repeated app builds. The job count and the maximum number of cases per job stay within the original limits.
A beta shares its jobs with a stable release.
Each job compares Keychain access groups with its latest stable source.
The prepare summary lists the sources and points for each job.
The release build selects the default hosted Mac and Xcode version. Each extra Mac adds one system to the plan.
Each job requires its label's Xcode major. Within that major, prefer the declared release version, then the newest non-beta installation.
Change the release build requirement only when Apple raises the minimum for submissions. The upgrade gate has no separate annual setting.
To add a hosted Mac, append its published `xcode-N` label to `extra_macos_runners` in `.github/scripts/release_upgrade_config.json`.
The planner skips labels that do not guarantee the release Xcode major or newer. It reports each skip before assigning points.
With more systems than task groups, some systems miss some groups in a single release.
The ordinary UI tests cover iPad.
Each job plans no more than 165 of its 180 minutes, including its explicit provisioning reserve.
A job plans `provisioning + 12 x sources + case x sources x points` minutes, with 8.0 minutes per iOS case and 1.5 minutes per macOS case.
The estimates use the job means of v1.1.0-rc.1 and v1.1.0.
Those builds took up to 12.8 minutes per source. The slowest iOS point averaged 9.2 minutes.
The longest single case in those two releases took 10.9 minutes.
The 165-minute limit leaves a margin against the estimate only.
A job that combines slow points or runs on a slower runner can still reach its 180-minute timeout.
The prepare job reports the cost and fails if a point cannot fit or the plan exceeds 256 jobs. A valid deliberate
override records the normal plan when it fits. Otherwise it records the omitted points by configuration.
Only one Linux job acknowledges the override. A new interruption point or source needs no workflow edit.

A case has one retry for infrastructure failures. A failed simulator boot or a timeout before the first test gets a fresh case.
An Accessibility timeout requires the same startup failure in the log and result bundle, with no test case started.
A result read can take 60 seconds. A timeout repeats only the read of that bundle.
This gives a loaded runner three times the former read budget and keeps both reads within two minutes.
The summary names the retry. A failed assertion never triggers a retry. Missing proof still blocks both uploads.

Each UI run gets up to 600 seconds to start its first test case. The 180-second preparation budget starts
when the first test case starts, when the old app reaches its checkpoint on its own, or when the UI run ends, whichever comes first.
The 240-second verification budget starts with the first test case or the end of the run.
A slow UI runner start on a loaded runner therefore cannot use up either budget.
The standalone UI test checks each navigation condition immediately and waits if the condition is false.
It still checks the selected pane, the search results and the rendered photo pixels where applicable.
After verification, the result bundle must show that all selected cases passed, including exactly one `testInstalledAppJourney`.
Passing only the helper tests cannot confirm the upgrade.
Each iOS configuration uses at least two jobs (`MIN_IOS_JOBS`) when it has at least two points.
Each batch uses at most one job per point before the planner distributes the sources.
`.github/scripts/release_upgrade_config.json` holds the capacity of each configuration: `provision_minutes`,
`available_gib`, `peak_gib`, `case_gib`, one basis for each number (`measured`, `measured on another runtime`, or
`estimated`), and the evidence.
A job plans `provision_minutes` extra minutes and `peak_gib + case_gib x sources x points` GiB, and its free disk at
the start must reach `available_gib`. The prepare job adds jobs until both limits hold.
On both platforms the planner can combine point lists and divide stable sources equally between the same jobs.
The number of jobs stays the same in each batch. No job exceeds the previous maximum number of cases.
A batch with a previous beta can combine one job per source when the combined list has an even number of points.
The last two jobs each build the latest stable source and the beta. Each tests half of the combined list.
If the jobs cannot divide the work this way, the next job keeps all sources in that batch.
With four stable sources and one hosted Mac the gate plans 48 cases in five jobs.
Each of the four iOS jobs runs eight cases. The macOS job runs sixteen.
The estimate is 448 runner-minutes in total and 94 minutes for the longest job.
Measured: iOS 26 provisioning (run 43908282083: export 181 s, import 55 s, 8.18 GiB of disk), free disk at the job start
(35 to 36.8 GiB), and the per-case disk of macOS (0.125 GiB, run 41098205915). Measured on another runtime: the per-case
disk of iOS 27 (0.52 to 0.91 GiB on the iOS 27.0 runtime of run 41098205915). Estimated: the reserve of
the iOS 27 and macOS jobs, the per-case disk of iOS 26, and every `peak_gib`. `peak_gib` rests on the three-source builds of
run 41098205915 (25.9 to 26.5 GiB free after the builds, from 35 to 36 GiB), and the iOS 26 value adds the runtime. The
planner reuses it for every source count, so a plan with more than three sources can underestimate the build footprint.
The eight-minute estimate can be low. Four successful iOS 27.2 jobs in runs 48475330496 and 48549966225
averaged 8.28 to 9.65 minutes per case. The summary also estimates the longest job on the newer iOS runtime at ten minutes per case.
This second estimate keeps the same build and provisioning costs. It does not change the job count or the timeout.
Both runs tested the same beta. Other releases and runners can take longer.
The repository variable `RELEASE_UPGRADE_PROVISIONING` is an optional override. It holds a JSON array of objects with
`platform`, `os`, `device`, `provision_minutes`, `available_gib`, `peak_gib`, `case_gib`, and `evidence`. `os` is a JSON
string (`"26"`, not `26`), and `device` is `null` for macOS. The planner names the field of a wrong value. An object replaces the
checked-in capacity of the configuration that it names, with the same validation. It cannot change a runner or a runtime pin:
the planner refuses the other keys. The job summary names the source of each plan: `release_upgrade_config.json` with the
basis of each number, or `RELEASE_UPGRADE_PROVISIONING`. The planner refuses a missing capacity.
The planner rejects cold provisioning values below the measured floors (236 seconds and 8.18 GiB); the checked-in values add a margin.
This single sample did not measure runner variation or prove app execution.
A prior hosted journey lost 10.9 GiB over 12 cases (about 0.91 GiB per case); the checked-in values budget that growth in
addition to the runtime.
The job does not delete the exported runtime after the import. Run 43908282083 kept its export until its last disk sample,
so the 8.18 GiB include the export and the import.
The planner considers the release Xcode major and the preceding major for iOS. It skips any major below the app's deployment target.
The planner and the journey read that target from `project.yml` on the trusted main checkout, independently of the release tag.
Each iOS job selects the newest compatible standard iPhone runtime of its requested major, even when newer majors are installed.
The older slot downloads a runtime only if a successful query finds no compatible runtime for that slot.
The download uses the known version for the requested major, or its initial release when no version is recorded.
A query error or a bundle mismatch fails the job. The job checks the exported version and imports exactly one image.
Apple can serve multiple builds for the same version (23F73 and 23F77 for iOS 26.5).
The job summary records the selected version and build. The planner still reserves time and space for the download.
The job fails when its available disk is below the declared minimum, and the summary of a blocked release names the disk
and runtime step outcomes.
Hosted jobs have run installed upgrades on both iOS versions. In run 49514395366, jobs 152455560226 and 152455560231
each passed nine iOS 26.5 cases. Other jobs failed. A failed gate blocks both uploads unless a maintainer uses the
explicit override from `main`.
The job compares patch versions before build numbers.
It checks device support when the inventory lists device types. It excludes internal runtimes and device-specific variants.
A release runtime uses the identifier `com.apple.CoreSimulator.SimRuntime.iOS-` followed by the version with dashes.
For example, the variant `iOS-27-2-iPhone19-4` (build 24B91016s) cannot replace the standard iOS 27.2 runtime.
Each case ends with `simctl delete` of its simulator. macOS moves that device's data into `Deleting-<uuid>` directories
of TMPDIR, which a system process empties asynchronously (#1008). The journey keeps nothing in TMPDIR and must not remove
these directories, because the system owns them. A hosted runner under load emptied them too slowly: in run 41098205915
a shard grew TMPDIR from 0 to 8.6 GiB and lost 10.9 GiB of free disk over its 12 cases (about 0.91 GiB per case; #498
measured up to 0.9 GiB per case), starting from 26.0 to 26.5 GiB free after the builds. About 28 cases therefore fill the
runner disk. An idle
local host empties the directories within minutes, so a rehearsal cannot show the hosted growth.
A failing case keeps the app's system log. The evidence also holds the runner load, the free disk and the size of
the large build and Simulator directories, and each case's timing and free disk.
The job summary shows the free disk at the start and the end. The journey step prints only result, timing and disk
lines, because GitHub cuts a step log at about 10 MB; the full output stays in the retained `release-upgrade.log`.
A historical source keeps only its published app; its build scratch is deleted after the build.

The iOS journey installs the new app with `simctl install` over the existing app.
It never removes the app or resets its data between the old and new phases.
A local journey selects the newest compatible installed runtime. Set `UPGRADE_RUNTIME_VERSION` to request a minimum within one major.
The preflight and each case use the same selection rules.
If no compatible runtime is available, the journey lists the installed runtimes and fails before it creates a device.
One version can be installed with more than one build. The journey selects the newest build of the selected version and
passes the bundle path of that runtime to `simctl create`. `simctl create` cannot prove which build a created device boots, so
the journey reads the version and the build of the booted device with `simctl getenv` and fails when they differ from the
selected runtime. It also fails when the bundle of the selected runtime states another build than the registry lists. The
selected version and build go to the journey log (`Owned iOS Simulator runtime:`), to `simulator-runtime.json` of the evidence
and to the job summary.
The new phase does not seed a session: loss of the real simulator Keychain entry fails the journey.
The seed marker records both the loopback server URL and the case-specific account UID.
A validated case identifier contains exactly 32 ASCII hexadecimal characters (`0-9`, `a-f`, `A-F`); its maximum length is 32.
The test entry rejects every other identifier with an explicit error before it can become an account path component.
A changed case or server, or an old URL-only marker, requires a new seed.
An unchanged case and server retain the existing session.
Set `UPGRADE_NATIVE_SOURCE` to the published source tag for native regressions.
The native seed regression uses `UPGRADE_NATIVE_SEED_TARGET=HEAD`, `UPGRADE_NATIVE_WORKING_COPY=1`,
and `UPGRADE_RELEASE_TAG` set to an existing published release for the candidate metadata
with `.github/scripts/test_upgrade_journey.py UpgradeJourneyTests.test_native_seed_identity_survives_restarts_and_reseeds_changed_cases_or_servers`.
Set `UPGRADE_NATIVE_SEED_PLATFORM=iOS` to include the old-format file in a fresh owned simulator container.
The default macOS run also checks that an unchanged identity preserves the saved session contents.
The opt-in simulator-isolation regression also passes `UPGRADE_RELEASE_TAG` explicitly.
Both regressions require published metadata even when the source is an untagged working-copy revision.
Both macOS installations use one temporary self-signed identity, without release credentials.
Only the synthetic macOS session persists outside the Data Protection Keychain.
Production Keychain access groups must match the last supported stable release.
The check (`.github/scripts/keychain_entitlements.py`) builds each app's ordered group list as Apple does:
the `keychain-access-groups` entries, the application identifier, then the app groups. The new list must start
with the whole previous list; only app groups may follow. The default group and every group of saved items stay.
Each signed bundle has its own App Store profile: the app and every app extension that it embeds. The release reads
the extensions from `project.yml` (`.github/scripts/xcodegen_project.py`). Each extension target reads its profile
from its own `PROVISIONING_PROFILE_SPECIFIER` build setting, and `extension_profiles` of the build matrix names
its profile. The distribution check validates the profile, signature and app groups of every `PlugIns/*.appex`.
An app extension shares Keychain items with its app only through an app group and never declares
`keychain-access-groups`. Its entitlements file holds only `com.apple.security.application-groups` on iOS; on macOS
it also holds `com.apple.security.app-sandbox`, which must be true. Any other entitlement, network access included,
needs a new entry in `EXTENSION_ENTITLEMENTS`. The signed extension holds exactly the app groups of its app. The
check refuses every signed bundle with `get-task-allow` set to true.

macOS-Keychain-Persistenz über das Update wird nicht im Prüfbau geprüft; abgedeckt durch iOS-Simulator und Entitlement-Vergleich.

For a local rehearsal, use the iOS simulator through the configured shared build queue.

```bash
bash scripts/test-release-upgrade.sh --target HEAD --release-tag "$CANDIDATE_RELEASE_TAG" --sources "$UPGRADE_NATIVE_SOURCE" --platform iOS --working-copy
```

The Apple release workflow runs the macOS upgrade tests on a GitHub-hosted Mac.
XCTest uses the foreground mouse and keyboard. A background shell still controls the active desktop.
Outside GitHub-hosted macOS runners, the journey stops before the first host check by default.
Run the macOS build, package tests and upgrade harness tests locally without desktop interaction.
For interactive debugging only, reserve a dedicated Mac and explicitly add `--allow-macos-desktop` for that run.
Never add that flag to a shared script or workflow.

Set `CANDIDATE_RELEASE_TAG` to an existing published app release. The local working-copy rehearsal
uses that release's metadata and reports its separate source identity; it is not a shipping artifact.
Without `--working-copy`, the source commit must match the published tag. Missing or mismatched
GitHub releases fail; no project fallback supplies metadata.
The rehearsal creates no release or tag and performs no Apple upload.
Use only a simulator that the rehearsal owns. Never install a test build on a physical iPhone or iPad.
Omit `--working-copy` to test an exact committed revision.
Use `--points` with one or more named interruption points for focused diagnosis.
Logs, UI result bundles, and the server ledger remain under the shared build root's `UpgradeCheck/evidence` directory.
The release workflow uses trusted default-branch automation, so its changes take effect after merge.

A failed upgrade stops both uploads and records its cause in the job summary.
A maintainer can retry the run after fixing the cause.
A hosted runner that goes away ends an upgrade job without a failed step, and so does a full runner disk. The job
`Classify the upgrade failure` reads the jobs of the run and names each failed upgrade job in the summary. A job is
`lost its runner` only when no step failed, the job ran for less than its time limit (`JOB_TIMEOUT_MINUTES` in
`.github/scripts/release_upgrade.py` states the 180 minutes of the workflow, with a margin of 5 minutes) and its check-run
annotations (the `checks: read` scope) say, at the level `failure`, that the hosted runner lost communication with the
server. The job must also have concluded `failure`: a cancelled job or a job that timed out is never read as a lost
runner. An annotation about a full disk (`No space left on device`) or the warning of the runner that its disk is nearly
full (`running out of disk space`) names a full runner disk instead, at every level and also next to the lost-runner text.
That is a capacity problem and never retried. The lost connection must be the only failure annotation.
Warnings and notices may accompany it. Missing or unreadable annotations block the retry.
A failed step, a timeout, a failed job outside the upgrade gate and a
job record with a missing field or an end before its start are never read as a lost runner.

For a missing assignment, the release and the queue both accept the release build's default Mac label and eligible extra labels.
`pull-request.yml` sets the queue worker label directly. That label must match an accepted release label for a replacement.
Both require a completed, cancelled job, runner ID zero, no runner name, no steps and GitHub's exact failure annotation for a job that no hosted runner acquired.
Only the known macOS capacity notice can accompany that failure. A notice alone or a long wait proves nothing.

`Retry a lost upgrade runner` checks each complete attempt of `testflight-internal.yml` in this repository after
failure or cancellation. It re-runs a run at most `MAX_RUNNER_RETRIES` (15) times. If every failed upgrade lost its
runner, it re-runs the failed jobs. If GitHub did not assign a Mac in the first attempt, the workflow selects the
affected build or upgrade by job ID. A retry of failed jobs alone can leave cancelled jobs untouched. For multiple
affected builds it selects the StoreKit check. For multiple affected upgrade jobs it selects the scope report so that
the signed packages remain available. GitHub also runs dependent jobs. A later attempt re-runs only the failed jobs
also for a missing Mac, so that upgrade jobs that passed do not run again. That needs a run that concluded `failure`.
Both retry paths stop if an upload, distribution or submission already ran in any attempt of the run. They also stop for conflicting runner
annotations, ambiguous job names, a test failure, a full disk or unknown evidence.
The first job checks out only the default branch and classifies failures with read access to `contents`, `actions`
and `checks`. The second job has only `actions: write`. It checks out nothing and runs no repository code.
It checks the attempt and final state again before requesting a retry. The scripts receive the run ID, attempt
and retry target through environment variables. They never interpolate fields from the triggering run into shell code.
To deliberately override the gate, dispatch `Apple release` from `main` with an existing published
`release_tag`, the same value in `upgrade_override_tag`, and a nonempty `upgrade_override_reason`.
One Linux job records the deliberate exception instead of requesting a Mac per omitted upgrade job.
The plan retains the omitted cases. Automatic release events cannot override the gate.

## iPhone Duo verification

Build with Xcode 27.1 or newer. Select an installed iOS 27 runtime that supports iPhone Duo, starting with iOS 27.1.
`project.yml` keeps the existing deployment targets. The selected Xcode supplies the SDK;
do not pin a versioned `SDKROOT` or a machine-specific Xcode path.

Select the full Xcode toolchain with `DEVELOPER_DIR`, then use the existing test scripts:

```bash
export IOS_TEST_DESTINATION="platform=iOS Simulator,name=iPhone Duo,OS=latest"
./scripts/verify-ios-app-tests.sh
./scripts/verify-ios-app-tests.sh ui
unset IOS_TEST_DESTINATION
```

Without an override, app and UI tests select one available standard iPhone. They use the newest supported iOS version
before they rank the models. Within a version they prefer the iPhone 17 Pro, then the iPhone 17 Pro Max, then the
iPhone 17 (`.github/scripts/ios_simulator.py`). They prefer iOS 27 (minimum 27.2) and fall back to iOS 26 (minimum 26.5).
The minimum versions come from `.github/scripts/release_upgrade_config.json`. The scripts report the selected version.
The default command fails if no supported standard iPhone is available.
A hosted runner can remount a runtime during a job. While CoreSimulator stores a supported runtime but offers no
iPhone on it, the command asks again for about two minutes. Without a stored supported runtime it fails at once.
Use an explicit destination to diagnose another version or device.
A named override selects the newest matching runtime. `OS=27` matches 27.x; `OS=27.1` matches
27.1 and 27.1.x. A three-component value such as `OS=27.1.0` matches exactly, with missing runtime
components treated as zero. An omitted OS or `OS=latest` selects the newest runtime.
OS values must use `latest` or one to three numeric components. Invalid OS values, empty `id=` or
`OS=` fields, and fields without `=` fail with exit 64. Simulator names containing a comma are not
supported; use `id=` for those devices. An `id=` override selects an existing simulator directly.
Both test modes wait for that simulator
to boot and pass the same device ID to Xcode. `build-for-testing` does not boot a simulator.
Command tests cover these choices in `.github/scripts/test_ios_test_commands.py`.

The Duo simulator starts on its outer display. Set the fully open, book, and tabletop poses in
Device Hub before their runs. XCTest and `simctl` have no fold or pose command in Xcode 27.1.
Rotation uses the documented `XCUIDevice.orientation` property; rotation does not open the inner display.
Record the actual pose and orientation for each result. Do not label a window resize as a display handoff.
Fold and unfold during grid, viewer, selection, and search flows remain manual checks.

An explicit Duo baseline can expose existing failures without changing the default simulator run.
List each failure, its evidence, and its owning issue in the pull request. Keep every existing assertion;
correct the underlying behavior or test assumption in its owning change.

References: [Preparing your app for iPhone Duo](https://developer.apple.com/documentation/technologyoverviews/preparing-your-app-for-iphone-duo),
[Device Hub interaction](https://developer.apple.com/documentation/xcode/interacting-with-your-app-in-device-hub),
and [XCUIDevice.orientation](https://developer.apple.com/documentation/xcuiautomation/xcuidevice/orientation).
