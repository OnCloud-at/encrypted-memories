#!/usr/bin/env python3
"""Tell an infrastructure failure from a real failure for the failed jobs of a hosted workflow run.

Usage: ci_failure_kind.py --classify-jobs <jobs.json> <run attempt>
       ci_failure_kind.py --queue-worker <jobs.json> <worker name>

`jobs.json` holds the pages of `gh api --paginate --slurp .../actions/runs/<id>/attempts/<n>/jobs`. The script reads the
check-run annotations of every job that did not succeed (the `checks: read` scope), prints one line for each of them, and
writes `retry=true` or `retry=false` to GITHUB_OUTPUT. It never changes a result; a workflow decides what to do with it.

A failure is an infrastructure failure only when the annotations of the job say so:
  lost-runner   the hosted runner lost communication with the server
  unassigned-runner   GitHub could not assign a hosted runner and no step started
  job-timeout   the job ran into its `timeout-minutes`
  step-timeout  a step ran into its `timeout-minutes`
  disk-full     the runner disk was full or nearly full (a capacity problem; never retried)
A job that only reports the result of another job (the nightly default-simulator job, #1773) names that job in a
failure annotation (FOLLOWS_PATTERN). It `follows` the named job when that job failed too, and it never decides the
retry; when the named job did not fail, it is `real`.
A failed job of the self-hosted runner (label SELF_HOSTED_LABEL) is `self-hosted`, also when a test failed: that runner
shares a Mac with other work, so its result alone never decides. The re-run uses hosted runners
(self_hosted_runner.py), and a failure that repeats there fails the run. A full disk of that runner stays `disk-full`
and is never retried. A job that a person cancelled stays `cancelled`.
Every other failed job is `real` (a step failed without such an annotation), `cancelled` (nobody timed it out) or
`unknown` (the job data is missing or inconsistent). A re-run is safe only when every failed job is in RETRIED
and the run is at attempt 1: a failure that repeats in attempt 2 is never classified again, so it fails the run.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

# python3 -I does not put the script directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import nightly_ui_evidence as evidence  # noqa: E402  (the causes of a missing result bundle)
import release_upgrade as upgrade  # noqa: E402  (the annotation texts and the annotation read of the release gate)

JOB_TIMEOUT_PATTERN = re.compile(r"The job has exceeded the maximum execution time of (?:\d+h)?(?:\d+m)?\d+s\.?")
STEP_TIMEOUT_PATTERN = re.compile(r"The action '(.+)' has timed out after \d+ minutes?\.?")
FOLLOWS_PATTERN = re.compile(r"This job reports the failed job '(.+)'\.")
CANCELED_TEXT = "The operation was canceled."
EXIT_ONE_TEXT = "Process completed with exit code 1."
# A step timeout kills the tests before they write a result bundle. Two later steps of the nightly UI jobs then fail
# for that reason alone (a recorded job: fixtures/ci_step_timeout_annotations.json): the step that writes the evidence, with the cause of the missing
# bundle, and the step that retains the evidence file, which does not exist. A step that fails with any other
# annotation is still a real failure.
EVIDENCE_STEP = "Write the UI test evidence"
RETAIN_STEP = "Retain the UI test evidence"
NIGHTLY_JOBS = {
    "Nightly iOS UI tests (default simulator) on a hosted runner": ("default-simulator", "Run all UI tests without building"),
    "Nightly iOS UI tests (iPhone Duo)": ("iphone-duo", "Run all UI tests without building on the iPhone Duo"),
}
PRE_TEST_STEPS = frozenset({
    "Run ./.github/actions/prepare-apple-build", "Prepare Apple build", "Find the iPhone Duo runtime and create the simulator",
    "Start the simulator", "Build the app and both simulator test bundles once",
})


def step_state(step):
    return step.get("status"), step.get("conclusion")


PASSED_STEP = ("completed", "success")
UNSTARTED_STEPS = {("pending", None), ("completed", "skipped")}

NO_EVIDENCE_PATTERN = re.compile(
    rf"(?:{re.escape(evidence.NO_BUNDLE)}|{re.escape(evidence.UNREADABLE_BUNDLE)}) "
    rf"{re.escape(evidence.NO_EVIDENCE)} (?:{'|'.join(map(re.escape, evidence.JOBS))})\.")
NO_FILE_PATTERN = re.compile(r"No files were found with the provided path: \S*/ui-evidence/ui-evidence\.json\. No artifacts will be uploaded\.")
FOLLOWS = "follows"
SELF_HOSTED = "self-hosted"
SELF_HOSTED_LABEL = "em-selfhosted-xl"
RETRIED = ("lost-runner", "unassigned-runner", "job-timeout", "step-timeout", SELF_HOSTED)
FAILED_CONCLUSIONS = ("failure", "cancelled", "timed_out")
DESCRIPTION = {
    "lost-runner": "the hosted runner lost communication with the server",
    "unassigned-runner": "GitHub could not assign a hosted runner; no step started",
    "job-timeout": "the job ran into its time limit",
    "step-timeout": "a step ran into its time limit",
    "disk-full": "the runner disk was full",
}


def timeout_consequences(failures):
    """The steps of a nightly UI job that fail only because a step timeout left no result bundle, and the annotations
    that they add: the cause of each step once, and one exit code for the evidence step."""
    steps, notes = set(), []
    for step, pattern in ((EVIDENCE_STEP, NO_EVIDENCE_PATTERN), (RETAIN_STEP, NO_FILE_PATTERN)):
        found = next((message for message in failures if pattern.fullmatch(message)), None)
        if found:
            steps.add(step)
            notes.append(found)
    if EVIDENCE_STEP in steps and EXIT_ONE_TEXT in failures:
        notes.append(EXIT_ONE_TEXT)
    return steps, notes


def without_timeout_consequences(failures):
    steps, notes = timeout_consequences(failures)
    remaining = list(failures)
    for note in notes:
        remaining.remove(note)
    return remaining


def annotation_kind(annotations):
    """The infrastructure kind that the annotations of a job name, `none` for a job without one, `unknown` when unreadable.

    The disk and lost-runner texts come from the release gate (`release_upgrade.annotation_kind`), so both read them alike."""
    base = upgrade.annotation_kind(annotations)
    if base != "unknown":
        return base
    if not isinstance(annotations, list) or not all(isinstance(note, dict) and isinstance(note.get("message"), str)
                                                    for note in annotations):
        return "unknown"
    if any(note.get("annotation_level") not in ("failure", "notice", "warning") for note in annotations):
        return "unknown"
    failures = [note["message"] for note in annotations if note["annotation_level"] == "failure"]
    # GitHub reports the cancellation after a timeout and the exit code of a reporting job.
    # An additional test or build failure must still decide the run.
    timeouts = [message for message in failures if message != CANCELED_TEXT]
    if len(timeouts) > 1 and any(STEP_TIMEOUT_PATTERN.fullmatch(message) for message in timeouts):
        timeouts = without_timeout_consequences(timeouts)
    if len(timeouts) == 1:
        if JOB_TIMEOUT_PATTERN.fullmatch(timeouts[0]):
            return "job-timeout"
        if STEP_TIMEOUT_PATTERN.fullmatch(timeouts[0]):
            return "step-timeout"
    reports = [message for message in failures if message != "Process completed with exit code 1."]
    if len(reports) == 1 and (found := FOLLOWS_PATTERN.fullmatch(reports[0])):
        return f"{FOLLOWS}:{found.group(1)}"
    return "none"


def ran_self_hosted(job):
    labels = job.get("labels")
    return isinstance(labels, list) and any(isinstance(label, str) and label.lower() == SELF_HOSTED_LABEL for label in labels)


def classify_job(job, annotations_of, *, report_unverified_timeout=False):
    """`real`, `cancelled`, `unknown`, `self-hosted` or one of the infrastructure kinds above, for a job that did not succeed."""
    job_id = job.get("id")
    if type(job_id) is not int or not isinstance(job.get("name"), str) or not job["name"].strip():
        return "unknown"
    try:
        notes = annotations_of(job_id)
        kind = annotation_kind(notes)
        if isinstance(notes, list) and any(isinstance(note, dict) and note.get("message") == upgrade.NOT_ACQUIRED
                                           for note in notes):
            if upgrade.unassigned_runner(job, notes):
                return "unassigned-runner"
            # Conflicting annotations cannot turn an unproven assignment into a retry for another reason.
            return "disk-full" if kind == "disk-full" else "unknown"
    except (upgrade.UpgradeError, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        kind = "unknown"
    if job.get("conclusion") == "cancelled" and kind in ("none", "unknown"):
        return "cancelled" if kind == "none" else "unknown"
    # A full disk is a capacity problem and is never retried, also on the self-hosted runner.
    if ran_self_hosted(job) and kind != "disk-full":
        return SELF_HOSTED
    if kind in ("job-timeout", "step-timeout"):
        authorization = classify_timeout(job, kind, notes)
        if report_unverified_timeout and authorization == "unknown":
            return f"unverified-{kind}"
        return authorization
    if kind == "lost-runner":
        problem = upgrade.step_problem(job.get("steps"))
        if problem:
            return "real" if problem == "step-failed" else "unknown"
    if kind == "none":
        return "real"
    return kind


def classify_timeout(job, kind, notes):
    steps = job.get("steps")
    if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
        return "unknown"
    names = [step.get("name") for step in steps]
    failures = [note["message"] for note in notes if note["annotation_level"] == "failure"]
    consequences, messages = timeout_consequences(failures) if kind == "step-timeout" else (set(), [])
    action = next((match[1] for message in failures if (match := STEP_TIMEOUT_PATTERN.fullmatch(message))), None)
    ignored = consequences | ({action} if action is not None else set())
    remaining = [step for step in steps if step.get("name") not in ignored]
    if upgrade.step_problem(remaining) == "step-failed":
        return "real"
    simulator, test_step = NIGHTLY_JOBS.get(job.get("name"), (None, None))
    if (simulator is None or not all(isinstance(name, str) and name and name == name.strip() for name in names)
            or any(names.count(name) != 1 for name in (test_step, EVIDENCE_STEP, RETAIN_STEP))):
        return "real" if consequences else "unknown"
    test_at, write_at, retain_at = map(names.index, (test_step, EVIDENCE_STEP, RETAIN_STEP))
    if any(step_state(step) == ("completed", "cancelled")
           and step["name"].startswith("Run all UI tests without building") for step in remaining):
        return "real"
    if not test_at < write_at < retain_at or upgrade.step_problem(remaining):
        return "real" if consequences else "unknown"
    test, written, retained = (step_state(steps[index]) for index in (test_at, write_at, retain_at))
    running = [index for index, step in enumerate(steps) if step_state(step) == ("in_progress", None)]
    if kind == "job-timeout":
        if (not running or running == [retain_at]) and test == PASSED_STEP and written == PASSED_STEP and retained in (
                PASSED_STEP, ("pending", None), ("in_progress", None), ("completed", "cancelled")):
            return kind
        if (len(running) == 1 and running[0] < test_at and names[running[0]] in PRE_TEST_STEPS
                and all(state in UNSTARTED_STEPS for state in (test, written, retained))):
            return kind
        return "real"
    if running or names.count(action) != 1:
        return "unknown"
    timeout_at = names.index(action)
    timed_out = steps[timeout_at]
    if timed_out.get("status") != "completed" or timed_out.get("conclusion") not in FAILED_CONCLUSIONS:
        return "unknown"
    if action in PRE_TEST_STEPS and timeout_at < test_at and test in UNSTARTED_STEPS:
        if consequences:
            if (consequences == {EVIDENCE_STEP, RETAIN_STEP} and written == retained == ("completed", "failure")
                    and any(NO_EVIDENCE_PATTERN.fullmatch(message) and message.endswith(f" {simulator}.")
                            for message in messages)):
                return kind
        elif written in UNSTARTED_STEPS and retained in UNSTARTED_STEPS:
            return kind
    elif timeout_at == test_at and written == retained == PASSED_STEP and not consequences:
        return kind
    elif timeout_at > retain_at and test == written == retained == PASSED_STEP and not consequences:
        return kind
    return "real"


def classify_failed_jobs(jobs, annotations_of, *, report_unverified_timeout=False):
    """(name, kind) of every finished job that did not succeed. A job that still runs is not a failure.

    A job that reports another job's result is `follows` when that job is in the list, and `real` otherwise."""
    failed = [(job.get("name"), classify_job(job, annotations_of, report_unverified_timeout=report_unverified_timeout))
              for job in jobs
              if job.get("status") == "completed" and job.get("conclusion") in FAILED_CONCLUSIONS]
    names = {name for name, kind in failed if not kind.startswith(FOLLOWS + ":")}
    return [(name, (FOLLOWS if kind.split(":", 1)[1] in names else "real") if kind.startswith(FOLLOWS + ":") else kind)
            for name, kind in failed]


def queue_replacement(jobs, worker_name, run_id, head_sha, annotations_of):
    """Only a never-started job of this queue entry can request one replacement in the same run."""
    matches = [job for job in jobs if job.get("name") == worker_name]
    if len(matches) != 1:
        return False
    worker = matches[0]
    return (upgrade.matches_attempt(worker, run_id, 1) and worker.get("head_sha") == head_sha
            and classify_job(worker, annotations_of) == "unassigned-runner")


def retry_decision(failed, run_attempt):
    """Whether a re-run is safe, and the reason. `failed` is the list that `classify_failed_jobs` returns."""
    if run_attempt != 1:
        return False, f"The run is at attempt {run_attempt}; an infrastructure failure is retried once only."
    if not [kind for _, kind in failed if kind != FOLLOWS]:
        return False, "There is no failed job in this attempt."
    blocking = [f"{name}: {kind}" for name, kind in failed if kind not in RETRIED and kind != FOLLOWS]
    if blocking:
        return False, "Not retried: " + "; ".join(blocking) + "."
    if any(kind == SELF_HOSTED for _, kind in failed):
        return True, "Every failed job is an infrastructure failure or ran on the self-hosted runner; the re-run uses hosted runners."
    return True, "Every failed job is an infrastructure failure that a re-run can clear."


def report(message):
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(message + "\n\n")


def report_classification(jobs, run_attempt, annotations_of, *, complete=True):
    failed = classify_failed_jobs(jobs, annotations_of)
    for name, kind in failed:
        if kind in DESCRIPTION:
            report(f"Infrastructure: {name}: {DESCRIPTION[kind]}.")
        elif kind == SELF_HOSTED:
            report(f"Self-hosted: {name} failed on the self-hosted runner, which shares a Mac with other work.")
        elif kind == FOLLOWS:
            report(f"Follows: {name} reports the result of a failed job above.")
        elif kind == "cancelled":
            report(f"Cancelled: {name} was cancelled, and no time limit was reached.")
        elif kind == "real":
            report(f"Real failure: {name}: the infrastructure alone does not explain the failure.")
        else:
            report(f"Unknown: {name}: missing or inconsistent job data.")
    retry, reason = retry_decision(failed, run_attempt)
    if retry and not complete:
        retry = False
        reason = "The jobs do not form a complete snapshot of this attempt. Do not retry."
    report(reason + (" A re-run of the run is safe." if retry else ""))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"retry={str(retry).lower()}\n")


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("--classify-jobs", "--queue-worker"):
        sys.exit(__doc__)
    try:
        pages = json.loads(Path(sys.argv[2]).read_text())
        jobs = [job for page in pages for job in page["jobs"]]
        if not all(isinstance(job, dict) for job in jobs):
            raise TypeError("expected a list of pages that hold lists of job records")
        if sys.argv[1] == "--queue-worker":
            run_id = int(os.environ["GITHUB_RUN_ID"])
            allowed = (os.environ["GITHUB_RUN_ATTEMPT"] == "1" and os.environ["GITHUB_EVENT_NAME"] == "merge_group"
                       and upgrade.all_jobs_present(pages, jobs, run_id, 1)
                       and queue_replacement(jobs, sys.argv[3], run_id, os.environ["GITHUB_SHA"], upgrade.read_annotations))
            report(f"{sys.argv[3]}: " + ("No runner was assigned. Request one replacement." if allowed else
                                        "No proof of a missing runner. Do not retry."))
            with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                output.write(f"replace={str(allowed).lower()}\n")
            return
        attempt = int(sys.argv[3])
        complete = "RUN_ID" not in os.environ or upgrade.complete_snapshot(pages, jobs, int(os.environ["RUN_ID"]), attempt)
    except (OSError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"The jobs of the run could not be read: {error!r}")
    report_classification(jobs, attempt, upgrade.read_annotations, complete=complete)


if __name__ == "__main__":
    main()
