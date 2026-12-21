#!/usr/bin/env python3
"""Check whether GitHub failed to assign a runner to one merge queue worker.

Usage: ci_failure_kind.py --queue-worker <jobs.json> <worker name>
"""
import json
import os
import subprocess
import sys
from pathlib import Path

# python3 -I does not put the script directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_upgrade as upgrade  # noqa: E402


def queue_replacement(jobs, worker_name, run_id, head_sha, annotations_of):
    """Only a never-started job of this queue entry can request one replacement in the same run."""
    matches = [job for job in jobs if job.get("name") == worker_name]
    if len(matches) != 1:
        return False
    worker = matches[0]
    if not (upgrade.matches_attempt(worker, run_id, 1) and worker.get("head_sha") == head_sha
            and type(worker.get("id")) is int and isinstance(worker_name, str) and worker_name.strip()):
        return False
    try:
        return upgrade.unassigned_runner(worker, annotations_of(worker["id"]))
    except (upgrade.UpgradeError, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        return False


def report(message):
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(message + "\n\n")


def main():
    if len(sys.argv) != 4 or sys.argv[1] != "--queue-worker":
        sys.exit(__doc__)
    try:
        pages = json.loads(Path(sys.argv[2]).read_text())
        jobs = [job for page in pages for job in page["jobs"]]
        if not all(isinstance(job, dict) for job in jobs):
            raise TypeError("expected a list of pages that hold lists of job records")
        run_id = int(os.environ["GITHUB_RUN_ID"])
        allowed = (os.environ["GITHUB_RUN_ATTEMPT"] == "1" and os.environ["GITHUB_EVENT_NAME"] == "merge_group"
                   and upgrade.all_jobs_present(pages, jobs, run_id, 1)
                   and queue_replacement(jobs, sys.argv[3], run_id, os.environ["GITHUB_SHA"], upgrade.read_annotations))
        report(f"{sys.argv[3]}: " + ("No runner was assigned. Request one replacement." if allowed else
                                    "No proof of a missing runner. Do not retry."))
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"replace={str(allowed).lower()}\n")
    except (OSError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"The jobs of the run could not be read: {error!r}")


if __name__ == "__main__":
    main()
