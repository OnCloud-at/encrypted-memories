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

GitHub runs repository hygiene, Swift style, package tests, iOS app tests, and both platform builds. The iOS UI tests run locally before you submit the pull request and nightly on `main` (see Local verification). A maintainer reviews the result before merge.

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
The Swift package and architecture checks each require both results. A Release error stops the other macOS builds.

The architecture check builds all required package products in one temporary Xcode scheme per platform.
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

The hosted safety net is the nightly UI run on `main`, on the default simulator and on the iPhone
Duo (issue #1134). A release needs a green nightly run for its commit (issue #1166). The nightly run
is not a required check and never blocks a merge.

A pull request that changes `iOSApp`, `iOSWidget`, `iOSUITests`, `project.yml`, or the UI test scripts runs the iOS UI tests
on the iPhone Duo simulator of a hosted runner when it has the label `ui-duo`. A maintainer sets the label, or starts the workflow
`iPhone Duo UI tests` by hand on any branch. The suite takes 100 to 150 minutes on a hosted runner, so the job stops after 210 minutes.
The label is not set on every pull request, because the nightly run covers the iPhone Duo on `main` every day. The job is advice, not a gate:
it is not a required check, and its result never blocks the merge queue. A red Duo job still shows on the pull request.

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
before KILL. A case that fails again in its repeat counts once. A failed wait takes up to 300 seconds, and the iPhone
Duo runs each failed case twice, so the stop comes in time only when the series begins early enough; otherwise the step
still reaches its limit. The error annotation and the summary name the failed cases. The result bundle can be incomplete.
On a hosted runner the job counts as a real failure and no retry starts. A failed job on the self-hosted Mac, a stop included, is
run again on hosted runners, except for a full disk, which is never retried; the re-run report does not list the names of the stop. A normal failure of a few
tests never reaches the limit. The wrapper is used by the nightly, the Duo and the manual queue workflows; the local gate
command does not use it.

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

## Release nightly gate

The prepare job of the Apple release workflow starts a release only on a commit with a green nightly UI run (issue #1166).
`.github/scripts/release_nightly_gate.py` reads the newest run of `nightly-ui-tests.yml` whose head commit equals the
release commit. A run for an older or a newer commit never counts. An open scheduled or manually dispatched run of
that commit refuses the release. The refusal names the open run, so an older green run cannot hide it. Of the completed runs the newest one decides,
ranked by the start of its latest attempt and then by id: a newer red run is not hidden by an older green one, and a
re-run of an older run counts as the newest run. The job needs the `actions: read` scope for this read.

The newest completed run counts only when all of these hold:

- The event is `schedule` or `workflow_dispatch`. A run of another event is refused, also when an older scheduled run
  of the same commit is green: the newest completed run decides.
- The run concluded `success`, and each of the two UI jobs exists once in the latest attempt, concluded `success`
  and ran in the attempt of the run. A rerun of only the failed jobs leaves a job in an older attempt, so the gate
  refuses it: re-run all jobs of the nightly run, or start a new run.
- Each job has one evidence artifact that did not expire and belongs to the release commit. Two artifacts of one name
  refuse the release, also when one of them expired.
- The evidence file names that job, run, attempt and commit, its counts add up, at least one test passed and none failed.
  The gate derives this again and does not trust the `ok` field alone, because `ok` judges only the result bundle.
  Every number must be a real integer; a boolean or a decimal number is refused.

The age of the run is not limited. The refusal says so when the run is older than 14 days. The refusal names the run,
the job and every failed condition that the data shows in the job summary, not only the first. The simulator name is not
checked. The gate tries each GitHub call up to four times, like the release workflow, and reads within one budget of four
minutes. A call that hangs, an encrypted or corrupt evidence archive and an answer with a missing field end in a refusal
with its text, never in a timeout of the step or a traceback.

To start a nightly run for a release commit, run `gh workflow run nightly-ui-tests.yml --ref <tag>` with the release
tag or a branch at the release commit. The workflow has no inputs and tests the head of the chosen ref. That ref must
contain the workflow file, so a commit older than the workflow needs a newer commit. When both jobs are green, re-run the release.
The deliberate override of the release gates (see the upgrade verification below) skips this read and records its
reason in the job summary. The nightly run itself is not a required check.

The nightly iPhone Duo job needs 98 to 153 minutes on a hosted runner, so it stops after 210 minutes, and its preparation,
build and test steps have limits of their own. When a nightly job cannot get a runner, loses it or reaches a time limit, the workflow
`Retry a nightly UI run` starts the nightly run once more with all of its jobs, because the release gate reads only the
latest attempt. It acts only when the run is at attempt 1 and the check-run annotations of every failed job name the
infrastructure (`.github/scripts/ci_failure_kind.py`). A separate test failure on a hosted Mac blocks the retry,
even when GitHub also reports a lost runner or a timeout. A full disk or a manual cancellation blocks the retry.
For a step timeout, the annotation must identify one completed step with a failure, cancellation or timeout.
A step timeout of a nightly UI job (the preparation, the build or the tests, which all run before the evidence steps)
can leave an unreadable or missing result bundle, so the steps `Write the UI test evidence` and `Retain the UI test evidence` can fail as well.
The retry accepts exactly these two failures, and only when the step that timed out comes before them in the job and the
annotations for the same simulator say that the result bundle is missing or unreadable and that the evidence file is missing.
Both evidence steps must be completed failures, in their workflow order. A timeout during the hosted test step requires
successful test evidence. A timeout of a later step does not excuse evidence failures. The annotation `The operation was canceled.` that GitHub adds after a timeout does not block the retry.
A job timeout does not excuse these steps. Any other failed step, any other failure annotation or incomplete step record
blocks the retry.
The write job checks that the first attempt still has a final result of failure or cancellation.
A failure in attempt 2 fails the run.
The default-simulator job prefers the repository's self-hosted Mac runner (#1773). That Mac also runs other work, so a
failed job on it never decides alone, also when a test failed, except for a full disk, which is never retried: the retry workflow re-runs the run, and the re-run uses
hosted runners only. The job `Nightly iOS UI tests (default simulator)` of the re-run names the UI tests that failed on the
self-hosted runner, in its summary and in a warning. A failure on the hosted runners of attempt 2 fails the run.

A run of `Pull request verification`, `Nightly iOS UI tests`, `iPhone Duo UI tests` or `Apple release` that fails, hits a time
limit or is cancelled gets a summary in the separate workflow `Summarize a failed run`
(`.github/scripts/ci_health_summary.py`). The summary lists each failed job with its cause (infrastructure or real, read from the
check-run annotations like the nightly retry) and its first failed step. It is not a required check, starts nothing and changes
no result. In a merge group it identifies a failed result check separately from its failed worker. A setup or cleanup
failure in the result check still counts as a separate failure.

## Release upgrade verification

The Apple release workflow finishes both distribution builds before it tests installed upgrades.
Both uploads depend on successful upgrade tests on iOS Simulator and macOS.
This gate runs for stable releases and prereleases. It does not add a pull request check.
Full verification runs in the merge queue.

The source list includes every published stable GitHub release from `v1.0.5` onward.
`OLDEST_SUPPORTED_STABLE` in `.github/scripts/release_upgrade.py` defines this lower bound:
1.0.5 was the first public App Store version; earlier releases were admission tests.
A prerelease also checks the previous published beta.
Only `v1.1.0-beta.2` can be excluded, and only as the previous beta.
The job summary states `nicht getestet: v1.1.0-beta.2 (kein Prüfeinstieg)`.
Beta 2 had only testers. The full verification in the merge queue checks the 1.0.5 state fixtures.
Any other predecessor without the test entry or a matching versioned overlay fails the gate.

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
The v1.0.5 Enable tap can reach a task boundary before its preference reaches disk;
the immediate tap-to-SIGKILL case is a known historical limit and is not covered by this journey.

Each source runs its own `scripts/update-proton-sdk.sh` in separate source and SDK scratch directories.
Xcode can reuse the candidate's package downloads within the same upgrade job.
Both generated projects must have identical, nonempty `Package.resolved` files.
Each build still resolves its pinned versions and uses separate package checkouts and DerivedData.
If the pins differ or the candidate cache is unavailable, the build uses its own download cache.
The `v1.0.5` overlay is pinned to its published commit and must apply cleanly.
A source without its own test entry also receives the candidate's five test-entry files. Each of these files must compile
against that source's protocols. When a candidate file needs a type that the source lacks, pin the older file as
`scripts/upgrade-test/overlays/<tag>.payload/<path below Sources>`. `v1.0.5` pins `ProtonDriveBackend/UpgradeTestBackend.swift`,
`MLSearchAppleAdapter/UpgradeTestSmartSearch.swift` and `PhotoLibraryBackupAdapter/UpgradeTestPhotoLibrary.swift`, byte-exact
from their recorded commits.
After the overlay applies, a guard scans all five installed test-entry files (the pinned ones too) against that source and
names the symbols of the recognized forms that the old release cannot provide, so the failure names the missing symbol instead
of breaking the build. The scan is a heuristic: it covers capitalized names, bare capitalized identifiers, and
`Capitalized.member` / `).member` forms. Implicit members, lowercase receivers, and argument labels are not covered; a payload
file can still fail to compile through them. The local rehearsal, which builds every source, is the proof that a release builds.
The build fails for a pinned file outside the five paths and for a pin on a release with its own test entry.
Later releases carry their inactive test entry and require no overlay, with one exception:
`v1.1.0-beta.3` predates the hosted Metal admission, so its pinned overlay adds only that test-only admission.
Only completed builds enter the cache, keyed by source, toolchain, architecture, platform, and test-build inputs.
The standalone upgrade target uses a synchronized source folder. The harness replaces its files before each test build.
This keeps a cached project in sync with added, renamed or removed UI helpers.
A typical cold run needs two app builds per platform; cached historical products remove one build per source.
Release metadata also keys the cache,
so distinct releases on one commit cannot reuse the wrong version or build number.

The upgrade gate divides the work between jobs to keep the estimated time and disk use within the configured limits.
The prepare job builds the jobs from the one list of interruption points in `scripts/upgrade-test/run_journey.py`
(`--list-points`) and the selected sources (`.github/scripts/release_upgrade.py`). By default each device and OS
configuration tests each source at each point exactly once.
The planner first checks whether one point fits with all sources in one job.
If this fails, it divides the releases into the fewest batches of equal or nearly equal size that fit.
Each batch needs a stable source.
The planner then divides the points into jobs for each batch.
When the sources divide evenly, the planner can combine adjacent point groups and split their sources between the same jobs.
This reduces repeated app builds. The job count and the maximum number of cases per job stay within the original limits.
A beta shares its jobs with a stable release.
Each job compares Keychain access groups with its latest stable source.
The prepare summary lists the sources and points for each job.
The plan includes iPhone on iOS 26 and 27, and the macOS 27 host. The gate does not cover iPad; the normal UI tests
cover iPad.
The gate does not cover macOS 26: no hosted macOS 26 image carries the Xcode that builds this project. The planner
rejects a macOS 26 configuration.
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

The optional recorded patch profile distributes the twelve reviewed points for v1.0.5 and v1.1.0 across the three systems.
Each system still tests backup, model installation, indexing and thumbnails for both releases.
The latest stable release, every unrecorded source and every new point keep all systems.
The first launch tests for the recorded states remain mandatory. Each worker verifies the sequence of interruption points.
The parent checks every scenario and its completed count against the recorded manifest.
These tests do not prove installation or system integration.
Use this profile only after comparing the full and reduced plans on the same candidate and verifying the retained journeys.
Set `RELEASE_UPGRADE_PROFILE` to `recorded-patch:<tag>@<40-character commit SHA>` for that candidate only.
Leave it unset for normal releases. A beta, a release candidate or a new release line uses full coverage.
Only changes to the five known string catalogs, tests and selected documentation qualify.
The planner checks both sides of renames against the preceding stable release. Unknown files or unreadable history require full coverage.
The planner checks the fixture tree and the published commits. A source without matching evidence keeps every system.
The summary lists each reduced job's sources and points. This profile never overrides the nightly gate or the upload barriers.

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
`estimated`), and the evidence. Exactly one iOS configuration sets `default_runtime` to true for local journeys.
Each configuration uses `runtime_version` as the minimum iOS version for that major release.
A job plans `provision_minutes` extra minutes and `peak_gib + case_gib x sources x points` GiB, and its free disk at
the start must reach `available_gib`. The prepare job adds jobs until both limits hold.
On both platforms the planner can combine point lists and divide stable sources equally between the same jobs.
The number of jobs stays the same in each batch. No job exceeds the previous maximum number of cases.
A batch with a previous beta can combine one job per source when the combined list has an even number of points.
The last two jobs each build the latest stable source and the beta. Each tests half of the combined list.
If the jobs cannot divide the work this way, the next job keeps all sources in that batch.
The full plan tests each source at each point once per system.
With three stable sources and twelve points, the full plan has 108 cases in eight jobs.
It estimates 814 runner-minutes in total and 114 minutes for the longest job.
On iOS 26, three jobs each test one source at nine points. A fourth job tests all three sources at the remaining three points.
Each job runs nine cases. Twelve cases would need 33.2 GiB and exceed the 32 GiB budget.
With four stable sources the full plan has 144 cases in eleven jobs. On iOS 26, four jobs each test one source at eight points.
Two jobs each test two sources at the other four points. Each of the six jobs runs eight cases.
With eight stable sources, a single iOS 26 point would need 166 minutes.
Two batches of four sources each keep all points within the same time and disk limits.
With twelve stable sources, a single macOS point would also need 166 minutes.
Two batches of six use four macOS jobs. Each job tests three releases at all twelve points.
Measured: iOS 26 provisioning (run 43908282083: export 181 s, import 55 s, 8.18 GiB of disk), free disk at the job start
(35 to 36.8 GiB), and the per-case disk of macOS (0.125 GiB, run 41098205915). Measured on another runtime: the per-case
disk of iOS 27 (0.52 to 0.91 GiB on the iOS 27.0 runtime of run 41098205915; the pin is iOS 27.2). Estimated: the reserve of
the iOS 27 and macOS jobs, the per-case disk of iOS 26, and every `peak_gib`. `peak_gib` rests on the three-source builds of
run 41098205915 (25.9 to 26.5 GiB free after the builds, from 35 to 36 GiB), and the iOS 26 value adds the runtime. The
planner reuses it for every source count, so a plan with more than three sources can underestimate the build footprint.
The eight-minute estimate can be low. Four successful iOS 27.2 jobs in runs 48475330496 and 48549966225
averaged 8.28 to 9.65 minutes per case. The summary also estimates the longest iOS 27 job at ten minutes per case.
This second estimate keeps the same build and provisioning costs. It does not change the job count or the timeout.
Both runs tested the same beta. Other releases and runners can take longer.
The repository variable `RELEASE_UPGRADE_PROVISIONING` is an optional override. It holds a JSON array of objects with
`platform`, `os`, `device`, `provision_minutes`, `available_gib`, `peak_gib`, `case_gib`, and `evidence`. `os` is a JSON
string (`"26"`, not `26`), and `device` is `null` for macOS. The planner names the field of a wrong value. An object replaces the
checked-in capacity of the configuration that it names, with the same validation. It cannot change a runner or a runtime pin:
the planner refuses the other keys. The job summary names the source of each plan: `release_upgrade_config.json` with the
basis of each number, or `RELEASE_UPGRADE_PROVISIONING`. The planner refuses a missing capacity.
The planner rejects iOS 26 values below the measured floors (236 seconds and 8.18 GiB); the checked-in values add a margin.
This single sample did not measure runner variation or prove app execution.
A prior hosted journey lost 10.9 GiB over 12 cases (about 0.91 GiB per case); the checked-in values budget that growth in
addition to the runtime.
The job does not delete the exported runtime after the import. Run 43908282083 kept its export until its last disk sample,
so the 8.18 GiB include the export and the import.
The iOS 26 job first checks the installed runtimes. It skips the download when the selected runtime passes the bundle check.
Only a successful inventory with no usable runtime permits the job to download iOS 26.5.
A query error or a bundle mismatch fails the job. The job checks the exported version and imports exactly one image.
Apple can serve multiple builds for the same version (23F73 and 23F77 for iOS 26.5).
The job summary records the selected version and build. The planner still reserves time and space for the download.
The job fails when its available disk is below the declared minimum, and the summary of a blocked release names the disk
and runtime step outcomes.
Hosted jobs have run installed upgrades on both iOS versions. In run 49514395366, jobs 152455560226 and 152455560231
each passed nine iOS 26.5 cases. Other jobs failed. A failed gate blocks both uploads unless a maintainer uses the
explicit override from `main`.
Each upgrade job selects the newest compatible installed iOS version within its major release.
The minimum versions are iOS 26.5 and iOS 27.2. The job compares patch versions before build numbers.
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
The release matrix supplies the minimum iOS version (`runtime_version`, major.minor) for each iOS configuration.
The local journey defaults to iOS 27 with a minimum of 27.2. The preflight and each case use the same selection rules.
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
bash scripts/test-release-upgrade.sh --target HEAD --release-tag "$CANDIDATE_RELEASE_TAG" --sources v1.0.5 --platform iOS --working-copy
```

The Apple release workflow runs the macOS upgrade tests on a GitHub-hosted Mac.
XCTest uses the foreground mouse and keyboard. A background shell still controls the active desktop.
Between releases, use **Actions → Rehearse a macOS upgrade → Run workflow** on a trusted revision.
The workflow becomes available after it reaches the default branch. It requests read access to repository contents.

1. Select the published stable source tag, for example `v1.0.5`.
2. Select a newer published stable target tag. The default mode tests the two tagged commits.
3. To test the selected branch instead, enable **use_selected_revision**. The target tag then supplies only the version and build metadata.
   This mode also accepts the same tag for the source and metadata.
4. Inspect the case summary and download the log and UI results within 14 days.

Each run checks every macOS interruption point for one source. It changes no release and performs no Apple upload.
The regular release gate still tests the sources in the release plan.

Local and self-hosted runs with `--platform macOS` stop before the first host check by default.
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

A missing assignment is different. The queue, nightly and release workflows require a completed, cancelled `xcode-27`
job, runner ID zero, no runner name, no steps and GitHub's exact failure annotation for a job that no hosted runner acquired.
Only the known macOS capacity notice can accompany that failure. A notice alone or a long wait proves nothing.

`Retry a lost upgrade runner` checks a complete first attempt of `testflight-internal.yml` in this repository after
failure or cancellation. If every failed upgrade lost its runner, it re-runs the failed jobs once. If GitHub did not
assign a Mac, the workflow selects the affected build or upgrade by job ID. A retry of failed jobs alone can leave
cancelled jobs untouched. For multiple affected builds it selects the StoreKit check. For multiple affected upgrade
jobs it selects the scope report so that the signed packages remain available. GitHub also runs dependent jobs.
Both retry paths stop if an upload, distribution or submission already ran. They also stop for conflicting runner
annotations, ambiguous job names, a test failure, a full disk, unknown evidence or a second attempt.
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
The separate Duo job selects its own runtime. The default command fails if no supported standard iPhone is available.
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

Hosted CI uses the Xcode installed on its runner image. A Duo run needs Xcode 27.1, an iOS 27 simulator runtime of
version 27.1 or newer that supports the iPhone Duo, and a Duo simulator. The newest such runtime is used, in its newest
build. A workflow change must select the installed toolchain and update the expected Xcode version together. The Xcode
version must equal the reviewed version; a different build of that version only warns, because the runner image replaces
builds without notice. Keep the merge queue and required checks unchanged.

References: [Preparing your app for iPhone Duo](https://developer.apple.com/documentation/technologyoverviews/preparing-your-app-for-iphone-duo),
[Device Hub interaction](https://developer.apple.com/documentation/xcode/interacting-with-your-app-in-device-hub),
and [XCUIDevice.orientation](https://developer.apple.com/documentation/xcuiautomation/xcuidevice/orientation).
