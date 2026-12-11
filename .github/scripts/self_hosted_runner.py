#!/usr/bin/env python3
"""Route a macOS job to the repository's self-hosted runner when it is free, else to a hosted runner (#1773).

The repository has one self-hosted macOS runner with the label em-selfhosted-xl. A job prefers it; a job never waits
for it. Each routed job has two twins, one for each kind of runner, and a hosted Linux job decides which twin works:

- select (Linux, before the twins): the self-hosted twin gets the first job of KEYS only when a runner with the label
  is online and not busy, and no other active run of the repository has a queued or running job with the label. All
  other jobs, and every job after a failed or missing read, go to the hosted twin.
- watch (Linux, beside the self-hosted twin): the self-hosted twin must start within WATCH_SECONDS. The watch writes
  the one decision: SELF_HOSTED when the twin started, HOSTED otherwise. The hosted twin runs on HOSTED.
- claim (first step of the self-hosted twin): waits for the watch to finish and reads its decision from the marker
  step of the watch job. The twin works only on SELF_HOSTED; on HOSTED it ends at once. So the job runs once.
- report (Linux, the job with the original name): names the twin that worked and its runner in the job summary. In a
  re-run it also names the UI tests that failed on the self-hosted runner in the attempt before.

The self-hosted runner shares a Mac with other work, so its result never decides alone: a re-run (attempt 2 or later)
routes every job to hosted, and the retry workflow re-runs a run whose self-hosted job failed (ci_failure_kind.py).

The runner list needs repository administration; the job token cannot read it. RUNNER_SELECT_TOKEN is a fine-grained
token with Administration read for this repository only. Without it the select step routes every job to hosted.
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

SELF_HOSTED = "self-hosted"
HOSTED = "hosted"
LABEL = "em-selfhosted-xl"
# The self-hosted twin must start within two minutes; after that the hosted twin takes the job.
WATCH_SECONDS = 120
POLL_SECONDS = 5
# The watch job normally finishes two minutes after it starts; a claim that waits longer fails its job visibly.
CLAIM_SECONDS = 1800
MARKER_STEP = "The self-hosted runner took the job"
ACTIVE_JOB_STATES = ("queued", "in_progress", "waiting", "pending", "requested")
ATTEMPTS = 4
CALL_SECONDS = 30
# nightly_ui_evidence.py writes this annotation for a job with failed UI tests.
FAILED_TESTS_PATTERN = re.compile(r"Failed UI tests in [\w-]+: (.+)")
FAILED_CONCLUSIONS = ("failure", "timed_out", "cancelled")


class ReadError(Exception):
    pass


class GitHub:
    def __init__(self, repository, token, api="https://api.github.com"):
        self.repository = repository
        self.token = token
        self.api = api.rstrip("/")

    def get(self, path):
        url = f"{self.api}/repos/{self.repository}/{path}"
        request = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "X-GitHub-Api-Version": "2022-11-28",
        })
        last = None
        for attempt in range(ATTEMPTS):
            try:
                with urllib.request.urlopen(request, timeout=CALL_SECONDS) as answer:
                    return json.load(answer)
            except urllib.error.HTTPError as error:
                last = f"HTTP {error.code}"
                if error.code in (401, 403, 404):
                    break
            except (urllib.error.URLError, OSError, ValueError) as error:
                last = type(error).__name__
            if attempt + 1 < ATTEMPTS:
                time.sleep(2 ** attempt)
        raise ReadError(f"GET {path} failed: {last}")


def has_label(entry, label):
    names = [item.get("name") if isinstance(item, dict) else item for item in entry.get("labels") or []]
    return any(isinstance(name, str) and name.lower() == label.lower() for name in names)


def free_runner(runners, label=LABEL):
    """The name of an online, idle runner with the label, or None."""
    for runner in runners:
        if has_label(runner, label) and runner.get("status") == "online" and runner.get("busy") is False:
            return runner.get("name") or "unnamed"
    return None


def label_in_use(jobs, label=LABEL):
    """True when one of the jobs is queued or running for the label."""
    return any(has_label(job, label) and job.get("status") in ACTIVE_JOB_STATES for job in jobs)


def route(keys, runner_name, in_use):
    """The kind of runner for each key: at most the first key goes to the self-hosted runner."""
    choice = {key: HOSTED for key in keys}
    if keys and runner_name and not in_use:
        choice[keys[0]] = SELF_HOSTED
    return choice


def watch_decision(job, elapsed, limit=WATCH_SECONDS):
    """SELF_HOSTED once the twin started, HOSTED after the limit, None while waiting."""
    if job is not None and job.get("status") in ("in_progress", "completed"):
        return SELF_HOSTED
    if elapsed >= limit:
        return HOSTED
    return None


def claim_decision(watch_job, marker=MARKER_STEP):
    """True or False once the watch job finished, None while it runs."""
    if watch_job is None or watch_job.get("status") != "completed":
        return None
    for step in watch_job.get("steps") or []:
        if step.get("name") == marker:
            return step.get("conclusion") == "success"
    return False


def run_jobs(github, run_id, attempt):
    jobs = []
    page = 1
    while True:
        answer = github.get(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100&page={page}")
        batch = answer.get("jobs")
        if not isinstance(batch, list):
            raise ReadError("the jobs answer has no job list")
        jobs.extend(batch)
        if len(batch) < 100:
            return jobs
        page += 1


def active_label_jobs(github, own_run_id):
    """The jobs of every other queued or running run of the repository."""
    jobs = []
    for status in ("queued", "in_progress"):
        answer = github.get(f"actions/runs?status={status}&per_page=100")
        runs = answer.get("workflow_runs")
        if not isinstance(runs, list):
            raise ReadError("the runs answer has no run list")
        for run in runs:
            if str(run.get("id")) == str(own_run_id):
                continue
            jobs.extend(run_jobs(github, run["id"], run.get("run_attempt") or 1))
    return jobs


def find_job(jobs, name):
    found = [job for job in jobs if job.get("name") == name]
    return found[0] if len(found) == 1 else None


def write(path, text):
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(text)


def command_select(args, env):
    keys = [key for key in args.keys.split(",") if key]
    token = env.get("RUNNER_SELECT_TOKEN", "")
    attempt = env.get("GITHUB_RUN_ATTEMPT", "1")
    reason = ""
    runner_name = None
    in_use = False
    if attempt != "1":
        reason = f"attempt {attempt} is a re-run, and a re-run uses hosted runners"
    elif not token:
        reason = "no runner token"
    else:
        try:
            admin = GitHub(env["GITHUB_REPOSITORY"], token)
            runners = admin.get("actions/runners?per_page=100").get("runners")
            if not isinstance(runners, list):
                raise ReadError("the runner answer has no runner list")
            runner_name = free_runner(runners, args.label)
            if runner_name is None:
                reason = "the self-hosted runner is offline or busy"
            else:
                jobs = active_label_jobs(GitHub(env["GITHUB_REPOSITORY"], env["GITHUB_TOKEN"]), env["GITHUB_RUN_ID"])
                in_use = label_in_use(jobs, args.label)
                if in_use:
                    reason = "another run holds the self-hosted runner"
        except (ReadError, KeyError, TypeError) as error:
            runner_name = None
            reason = f"the runner state could not be read ({error})"
    choice = route(keys, runner_name, in_use)
    for key in keys:
        write(env.get("GITHUB_OUTPUT"), f"{key}={choice[key]}\n")
        print(f"{key}: {choice[key]}")
    summary = [f"### Runner selection", ""]
    for key in keys:
        summary.append(f"- {key}: {choice[key]}")
    if reason:
        summary.append(f"- every job runs hosted: {reason}")
    elif any(value == SELF_HOSTED for value in choice.values()):
        summary.append("- the self-hosted runner is free")
    write(env.get("GITHUB_STEP_SUMMARY"), "\n".join(summary) + "\n")
    return 0


def command_watch(args, env, clock=time.monotonic, sleep=time.sleep):
    github = GitHub(env["GITHUB_REPOSITORY"], env["GITHUB_TOKEN"])
    start = clock()
    decision = None
    while decision is None:
        try:
            job = find_job(run_jobs(github, env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"]), args.job)
        except ReadError as error:
            print(f"read failed: {error}")
            job = None
        decision = watch_decision(job, clock() - start, args.seconds)
        if decision is None:
            sleep(POLL_SECONDS)
    write(env.get("GITHUB_OUTPUT"), f"decision={decision}\n")
    print(f"decision: {decision}")
    return 0


def command_claim(args, env, clock=time.monotonic, sleep=time.sleep):
    github = GitHub(env["GITHUB_REPOSITORY"], env["GITHUB_TOKEN"])
    start = clock()
    while True:
        try:
            proceed = claim_decision(find_job(run_jobs(github, env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"]), args.watch_job))
        except ReadError as error:
            print(f"read failed: {error}")
            proceed = None
        if proceed is not None:
            break
        if clock() - start >= args.seconds:
            print(f"The watch job did not finish within {args.seconds} seconds.", file=sys.stderr)
            return 1
        sleep(POLL_SECONDS)
    write(env.get("GITHUB_OUTPUT"), f"proceed={'true' if proceed else 'false'}\n")
    print("this twin runs the job" if proceed else "the hosted twin runs the job; this twin ends")
    return 0


def earlier_self_hosted_failure(github, env, job_name):
    """A line about the self-hosted job of the attempt before this one when that job failed, else None."""
    attempt = int(env["GITHUB_RUN_ATTEMPT"])
    if attempt < 2:
        return None
    job = find_job(run_jobs(github, env["GITHUB_RUN_ID"], attempt - 1), job_name)
    if job is None or job.get("conclusion") not in FAILED_CONCLUSIONS:
        return None
    notes = github.get(f"check-runs/{job['id']}/annotations?per_page=100")
    if not isinstance(notes, list):
        raise ReadError("the annotations answer is no list")
    tests = [found.group(1) for note in notes if isinstance(note, dict)
             for found in [FAILED_TESTS_PATTERN.search(str(note.get("message", "")))] if found]
    failed = "; ".join(tests) if tests else "no failed UI test was recorded"
    return (f"Attempt {attempt - 1} ran on the self-hosted runner and ended with {job.get('conclusion')}. Failed UI tests: "
            f"{failed}. This attempt ran on a hosted runner and decides the result.")


def command_report(args, env):
    """Names the twin that worked and its runner. Diagnostics only: it never fails."""
    github = GitHub(env.get("GITHUB_REPOSITORY", ""), env.get("GITHUB_TOKEN", ""))
    try:
        earlier = earlier_self_hosted_failure(github, env, args.self_hosted_job)
    except (ReadError, KeyError, TypeError, ValueError) as error:
        earlier = f"The self-hosted job of the attempt before could not be read ({error})."
    if earlier:
        write(env.get("GITHUB_STEP_SUMMARY"), f"- {args.title}: {earlier}\n")
        print(f"::warning title=The self-hosted attempt failed::{earlier}")
    try:
        jobs = run_jobs(github, env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"])
    except (ReadError, KeyError) as error:
        write(env.get("GITHUB_STEP_SUMMARY"), f"- {args.title}: the runner could not be read ({error})\n")
        return 0
    kind = SELF_HOSTED if args.decision == SELF_HOSTED else HOSTED
    job = find_job(jobs, args.self_hosted_job if kind == SELF_HOSTED else args.hosted_job)
    runner = (job or {}).get("runner_name") or "unknown"
    write(env.get("GITHUB_STEP_SUMMARY"), f"- {args.title}: {kind} runner {runner}\n")
    print(f"{args.title}: {kind} runner {runner}")
    return 0


def main(argv=None, env=None):
    env = dict(os.environ if env is None else env)
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    select = commands.add_parser("select")
    select.add_argument("--keys", required=True, help="comma-separated job keys; the first one may run self-hosted")
    select.add_argument("--label", default=LABEL)
    watch = commands.add_parser("watch")
    watch.add_argument("--job", required=True, help="name of the self-hosted twin")
    watch.add_argument("--seconds", type=int, default=WATCH_SECONDS)
    claim = commands.add_parser("claim")
    claim.add_argument("--watch-job", required=True, help="name of the watch job")
    claim.add_argument("--seconds", type=int, default=CLAIM_SECONDS)
    report = commands.add_parser("report")
    report.add_argument("--title", required=True)
    report.add_argument("--decision", default="")
    report.add_argument("--self-hosted-job", required=True)
    report.add_argument("--hosted-job", required=True)
    args = parser.parse_args(argv)
    handler = {"select": command_select, "watch": command_watch, "claim": command_claim, "report": command_report}
    return handler[args.command](args, env)


if __name__ == "__main__":
    sys.exit(main())
