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
- Behavior of the framework or the operating system.
- What the type system already states, such as the cases of an enum or the default value of a property.
- Mocks and call counts. Check the result, not how often a fake ran.
- Implementation details, such as private names or the order of internal calls.
- Scale and measure tests. Do not use `measure` blocks, benchmarks, or loops over more than 1,000 items. Test one case for each decision.

Time in tests:

- Inject a clock, and advance a test clock in the test. Never wait on a real clock.
- Do not use `Task.sleep`, `Thread.sleep`, `sleep`, an expectation with a timeout, or a polling loop with a deadline.
- The element wait of an XCUITest (`waitForExistence`, `waitForNonExistence`) is the one exception. It is allowed in a directory whose name ends in `UITests`, such as `iOSUITests`, because a UI test drives another process and has no clock to inject.

The hygiene job checks these rules on the lines that a pull request adds to Swift test files. It does not check lines that exist already. It does not check a line that the change only moves, re-indents, or renames with its file. The check prints the file, the line, and the rule of each finding:

- `real-clock-sleep`, `wait-with-timeout`, `real-clock-elapsed`, `polling-deadline`: a wait or an elapsed-time check on a real clock.
- `measure-block`, `slow-test-name`: a `measure` block, or a test whose name starts with `measure`, `performance`, or `benchmark`.
- `pixel-or-ocr`: a pixel buffer comparison or text recognition.
- `large-loop`: a loop over more than 1,000 items. The check sees only a number that is written in the loop line, such as `0..<5000`. A reviewer applies the rule to a bound that a constant holds.

A deliberate exception is a comment that the pull request adds, on the same line or alone on the line above: `// test-rule-exception: <reason of at least 20 characters>`. The check prints each exception, and the reviewer judges it. A reason like "needed" does not pass.

The check also counts the test functions that the pull request adds and removes. A pull request that adds more than 25 tests needs the label `test-budget` and one sentence in the pull request text that explains why. A maintainer sets the label.

The job summaries of the package tests and the hosted iOS tests list the ten slowest tests. The sum of all test durations of each job has a baseline in `.github/test-duration-baseline.json`. A step reports a warning when the sum grows by more than 10 percent over the baseline. A maintainer sets a new baseline from the log of a green run:

```bash
python3 .github/scripts/report_test_durations.py <log> --label package --baseline .github/test-duration-baseline.json --update-baseline
```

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

A pull request that changes storage paths gets the label `storage` and one comment that lists the evidence:
mutation evidence with one row per safety guard, an independent review, and the full local gates above.
`PROTECTED_MODULES` in `.github/scripts/storage_path_policy.py` defines the storage paths once, and the workflow
`.github/workflows/storage-evidence.yml` sets the label. A test fails when a package module has no classification.
Decide for the new module whether it holds a store (database, journal, file store, keychain, deletion): add it to
`PROTECTED_MODULES` if it does, otherwise to `EXPECTED_UNCLASSIFIED_MODULES` in `.github/scripts/test_storage_path_policy.py`.
These two lists are the only places to change. No test pins the list of protected modules itself: it sits in
`.github/scripts`, which the classification treats as unclassified, so a person reviews every change that moves a
module out of it. When a change cannot be classified, the job summary of the workflow run
says `undetermined` and lists the unclassified paths. The label stays as it is, and a comment appears only when a storage
path is also present. A failed or malformed read of the GitHub API ends the job red and changes nothing.
The label and the comment only inform: they never block a merge and are not required checks.

A pull request runs repository hygiene and the Swift style check on Linux. The merge queue runs the package
tests, the iOS app tests and both platform builds before the merge. Changes only to `Wiki/**`, `site/**`,
the root `README.md` or `SECURITY.md` skip these macOS jobs when the queue uses ALLGREEN and no Swift file changed;
all other changes run them.
For every gate that you did not run locally, write "covered by the merge queue" in the pull request. The iOS UI
tests are the exception: the merge queue never runs them (issues #1134 and #1197). The jobs `iOS UI verification`
and `iOS UI tests` stay in the workflow and finish as skipped, which GitHub reports as success, so the required
checks stay satisfied.

The local UI gate: run `./scripts/verify-ios-app-tests.sh ui` before you submit the pull request, on the iPhone 17
simulator and on the iPhone Duo (see below), when the change touches `iOSApp`, `iOSWidget`, the `Shared` files that `project.yml` compiles into the app, `iOSUITests`, `VendorPatches`, a
workflow file, `project.yml`, a package manifest, the UI test tooling, a `Resources` bundle of a package, or a package
module that the iOS app or a UI module reaches. `is_ui_relevant` and `UI_RELEVANT_MODULES` in
`.github/scripts/queue_path_policy.py` define these paths once. To check a branch, fetch first and then run
`BASE_SHA="$(git merge-base origin/main HEAD)" HEAD_SHA=HEAD GITHUB_OUTPUT=/dev/null python3 .github/scripts/queue_path_policy.py`;
the merge base keeps newer changes of `main` out of the diff, so the result covers only your own changes.
The line `local UI gate applies` means that the gate applies. State the UI test run and its result in the pull request.

The hosted safety net is the nightly UI run on `main`, on the default simulator and on the iPhone
Duo (issue #1134). A release needs a green nightly run for its commit (issue #1166). The nightly run
is not a required check and never blocks a merge.

A pull request that changes `iOSApp`, `iOSWidget`, `iOSUITests`, `project.yml`, or the UI test scripts also runs the iOS UI tests
on the iPhone Duo simulator of a hosted runner. The job takes about 40 to 60 minutes and stops after 75 minutes. It is advice, not a gate:
it is not a required check, and its result never blocks the merge queue. A red Duo job still shows on the pull request.

`ENCRYPTED_MEMORIES_SKIP_SDK_TESTS=1 ./scripts/verify-tests.sh` skips the vendored SDK tests for a quick local run.
CI refuses this switch, and the gate before review runs without it.

`./scripts/verify-ios-app-tests.sh ui` runs the UI tests. They launch the app in the simulator on an offline test
account and tap through it. They need no Proton account and no network. Add a UI test when you add a user action.
The iOS app tests and UI tests need a Mac with Apple silicon: the Proton Drive SDK has no x86_64 iOS Simulator build.

Run the platform shell build when your change affects that app:

```bash
./scripts/verify-macos-app-shell.sh
./scripts/verify-ios-app-shell.sh
```

Use the shared build root documented in the README. Do not create build caches in the repository or `/private/tmp`.

## Automated PR review

The LLM review is advisory. You can merge if it fails, times out, or reports a serious finding,
provided the required checks and repository rules allow the merge.
Never make `Review changed code` a required check or make this workflow a required workflow.
The automation only updates a conversation comment. It never submits an approval or requests changes.
Code links point to the reviewed commit; they do not create unresolved review threads that can block merging.

- Green: no actionable findings in the reviewed changes.
- Yellow: actionable notices without a serious finding.
- Red: serious findings survived evidence verification; this remains advice.
- Grey: review unavailable or incomplete. Unreviewed patch lines, files without a textual patch, model-reported testing gaps, or evidence verification gaps remain. Partial findings also carry a coverage note.

The comment shows at most three findings. Expand the details for evidence and coverage limitations.

The review sends the cumulative pull request diff in bounded batches.
Each request, validation retry, and evidence verification stays at or below 100,000 UTF-8 bytes.
With 8,000 reserved output tokens, this stays below the 131,072-token window measured for Lumo Lite and Max.
A file stays whole when it fits into one request.
A larger file is split at hunk boundaries. A larger hunk is split at line boundaries with an exact `(continued)` hunk header.
Each batch also receives a list of all changed files and short summaries of earlier batches as cross-file context.
If the provider still rejects a batch as too large, the review splits that batch at most twice.
The comment counts text coverage per GitHub patch line, including files beyond the file limit.
For each file, it names the failed, rejected, timed-out, or unstarted batch that left lines unreviewed. It lists up to 40 of these gaps.
Files without a textual patch, such as images, appear in a separate list. The automation does not inspect image or binary content.
Model-reported testing gaps and evidence verification gaps appear in two more lists.
The workflow runs the reviewer from the default branch. A reviewer change takes effect only after it is merged.
A second model pass challenges candidate findings using the patch and redacted source windows
from the exact head and base commits. It checks the trigger, impact, counterevidence, and source quotation.
Missing tests, style preferences, and speculative risks do not justify a serious finding.
Model agreement and a matching quotation cannot prove correctness; human judgment remains necessary.

The review logs activity once per minute without logging response or reasoning text.
Reasoning and answer events count as model output. Transport heartbeats only show connection activity.
Without provider output, the client cannot distinguish silent computation from a stalled model.
It waits ten minutes by default before returning an unavailable review.
Set repository variable `LLM_REVIEW_IDLE_SECONDS` between `120` and `1800` to change this waiting limit.
All model passes and retries share a thirty-minute analysis budget.
The workflow reserves additional time for source reads and comment publication.
The issue-triage workflow keeps its existing shorter timeout policy.

Review coverage is bounded: 80 files, 8 review batches, and 12 review requests, including context splits.
A patch line longer than 24,000 characters is truncated and counts as a coverage gap.
Source reads accept text files up to 200,000 bytes and select windows around candidate lines.
Large inputs can reduce these windows. Omitted patches, unavailable source, and specific missing context produce coverage limitations.
Dismissed suspicions, low-confidence candidates, existing issues, and optional test improvements do not count as coverage gaps.
The model reports optional test improvements as review notes, so they do not change the review status.
Invalid evidence triggers regeneration. Repeated validation failure leaves the lines of that batch as a text coverage gap.
Logs report decision counts without candidate text. An uncertain decision must identify its missing context.
The reviewer does not execute PR code or search the entire repository for callers and tests.
The trusted default-branch script reads PR source as data, including for fork PRs.
Stale runs cannot replace comments for a newer PR snapshot.

Run `python3 .github/scripts/test_review_advisory.py` for evidence-policy and HTTP-stream tests.
Also run the existing review and issue-triage tests when changing their shared client.
Before claiming improved model accuracy, replay maintainer-adjudicated true findings and false positives
through the configured provider. Deterministic tests alone do not establish model accuracy.

The review can also check the architecture rules of this file and the Code section of `AGENTS.md`.
It reads them from the default branch. The repository variable `LLM_REVIEW_REPOSITORY_RULES` set to `1` turns this on.
A rule violation is never blocking.

Maintainers measure a reviewer change with the manual `Replay automated review` workflow.
It runs only from the default branch, because it uses the LLM key. A reviewer change therefore ships behind a switch first.
It reviews the recorded pull request snapshots in `.github/review-replay/cases.json` with and without the rules.
It posts nothing. Its report lists the findings that only one variant reports.
A variant that did not review everything cannot show that a finding is absent; the report marks it incomplete.
Record each verdict in the case file with path, line, severity, title, and `true_finding` or `false_positive`.

References: [GitHub required checks](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches),
[CodeRabbit context verification](https://www.coderabbit.ai/blog/context-engineering-ai-code-reviews).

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
release commit. A run for an older or a newer commit never counts. Any run of that commit that is still open refuses the
release, and the refusal names it, so an older green run cannot hide it. Of the completed runs the newest one decides,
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
A system dialog can cover the app.
Before each Settings click, the journey drags the Settings window by an uncovered title-bar point
until the control keeps 32 points from every foreign window, preferably with the whole window clear.
A covered library control fails the journey.
The pixel checks use a photo that no foreign window covers.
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
A typical cold run needs two app builds per platform; cached historical products remove one build per source.
Release metadata also keys the cache,
so distinct releases on one commit cannot reuse the wrong version or build number.

On the hosted runner one iOS case takes seven to eight minutes, so the iOS gate runs in as many jobs as the time model needs.
The prepare job builds the jobs from the one list of interruption points in `scripts/upgrade-test/run_journey.py`
(`--list-points`) and the selected sources (`.github/scripts/release_upgrade.py`). Each job tests every source with its
share of the points; together the jobs of each device and OS configuration cover every point once.
The plan includes iPhone on iOS 26 and 27, and the macOS 27 host. The gate does not cover iPad; the normal UI tests
cover iPad.
The gate does not cover macOS 26: no hosted macOS 26 image carries the Xcode that builds this project. The planner
rejects a macOS 26 configuration.
Each job plans no more than 165 of its 180 minutes, including its explicit provisioning reserve.
A job plans `provisioning + 12 x sources + case x sources x points` minutes, with 8.0 minutes per iOS case and 1.5 minutes per macOS case.
These coefficients are estimates from the job means of the releases v1.1.0-rc.1 and v1.1.0; the measured maxima are higher
(code comment in `release_upgrade.py`: up to 12.8 minutes of builds per source, 9.2 minutes for the slowest iOS point mean,
10.9 minutes for the slowest single case). The check at 165 minutes keeps a margin against the estimate only; a job that
concentrates slow points, or a slower runner, can use more of its 180-minute timeout.
A plan of more than 256 jobs, or a point that no job can hold, fails in the prepare job with its cost. A valid deliberate
override keeps the normal plan when it fits; when it does not fit, or has more than 256 jobs, the override uses one job per
configuration with every point. The override skips the journey steps; the jobs only acknowledge it. A new interruption point or a
new source needs no workflow edit.
Each UI run gets up to 600 seconds to start its first test case. The 180-second preparation budget starts
when the first test case starts, when the old app reaches its checkpoint on its own, or when the UI run ends, whichever comes first.
The 240-second verification budget starts with the first test case or the end of the run.
A slow UI runner start on a loaded runner therefore cannot use up either budget.
Each iOS configuration runs in at least two jobs (`MIN_IOS_JOBS`), but never more jobs than points.
`.github/scripts/release_upgrade_config.json` holds the capacity of each configuration: `provision_minutes`,
`available_gib`, `peak_gib`, `case_gib`, one basis for each number (`measured`, `measured on another runtime`, or
`estimated`), and the evidence. Each iOS configuration also states `newest_runtime`; exactly one sets it. That one is the
local default pin and the only job that must run on the newest runtime of its major version.
A job plans `provision_minutes` extra minutes and `peak_gib + case_gib x sources x points` GiB, and its free disk at
the start must reach `available_gib`. The prepare job adds jobs until both limits hold. With three sources and twelve
points the checked-in values plan 8 jobs, 958 estimated runner-minutes and a longest job of 136 minutes. iOS 26 needs
four jobs of three points, because 20 GiB plus 1.1 GiB per case would not fit 32 GiB.
Measured: iOS 26 provisioning (run 43908282083: export 181 s, import 55 s, 8.18 GiB of disk), free disk at the job start
(35 to 36.8 GiB), and the per-case disk of macOS (0.125 GiB, run 41098205915). Measured on another runtime: the per-case
disk of iOS 27 (0.52 to 0.91 GiB on the iOS 27.0 runtime of run 41098205915; the pin is iOS 27.2). Estimated: the reserve of
the iOS 27 and macOS jobs, the per-case disk of iOS 26, and every `peak_gib`. `peak_gib` rests on the three-source builds of
run 41098205915 (25.9 to 26.5 GiB free after the builds, from 35 to 36 GiB), and the iOS 26 value adds the runtime. The
planner reuses it for every source count, so a plan with more than three sources can underestimate the build footprint.
Each checked-in number adds a margin to its measurement. The 8.0 minutes per iOS case have not been measured on iOS 26 or
iOS 27.2.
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
The iOS 26 job exports the pinned build, checks its metadata, imports the one image and checks the registered runtime.
`xcodebuild -downloadPlatform -buildVersion` takes the OS version (26.5), not a build number. The metadata check compares the
exported build (23F77) afterwards, so the job fails when Apple serves another 26.5 build.
The job fails when its available disk is below the declared minimum, and the summary of a blocked release names the disk
and runtime step outcomes.
The first prerelease that runs this gate is its hosted rehearsal: no iOS 26 case and no iOS 27.2 case has run on a hosted
runner. A failed rehearsal blocks both uploads. The override from `main` stays the escape.
The gate pins iPhone on iOS 26.5 (build 23F77, exported and imported by the job) and on iOS 27.2 (build 24B8117), the newest
iOS 27 release runtime of the hosted image. The image also lists iOS 27.0, iOS 27.1 and a second iOS 27.2 entry with another
identifier (build 24B91016s). The selection compares the identifier exactly, so that entry is never selected. When a newer iOS 27
runtime appears on the image, the iOS 27 job fails before it creates a device. Update the pin deliberately in the configuration file.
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
The release matrix supplies an exact Simulator runtime identifier, version and build for each iOS configuration.
Without a supplied pin, a local journey uses `IOS_RUNTIME` in `run_journey.py`, the iOS 27 pin of the configuration file (iOS 27.2, build 24B8117).
A missing, ambiguous, unavailable, or different runtime fails before a device exists; the message names the expected and the installed build.
The pin names an accepted build set: the canonical build plus the recorded sibling builds Apple serves for the same OS version.
With the canonical build installed exactly once, the journey selects it; that selection holds even when accepted sibling
builds are installed beside it, including duplicate entries of one sibling build. Without a single canonical entry, two
entries of one sibling build, two entries of the canonical build, or entries of two different accepted sibling builds fail
as ambiguous before a device exists.
Any installed runtime entry that shares the pinned identifier but carries a build outside the accepted set fails the journey
before a device exists. `simctl create` follows the system runtime policy and cannot prove which build a created device boots,
so a device may never be created while such a sibling is installed.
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

For a local rehearsal, run these commands through the configured shared build queue:

```bash
bash scripts/test-release-upgrade.sh --target HEAD --release-tag "$CANDIDATE_RELEASE_TAG" --sources v1.0.5 --platform iOS --working-copy
bash scripts/test-release-upgrade.sh --target HEAD --release-tag "$CANDIDATE_RELEASE_TAG" --sources v1.0.5 --platform macOS --working-copy
```

Set `CANDIDATE_RELEASE_TAG` to an existing published app release. The local working-copy rehearsal
uses that release's metadata and reports its separate source identity; it is not a shipping artifact.
Without `--working-copy`, the source commit must match the published tag. Missing or mismatched
GitHub releases fail; no project fallback supplies metadata.
These commands create no release or tag and perform no Apple upload.
They use only an owned simulator and the macOS host. Never install them on a physical iPhone or iPad.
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
That is a capacity problem and never retried. Any other annotation, no annotation and an annotation that cannot be read
leave the cause unknown, and the job is not retried. A failed step, a timeout, a failed job outside the upgrade gate and a
job record with a missing field or an end before its start are never read as a lost runner. The summary also says whether
a re-run of the failed jobs is safe: only when the run is at attempt 1 and every failed job lost its runner.
The job changes no result and starts only when the upgrade result is `failure`.
When every failed job lost its runner, the workflow `Retry a lost upgrade runner` re-runs the failed jobs once. A run can be
re-run only after it has completed, so this is a separate workflow that starts when `Apple release` completes. It acts only
on a run of `testflight-internal.yml` in this repository that concluded `failure` at attempt 1. It never acts on a second
attempt, a full runner disk, an unknown cause, a failed step, a timeout or a failed job outside the upgrade gate. It has two
jobs. The first checks out only the default branch and classifies the failed jobs with the scopes `contents`, `actions` and
`checks`, all read. The second holds the scope `actions: write` and nothing else, checks out nothing and runs no repository
code: it asks again that the run is still at attempt 1 and then re-runs the failed jobs. The workflow never uses a field of the
triggering run inside a script; the scripts get only its id and its attempt as environment variables.
To deliberately override the gate, dispatch `Apple release` from `main` with an existing published
`release_tag`, the same value in `upgrade_override_tag`, and a nonempty `upgrade_override_reason`.
The summary records the override and its reason. Automatic release events cannot override the gate.

## iPhone Duo verification

Build with Xcode 27.1 or newer and install the iOS 27.1 simulator runtime before selecting iPhone Duo.
`project.yml` keeps the existing deployment targets. The selected Xcode supplies the SDK;
do not pin a versioned `SDKROOT` or a machine-specific Xcode path.

Select the full Xcode toolchain with `DEVELOPER_DIR`, then use the existing test scripts:

```bash
export IOS_TEST_DESTINATION="platform=iOS Simulator,name=iPhone Duo,OS=latest"
./scripts/verify-ios-app-tests.sh
./scripts/verify-ios-app-tests.sh ui
unset IOS_TEST_DESTINATION
```

The override is optional. Without it, the scripts keep selecting an installed iPhone simulator.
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

Hosted CI uses the Xcode installed on its runner image. A Duo run needs Xcode 27.1, the matching
simulator runtime, and a Duo simulator. A workflow change must select the installed toolchain and
update the expected Xcode version together. Keep the merge queue and required checks unchanged.

References: [Preparing your app for iPhone Duo](https://developer.apple.com/documentation/technologyoverviews/preparing-your-app-for-iphone-duo),
[Device Hub interaction](https://developer.apple.com/documentation/xcode/interacting-with-your-app-in-device-hub),
and [XCUIDevice.orientation](https://developer.apple.com/documentation/xcuiautomation/xcuidevice/orientation).
