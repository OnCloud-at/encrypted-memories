#!/usr/bin/env python3
"""Tell an infrastructure failure from a real failure for the failed jobs of a hosted workflow run.

Usage: ci_failure_kind.py --classify-jobs <jobs.json> <run attempt>

`jobs.json` holds the pages of `gh api --paginate --slurp .../actions/runs/<id>/attempts/<n>/jobs`. The script reads the
check-run annotations of every job that did not succeed (the `checks: read` scope), prints one line for each of them, and
writes `retry=true` or `retry=false` to GITHUB_OUTPUT. It never changes a result; a workflow decides what to do with it.

A failure is an infrastructure failure only when the annotations of the job say so:
  lost-runner   the hosted runner lost communication with the server
  job-timeout   the job ran into its `timeout-minutes`
  step-timeout  a step ran into its `timeout-minutes`
  disk-full     the runner disk was full or nearly full (a capacity problem; never retried)
A job that only reports the result of another job (the nightly default-simulator job, #1773) names that job in a
failure annotation (FOLLOWS_PATTERN). It `follows` the named job when that job failed too, and it never decides the
retry; when the named job did not fail, it is `real`.
A failed job of the self-hosted runner (label SELF_HOSTED_LABEL) is `self-hosted`, also when a test failed: that runner
shares a Mac with other work, so its result alone never decides. The re-run uses hosted runners
(self_hosted_runner.py), and a failure that repeats there fails the run. A job that a person cancelled stays `cancelled`.
Every other failed job is `real` (a step failed without such an annotation), `cancelled` (nobody timed it out) or
`unknown` (the annotations cannot be read). A re-run is safe only when every failed job is one of the first three kinds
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
import release_upgrade as upgrade  # noqa: E402  (the annotation texts and the annotation read of the release gate)

JOB_TIMEOUT_TEXT = "has exceeded the maximum execution time"
STEP_TIMEOUT_PATTERN = re.compile(r"The action '.*' has timed out after \d+ minutes?")
FOLLOWS_PATTERN = re.compile(r"This job reports the failed job '(.+)'\.")
FOLLOWS = "follows"
SELF_HOSTED = "self-hosted"
SELF_HOSTED_LABEL = "em-selfhosted-xl"
RETRIED = ("lost-runner", "job-timeout", "step-timeout", SELF_HOSTED)
FAILED_CONCLUSIONS = ("failure", "cancelled", "timed_out")
DESCRIPTION = {
    "lost-runner": "the hosted runner lost communication with the server",
    "job-timeout": "the job ran into its time limit",
    "step-timeout": "a step ran into its time limit",
    "disk-full": "the runner disk was full",
}


def annotation_kind(annotations):
    """The infrastructure kind that the annotations of a job name, `none` for a job without one, `unknown` when unreadable.

    The disk and lost-runner texts come from the release gate (`release_upgrade.annotation_kind`), so both read them alike."""
    base = upgrade.annotation_kind(annotations)
    if base != "unknown":
        return base
    if not isinstance(annotations, list) or not all(isinstance(note, dict) and isinstance(note.get("message"), str)
                                                    for note in annotations):
        return "unknown"
    failures = [note["message"] for note in annotations if note.get("annotation_level") == "failure"]
    if any(JOB_TIMEOUT_TEXT in message for message in failures):
        return "job-timeout"
    if any(STEP_TIMEOUT_PATTERN.search(message) for message in failures):
        return "step-timeout"
    followed = [found.group(1) for found in map(FOLLOWS_PATTERN.search, failures) if found]
    if len(followed) == 1:
        return f"{FOLLOWS}:{followed[0]}"
    return "none"


def ran_self_hosted(job):
    labels = job.get("labels")
    return isinstance(labels, list) and any(isinstance(label, str) and label.lower() == SELF_HOSTED_LABEL for label in labels)


def classify_job(job, annotations_of):
    """`real`, `cancelled`, `unknown`, `self-hosted` or one of the infrastructure kinds above, for a job that did not succeed."""
    job_id = job.get("id")
    if type(job_id) is not int:
        return "unknown"
    try:
        kind = annotation_kind(annotations_of(job_id))
    except (upgrade.UpgradeError, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        kind = "unknown"
    if kind == "none" and job.get("conclusion") == "cancelled":
        return "cancelled"
    if ran_self_hosted(job):
        return SELF_HOSTED
    if kind == "none":
        return "real"
    return kind


def classify_failed_jobs(jobs, annotations_of):
    """(name, kind) of every finished job that did not succeed. A job that still runs is not a failure.

    A job that reports another job's result is `follows` when that job is in the list, and `real` otherwise."""
    failed = [(job.get("name"), classify_job(job, annotations_of)) for job in jobs
              if job.get("status") == "completed" and job.get("conclusion") in FAILED_CONCLUSIONS]
    names = {name for name, kind in failed if not kind.startswith(FOLLOWS + ":")}
    return [(name, (FOLLOWS if kind.split(":", 1)[1] in names else "real") if kind.startswith(FOLLOWS + ":") else kind)
            for name, kind in failed]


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


def report_classification(jobs, run_attempt, annotations_of):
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
            report(f"Real failure: {name}: a step failed, and no annotation names the infrastructure.")
        else:
            report(f"Unknown: {name}: the annotations of the job cannot be read.")
    retry, reason = retry_decision(failed, run_attempt)
    report(reason + (" A re-run of the run is safe." if retry else ""))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"retry={str(retry).lower()}\n")


def main():
    if len(sys.argv) != 4 or sys.argv[1] != "--classify-jobs":
        sys.exit(__doc__)
    try:
        pages = json.loads(Path(sys.argv[2]).read_text())
        jobs = [job for page in pages for job in page["jobs"]]
        if not all(isinstance(job, dict) for job in jobs):
            raise TypeError("expected a list of pages that hold lists of job records")
        attempt = int(sys.argv[3])
    except (OSError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"The jobs of the run could not be read: {error!r}")
    report_classification(jobs, attempt, upgrade.read_annotations)


if __name__ == "__main__":
    main()
