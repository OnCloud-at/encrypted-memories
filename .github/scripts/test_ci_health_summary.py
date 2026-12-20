"""Tests for ci_health_summary.py: the summary of a failed run names the cause of each failed job."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ci_health_summary as health  # noqa: E402

# Real annotations of the nightly run 47259437052 (a Duo job at its time limit) and 46730083421 (16 failed UI tests).
RECORDED = json.loads((HERE / "fixtures" / "ci_annotations_nightly_runs_47259437052_46730083421.json").read_text())
LOST = [{"annotation_level": "failure", "message": "The hosted runner lost communication with the server. (synthetic)"}]
RUN = {"WORKFLOW_NAME": "Pull request verification", "RUN_ID": "42", "RUN_EVENT": "merge_group"}


def job(job_id, name, conclusion="failure", steps=()):
    return {"id": job_id, "name": name, "status": "completed", "conclusion": conclusion, "steps": list(steps)}


def step(name, conclusion):
    return {"name": name, "status": "completed", "conclusion": conclusion}


def reader(notes_by_id):
    def read(job_id):
        if job_id not in notes_by_id:
            raise OSError(f"the annotations of job {job_id} cannot be read")
        return notes_by_id[job_id]
    return read


class SummaryTests(unittest.TestCase):
    def test_queue_results_follow_only_the_matching_failed_worker_and_exact_reporting_step(self):
        worker = {**job(1, "iOS verification", "cancelled"), "runner_id": 0, "labels": ["xcode-27"]}
        gate = job(2, "iOS app tests", steps=[step("Require hosted tests", "failure")])
        notes = reader({1: [{"annotation_level": "failure", "message": health.kinds.upgrade.NOT_ACQUIRED}], 2: [], 3: []})
        for result in [gate, job(2, "Shared architecture", steps=[step("Require contracts and both platform builds", "failure")])]:
            text = health.summary([worker, result], 1, notes, RUN)
            self.assertIn("Infrastructure only", text)
            self.assertIn("Reports the result of a failed job", text)
        for jobs, env in [([worker, gate], dict(RUN, RUN_EVENT="pull_request")), ([gate], RUN),
                          ([worker, dict(gate, name="macOS app shell")], RUN),
                          ([worker, dict(gate, steps=[step("Set up job", "failure")])], RUN),
                          ([worker, dict(gate, steps=gate["steps"] + [step("Cleanup", "failure")])], RUN),
                          ([worker, gate, job(3, "Replacement for iOS verification", "success")], RUN)]:
            self.assertIn("Real failure in 1", health.summary(jobs, 1, notes, env))

    def test_package_gate_needs_both_the_debug_and_release_workers(self):
        gate = job(2, "Swift package tests", steps=[step("Require all package and SDK tests", "failure")])
        for name in ("Package verification and style", "macOS verification", "iOS verification"):
            with self.subTest(worker=name):
                worker = job(1, name)
                text = health.summary([worker, gate], 1, reader({1: LOST, 2: []}), RUN)
                self.assertEqual(name != "iOS verification", "Infrastructure only" in text)

    def test_a_job_that_lost_its_runner_is_infrastructure_only(self):
        text = health.summary([job(1, "iOS verification", steps=[step("Check out source", "success"), step("Run all hosted tests", "cancelled")])],
                              1, reader({1: LOST}), RUN)
        self.assertIn("### Pull request verification: run 42, attempt 1, merge_group", text)
        self.assertIn("Infrastructure only: no test or build failed.", text)
        self.assertIn("| iOS verification | Infrastructure: the hosted runner lost communication with the server | Run all hosted tests |", text)

    def test_failed_tests_are_a_real_failure_and_name_the_failed_step(self):
        text = health.summary([job(1, "Package verification", steps=[step("Build", "success"), step("Run all package tests", "failure"),
                                                                      step("Report", "skipped")])],
                              1, reader({1: RECORDED["real_failure_job_142938714006"]}), RUN)
        self.assertIn("Real failure in 1 of 1 failed jobs", text)
        self.assertIn("| Package verification | Real failure: the infrastructure alone does not explain the failure | Run all package tests |", text)

    def test_one_real_failure_next_to_a_time_limit_is_a_real_failure(self):
        name = "Nightly iOS UI tests (iPhone Duo)"
        steps = [step("Run all UI tests without building on the iPhone Duo", "success"),
                 step("Write the UI test evidence", "success"), step("Retain the UI test evidence", "success")]
        jobs = [job(1, name, "cancelled", steps), job(2, "Nightly (default)")]
        notes = {1: RECORDED["timeout_job_144794957942"], 2: RECORDED["real_failure_job_142938714006"]}
        text = health.summary(jobs, 1, reader(notes), RUN)
        self.assertIn("Real failure in 1 of 2 failed jobs", text)
        self.assertIn(f"| {name} | Infrastructure: the job ran into its time limit | - |", text)

    def test_a_cancelled_job_and_unreadable_annotations_are_no_real_failure(self):
        jobs = [job(1, "cancelled by a person", "cancelled"), job(2, "unreadable")]
        text = health.summary(jobs, 1, reader({1: [{"annotation_level": "failure", "message": "The operation was canceled."}]}), RUN)
        self.assertIn("No real failure found.", text)
        self.assertIn("| cancelled by a person | Cancelled, and no time limit was reached | - |", text)
        self.assertIn("| unreadable | Unknown: missing or inconsistent job data | - |", text)

    def test_a_time_limit_next_to_a_cancelled_job_is_not_called_infrastructure_only(self):
        jobs = [job(1, "Nightly (iPhone Duo)", "cancelled"), job(2, "cancelled by a person", "cancelled")]
        notes = {1: RECORDED["timeout_job_144794957942"], 2: [{"annotation_level": "failure", "message": "The operation was canceled."}]}
        text = health.summary(jobs, 1, reader(notes), RUN)
        self.assertNotIn("Infrastructure only", text)
        self.assertIn("No real failure found.", text)

    def test_a_job_that_reports_a_failed_job_does_not_change_the_verdict_of_that_job(self):
        twin = "Nightly (default) on a hosted runner"
        follows = [{"annotation_level": "failure", "message": f"This job reports the failed job '{twin}'."}]
        text = health.summary([job(1, twin), job(2, "Nightly (default)")], 1, reader({1: LOST, 2: follows}), RUN)
        self.assertIn("Infrastructure only", text)
        self.assertIn("| Nightly (default) | Reports the result of a failed job in this list | - |", text)

    def test_a_failed_job_of_the_self_hosted_runner_is_listed_as_such_and_is_no_real_failure(self):
        twin = {**job(1, "Nightly (default) on the self-hosted runner"), "labels": ["self-hosted", "em-selfhosted-xl"]}
        text = health.summary([twin], 1, reader({1: RECORDED["real_failure_job_142938714006"]}), RUN)
        self.assertIn("No real failure found.", text)
        self.assertIn("| Nightly (default) on the self-hosted runner | Self-hosted runner: the Mac also runs other work; "
                      "a nightly re-run uses hosted runners | - |", text)

    def test_a_run_without_failed_job_gets_a_sentence_and_no_table(self):
        text = health.summary([job(1, "fine", "success")], 2, reader({}), RUN)
        self.assertIn("No job of this attempt failed.", text)
        self.assertNotIn("| Job |", text)

    def test_a_name_with_a_pipe_or_a_line_break_stays_in_its_table_cell(self):
        text = health.summary([job(1, "a | b\nc", steps=[step("x | y", "failure")])], 1, reader({1: RECORDED["real_failure_job_142938714006"]}), RUN)
        row = [line for line in text.splitlines() if line.startswith("| a ")][0]
        self.assertEqual(3, row.replace("\\|", "").count("|") - 1, row)
        self.assertIn("a \\| b c", row)
        self.assertIn("x \\| y", row)


class CommandLineTests(unittest.TestCase):
    def run_script(self, pages, attempt):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jobs.json").write_text(json.dumps(pages))
            (root / "gh").write_text("#!/usr/bin/env bash\ncat \"$STUB_ANNOTATIONS\"\n")
            (root / "gh").chmod(0o755)
            (root / "notes.json").write_text(json.dumps([LOST]))
            env = {**os.environ, **RUN, "PATH": f"{root}:{os.environ['PATH']}", "STUB_ANNOTATIONS": str(root / "notes.json"),
                   "GITHUB_REPOSITORY": "owner/repository", "GITHUB_STEP_SUMMARY": str(root / "summary")}
            done = subprocess.run([sys.executable, "-I", str(HERE / "ci_health_summary.py"), str(root / "jobs.json"), str(attempt)],
                                  capture_output=True, text=True, env=env)
            written = (root / "summary").read_text() if (root / "summary").exists() else ""
            return done, written

    def test_the_summary_goes_to_the_step_summary_and_to_the_log(self):
        done, written = self.run_script([{"jobs": [job(1, "iOS verification")]}], 1)
        self.assertEqual(0, done.returncode, done.stderr)
        self.assertIn("Infrastructure only", written)
        self.assertIn("Infrastructure only", done.stdout)

    def test_unreadable_job_records_stop_with_a_message(self):
        done, written = self.run_script({"jobs": []}, 1)
        self.assertNotEqual(0, done.returncode)
        self.assertIn("could not be read", done.stderr)
        self.assertEqual("", written)


if __name__ == "__main__":
    unittest.main()
