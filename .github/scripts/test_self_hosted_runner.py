import contextlib
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import self_hosted_runner as script

KEYS = "default-simulator,iphone-duo"
SELF_JOB = "Nightly iOS UI tests (default simulator) on the self-hosted runner"
WATCH_JOB = "Wait for the self-hosted runner (default simulator)"


def runner(status="online", busy=False, labels=("self-hosted", "macOS", "ARM64", "em-selfhosted-xl")):
    return {"name": "em-selfhosted-xl-1", "status": status, "busy": busy, "labels": [{"name": name} for name in labels]}


class FakeGitHub:
    """Answers GET paths from a table; a missing path is a failed read."""

    answers = {}

    def __init__(self, repository, token, api=None):
        self.token = token

    def get(self, path):
        answer = FakeGitHub.answers.get((self.token, path.split("?")[0]))
        if answer is None:
            raise script.ReadError(f"GET {path} failed: HTTP 500")
        return answer() if callable(answer) else answer


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class Harness(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.output = os.path.join(self.dir.name, "output")
        self.summary = os.path.join(self.dir.name, "summary")
        self.env = {
            "GITHUB_REPOSITORY": "owner/repo", "GITHUB_TOKEN": "job", "GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_OUTPUT": self.output, "GITHUB_STEP_SUMMARY": self.summary,
        }
        patcher = mock.patch.object(script, "GitHub", FakeGitHub)
        patcher.start()
        self.addCleanup(patcher.stop)
        FakeGitHub.answers = {}

    def run_main(self, argv, **kwargs):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            if kwargs:
                parser_args = script.argparse.Namespace(**kwargs["args"])
                return kwargs["handler"](parser_args, self.env, clock=kwargs["clock"], sleep=kwargs["clock"].sleep)
            return script.main(argv, self.env)

    def outputs(self):
        with open(self.output, encoding="utf-8") as handle:
            return dict(line.strip().split("=", 1) for line in handle if line.strip())


class SelectTests(Harness):
    def admin(self, runners):
        self.env["RUNNER_SELECT_TOKEN"] = "admin"
        FakeGitHub.answers[("admin", "actions/runners")] = {"runners": runners}

    def other_runs(self, jobs):
        FakeGitHub.answers[("job", "actions/runs")] = lambda: {"workflow_runs": [{"id": 9, "run_attempt": 1}, {"id": 7, "run_attempt": 1}]}
        FakeGitHub.answers[("job", "actions/runs/9/attempts/1/jobs")] = {"jobs": jobs}

    def test_a_free_runner_takes_only_the_first_job(self):
        self.admin([runner()])
        self.other_runs([])
        self.assertEqual(0, self.run_main(["select", "--keys", KEYS]))
        self.assertEqual({"default-simulator": "self-hosted", "iphone-duo": "hosted"}, self.outputs())

    def test_every_job_runs_hosted_when_the_runner_is_busy_offline_or_unlabelled(self):
        for runners in ([runner(busy=True)], [runner(status="offline")], [runner(labels=("self-hosted",))], []):
            with self.subTest(runners=runners):
                os.path.exists(self.output) and os.remove(self.output)
                self.admin(runners)
                self.other_runs([])
                self.run_main(["select", "--keys", KEYS])
                self.assertEqual({"default-simulator": "hosted", "iphone-duo": "hosted"}, self.outputs())

    def test_a_job_of_another_run_that_waits_for_the_label_keeps_this_run_hosted(self):
        self.admin([runner()])
        self.other_runs([{"name": "other", "status": "queued", "labels": ["self-hosted", "em-selfhosted-xl"]}])
        self.run_main(["select", "--keys", KEYS])
        self.assertEqual("hosted", self.outputs()["default-simulator"])

    def test_a_finished_job_of_another_run_does_not_hold_the_runner(self):
        self.admin([runner()])
        self.other_runs([{"name": "other", "status": "completed", "labels": ["em-selfhosted-xl"]}])
        self.run_main(["select", "--keys", KEYS])
        self.assertEqual("self-hosted", self.outputs()["default-simulator"])

    def test_a_missing_token_or_a_failed_read_runs_every_job_hosted(self):
        self.run_main(["select", "--keys", KEYS])
        self.assertEqual({"default-simulator": "hosted", "iphone-duo": "hosted"}, self.outputs())
        with open(self.summary, encoding="utf-8") as handle:
            self.assertIn("no runner token", handle.read())
        os.remove(self.output)
        self.env["RUNNER_SELECT_TOKEN"] = "admin"
        self.run_main(["select", "--keys", KEYS])
        self.assertEqual({"default-simulator": "hosted", "iphone-duo": "hosted"}, self.outputs())

    def test_a_re_run_runs_every_job_hosted_although_the_runner_is_free(self):
        self.admin([runner()])
        self.other_runs([])
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        self.run_main(["select", "--keys", KEYS])
        self.assertEqual({"default-simulator": "hosted", "iphone-duo": "hosted"}, self.outputs())
        with open(self.summary, encoding="utf-8") as handle:
            self.assertIn("attempt 2 is a re-run, and a re-run uses hosted runners", handle.read())


class ReportTests(Harness):
    HOSTED_JOB = "Nightly iOS UI tests (default simulator) on a hosted runner"

    def report(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = script.main(["report", "--title", "Nightly iOS UI tests (default simulator)", "--decision", "hosted",
                                "--self-hosted-job", SELF_JOB, "--hosted-job", self.HOSTED_JOB], self.env)
        self.assertEqual(0, code, "the report never fails")
        with open(self.summary, encoding="utf-8") as handle:
            return out.getvalue(), handle.read()

    def test_a_re_run_names_the_tests_that_failed_on_the_self_hosted_runner_before(self):
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        FakeGitHub.answers[("job", "actions/runs/7/attempts/2/jobs")] = {"jobs": [{"name": self.HOSTED_JOB, "runner_name": "GitHub Actions 5"}]}
        FakeGitHub.answers[("job", "actions/runs/7/attempts/1/jobs")] = {"jobs": [{"id": 41, "name": SELF_JOB, "conclusion": "failure"}]}
        FakeGitHub.answers[("job", "check-runs/41/annotations")] = [
            {"annotation_level": "failure", "message": "7 UI tests failed in default-simulator."},
            {"annotation_level": "failure", "message": "Failed UI tests in default-simulator: A/testOne(); B/testTwo()"}]
        printed, summary = self.report()
        line = ("Attempt 1 ran on the self-hosted runner and ended with failure. Failed UI tests: A/testOne(); B/testTwo(). "
                "This attempt ran on a hosted runner and decides the result.")
        self.assertIn(f"::warning title=The self-hosted attempt failed::{line}", printed)
        self.assertIn(line, summary)
        self.assertIn("hosted runner GitHub Actions 5", summary)

    def test_a_first_attempt_or_a_green_self_hosted_attempt_adds_no_warning_and_a_failed_read_says_so(self):
        FakeGitHub.answers[("job", "actions/runs/7/attempts/1/jobs")] = {"jobs": [{"id": 41, "name": SELF_JOB, "conclusion": "failure"}]}
        printed, _ = self.report()
        self.assertNotIn("::warning", printed)
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        FakeGitHub.answers[("job", "actions/runs/7/attempts/2/jobs")] = {"jobs": []}
        FakeGitHub.answers[("job", "actions/runs/7/attempts/1/jobs")] = {"jobs": [{"id": 41, "name": SELF_JOB, "conclusion": "skipped"}]}
        printed, _ = self.report()
        self.assertNotIn("::warning", printed)
        FakeGitHub.answers[("job", "actions/runs/7/attempts/1/jobs")] = {"jobs": [{"id": 41, "name": SELF_JOB, "conclusion": "failure"}]}
        printed, _ = self.report()
        self.assertIn("The self-hosted job of the attempt before could not be read", printed)


class WatchAndClaimTests(Harness):
    def jobs(self, *jobs):
        FakeGitHub.answers[("job", "actions/runs/7/attempts/1/jobs")] = {"jobs": list(jobs)}

    def watch(self, clock):
        return self.run_main(None, handler=script.command_watch, clock=clock, args={"job": SELF_JOB, "seconds": 120})

    def claim(self, clock):
        return self.run_main(None, handler=script.command_claim, clock=clock, args={"watch_job": WATCH_JOB, "seconds": 1800})

    def test_the_watch_decides_self_hosted_once_the_twin_started(self):
        clock = Clock()
        self.jobs({"name": SELF_JOB, "status": "in_progress"})
        self.watch(clock)
        self.assertEqual({"decision": "self-hosted"}, self.outputs())
        self.assertEqual(0, clock.now)

    def test_the_watch_hands_the_job_to_the_hosted_twin_after_two_minutes(self):
        clock = Clock()
        self.jobs({"name": SELF_JOB, "status": "queued"})
        self.watch(clock)
        self.assertEqual({"decision": "hosted"}, self.outputs())
        self.assertEqual(120, clock.now)

    def test_the_claim_follows_the_marker_step_of_the_finished_watch(self):
        for conclusion, proceed in (("success", "true"), ("skipped", "false")):
            with self.subTest(conclusion=conclusion):
                os.path.exists(self.output) and os.remove(self.output)
                self.jobs({"name": WATCH_JOB, "status": "completed", "steps": [{"name": script.MARKER_STEP, "conclusion": conclusion}]})
                self.assertEqual(0, self.claim(Clock()))
                self.assertEqual({"proceed": proceed}, self.outputs())

    def test_a_watch_that_failed_before_its_marker_hands_the_job_to_the_hosted_twin(self):
        self.jobs({"name": WATCH_JOB, "status": "completed", "conclusion": "failure", "steps": []})
        self.claim(Clock())
        self.assertEqual({"proceed": "false"}, self.outputs())

    def test_a_claim_whose_watch_never_finishes_fails_its_job(self):
        clock = Clock()
        self.jobs({"name": WATCH_JOB, "status": "in_progress", "steps": []})
        self.assertEqual(1, self.claim(clock))
        self.assertFalse(os.path.exists(self.output))


if __name__ == "__main__":
    unittest.main()
