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
    kinds.FOLLOWS: "Reports the result of a failed job in this list",
    kinds.SELF_HOSTED: "Self-hosted runner: the Mac also runs other work; a nightly re-run uses hosted runners",
    "cancelled": "Cancelled, and no time limit was reached",
    "real": "Real failure: a step failed, and no annotation names the infrastructure",
    "unknown": "Unknown: the annotations of the job cannot be read",
}
STEP_CONCLUSIONS = ("failure", "cancelled", "timed_out")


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
    return "No real failure found. Cancelled jobs, jobs of the self-hosted runner and jobs with unreadable annotations are listed below."


def summary(jobs, attempt, annotations_of, environ):
    failed = kinds.classify_failed_jobs(jobs, annotations_of)
    by_name = {job.get("name"): job for job in jobs}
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
