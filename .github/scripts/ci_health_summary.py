#!/usr/bin/env python3
"""Write the summary of a failed hosted run: which failed jobs are an infrastructure failure and which are real.

Usage: ci_health_summary.py <jobs.json> <run attempt>

`jobs.json` holds the pages of `gh api --paginate --slurp .../actions/runs/<id>/attempts/<n>/jobs`. The environment names
the run: WORKFLOW_NAME, RUN_ID and RUN_EVENT. The script classifies every job that did not succeed with the check-run
annotations (`ci_failure_kind.py`, the `checks: read` scope) and writes one table to GITHUB_STEP_SUMMARY. It changes no
result and starts nothing; the summary lives in the run of the workflow that calls it, never in the run that it describes.
"""
import json
import os
import sys
from pathlib import Path

# python3 -I does not put the script directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_failure_kind as kinds  # noqa: E402

CAUSE = {
    **{kind: f"Infrastructure: {text}" for kind, text in kinds.DESCRIPTION.items()},
    "unverified-job-timeout": "The job ran into its time limit. Its test and build results are unverified.",
    "unverified-step-timeout": "A step ran into its time limit. Its test and build results are unverified.",
    kinds.FOLLOWS: "Reports the result of a failed job in this list",
    kinds.SELF_HOSTED: "Self-hosted runner: the Mac also runs other work; a nightly re-run uses hosted runners",
    "cancelled": "Cancelled, and no time limit was reached",
    "real": "Real failure: the infrastructure alone does not explain the failure",
    "unknown": "Unknown: missing or inconsistent job data",
}
STEP_CONCLUSIONS = ("failure", "cancelled", "timed_out")
PACKAGE = "Package verification and style"
IOS = "iOS verification"
MACOS = "macOS verification"
QUEUE_REPORTS = {
    "Swift style": ("Require Swift style", [PACKAGE]),
    "Swift package tests": ("Require all package and SDK tests", [PACKAGE, MACOS]),
    "Shared architecture": ("Require contracts and both platform builds", [PACKAGE, IOS, MACOS]),
    "iOS app tests": ("Require hosted tests", [IOS]),
    "iOS app shell": ("Require iOS app shell", [IOS]),
    "macOS app shell": ("Require macOS app shell and upgrade probe tests", [MACOS]),
}


def cell(text):
    """One table cell: a line without a pipe or a line break."""
    return " ".join(str(text).split()).replace("|", "\\|")


def failed_step(job):
    """The name of the first step that did not succeed, or `-` when the record lists none."""
    steps = job.get("steps")
    for step in steps if isinstance(steps, list) else []:
        if isinstance(step, dict) and step.get("conclusion") in STEP_CONCLUSIONS:
            return step.get("name") or "-"
    return "-"


def verdict(failed):
    """One sentence for the whole run, from the (name, kind) list of `classify_failed_jobs`."""
    if not failed:
        return "No job of this attempt failed."
    real = [name for name, kind in failed if kind == "real"]
    if real:
        return f"Real failure in {len(real)} of {len(failed)} failed jobs: a defect needs a fix, a re-run does not help."
    own = [kind for _, kind in failed if kind != kinds.FOLLOWS]
    if own and all(kind in kinds.DESCRIPTION for kind in own):
        return "Infrastructure only: no test or build failed. The hosted runner or a time limit ended the job."
    return "No real failure found. See cancellations, self-hosted jobs and incomplete job data below."


def queue_report(job, by_name, unsuccessful):
    """A result check can fail because its input is missing. This changes the report only, never the retry."""
    if job.get("name") not in QUEUE_REPORTS or job.get("conclusion") != "failure":
        return False
    step_name, workers = QUEUE_REPORTS[job["name"]]
    steps = job.get("steps")
    if not isinstance(steps, list) or not all(isinstance(s, dict) for s in steps):
        return False
    errors = [(s.get("name"), s.get("conclusion")) for s in steps if s.get("conclusion") in STEP_CONCLUSIONS]
    if errors != [(step_name, "failure")]:
        return False
    return any(worker in unsuccessful and by_name.get(f"Replacement for {worker}", {}).get("conclusion") != "success"
               for worker in workers)


def summary(jobs, attempt, annotations_of, environ):
    failed = kinds.classify_failed_jobs(jobs, annotations_of, report_unverified_timeout=True)
    by_name = {job.get("name"): job for job in jobs}
    if (environ.get("RUN_EVENT") == "merge_group" and environ.get("WORKFLOW_NAME") == "Pull request verification"
            and len(by_name) == len(jobs)):
        unsuccessful = {name for name, _ in failed}
        failed = [(name, kinds.FOLLOWS if kind == "real" and queue_report(by_name[name], by_name, unsuccessful) else kind)
                  for name, kind in failed]
    lines = [f"### {cell(environ.get('WORKFLOW_NAME', 'Workflow'))}: run {cell(environ.get('RUN_ID', '?'))}, "
             f"attempt {attempt}, {cell(environ.get('RUN_EVENT', '?'))}", "", verdict(failed), ""]
    if failed:
        lines += ["| Job | Cause | Failed step |", "|---|---|---|"]
        lines += [f"| {cell(name)} | {cell(CAUSE[kind])} | {cell(failed_step(by_name.get(name, {})))} |" for name, kind in failed]
    return "\n".join(lines) + "\n"


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    try:
        pages = json.loads(Path(sys.argv[1]).read_text())
        jobs = [job for page in pages for job in page["jobs"]]
        if not all(isinstance(job, dict) for job in jobs):
            raise TypeError("expected a list of pages that hold lists of job records")
        attempt = int(sys.argv[2])
    except (OSError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"The jobs of the run could not be read: {error!r}")
    text = summary(jobs, attempt, kinds.upgrade.read_annotations, os.environ)
    print(text, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            output.write(text + "\n")


if __name__ == "__main__":
    main()
