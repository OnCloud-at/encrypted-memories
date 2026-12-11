"""Tests for ci_failure_kind.py: infrastructure failure or real failure, and when a re-run is safe."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ci_failure_kind as kinds  # noqa: E402

# Real annotations of the nightly run 47259437052 (a Duo job at its time limit) and 46730083421 (16 failed UI tests).
RECORDED = json.loads((HERE / "fixtures" / "ci_annotations_nightly_runs_47259437052_46730083421.json").read_text())
LOST = {"annotation_level": "failure", "message": "The hosted runner lost communication with the server. (synthetic)"}
DISK = {"annotation_level": "failure", "message": "System.IO.IOException: No space left on device : 'x' (synthetic)"}
STEP_TIMEOUT = {"annotation_level": "failure", "message": "The action 'Run all UI tests' has timed out after 170 minutes. (synthetic)"}
WARNING_ONLY = {"annotation_level": "warning", "message": "The job has exceeded the maximum execution time of 2h30m0s (synthetic)"}


def job(job_id, name, conclusion="failure", status="completed"):
    return {"id": job_id, "name": name, "status": status, "conclusion": conclusion}


def reader(notes_by_id):
    def read(job_id):
        if job_id not in notes_by_id:
            raise OSError(f"the annotations of job {job_id} cannot be read")
        return notes_by_id[job_id]
    return read


class AnnotationKindTests(unittest.TestCase):
    def test_the_recorded_time_limit_is_a_job_timeout(self):
        self.assertEqual("job-timeout", kinds.annotation_kind(RECORDED["timeout_job_144794957942"]))

    def test_the_recorded_failed_tests_name_no_infrastructure(self):
        self.assertEqual("none", kinds.annotation_kind(RECORDED["real_failure_job_142938714006"]))

    def test_each_infrastructure_text_has_its_kind(self):
        for note, kind in ((LOST, "lost-runner"), (DISK, "disk-full"), (STEP_TIMEOUT, "step-timeout")):
            self.assertEqual(kind, kinds.annotation_kind([note]), note["message"])

    def test_a_text_below_the_failure_level_does_not_count(self):
        self.assertEqual("none", kinds.annotation_kind([WARNING_ONLY]))

    def test_a_full_disk_wins_over_a_time_limit(self):
        self.assertEqual("disk-full", kinds.annotation_kind(RECORDED["timeout_job_144794957942"] + [DISK]))

    def test_annotations_that_are_not_a_list_of_notes_are_unknown(self):
        for broken in (None, {"message": "x"}, [1], [{"annotation_level": "failure"}]):
            self.assertEqual("unknown", kinds.annotation_kind(broken), broken)


class ClassifyTests(unittest.TestCase):
    def classify(self, conclusion, notes):
        return kinds.classify_job(job(1, "Nightly", conclusion), reader({1: notes}))

    def test_a_job_that_hit_its_time_limit_is_infrastructure_although_it_was_cancelled(self):
        self.assertEqual("job-timeout", self.classify("cancelled", RECORDED["timeout_job_144794957942"]))

    def test_failed_tests_are_a_real_failure(self):
        self.assertEqual("real", self.classify("failure", RECORDED["real_failure_job_142938714006"]))

    def test_a_job_that_a_person_cancelled_is_not_infrastructure(self):
        self.assertEqual("cancelled", self.classify("cancelled", [{"annotation_level": "failure", "message": "The operation was canceled."}]))

    def test_a_job_whose_annotations_cannot_be_read_is_unknown(self):
        self.assertEqual("unknown", kinds.classify_job(job(7, "Nightly"), reader({})))
        self.assertEqual("unknown", kinds.classify_job({"name": "no id", "conclusion": "failure"}, reader({})))

    def test_only_finished_jobs_that_did_not_succeed_are_listed(self):
        jobs = [job(1, "ok", "success"), job(2, "skipped", "skipped"), job(3, "running", None, "in_progress"),
                job(4, "red", "failure"), job(5, "timed out", "cancelled")]
        listed = kinds.classify_failed_jobs(jobs, reader({4: RECORDED["real_failure_job_142938714006"], 5: RECORDED["timeout_job_144794957942"]}))
        self.assertEqual([("red", "real"), ("timed out", "job-timeout")], listed)


    def test_a_job_that_reports_a_failed_job_follows_it_and_is_real_without_it(self):
        twin = "Nightly iOS UI tests (default simulator) on a hosted runner"
        follows = [{"annotation_level": "failure", "message": f"This job reports the failed job '{twin}'."}]
        jobs = [job(1, twin, "failure"), job(2, "Nightly iOS UI tests (default simulator)", "failure")]
        listed = kinds.classify_failed_jobs(jobs, reader({1: [LOST], 2: follows}))
        self.assertEqual([(twin, "lost-runner"), ("Nightly iOS UI tests (default simulator)", "follows")], listed)
        self.assertTrue(kinds.retry_decision(listed, 1)[0])
        alone = kinds.classify_failed_jobs(jobs[1:], reader({2: follows}))
        self.assertEqual([("Nightly iOS UI tests (default simulator)", "real")], alone)
        self.assertFalse(kinds.retry_decision(alone, 1)[0])
        self.assertFalse(kinds.retry_decision([("a", "follows")], 1)[0])

    def test_a_failed_job_of_the_self_hosted_runner_is_retried_hosted_unless_a_person_cancelled_it(self):
        twin = "Nightly iOS UI tests (default simulator) on the self-hosted runner"
        follows = [{"annotation_level": "failure", "message": f"This job reports the failed job '{twin}'."}]
        self_hosted = {**job(1, twin, "failure"), "labels": ["self-hosted", "macOS", "ARM64", "em-selfhosted-xl"]}
        gate = job(2, "Nightly iOS UI tests (default simulator)", "failure")
        # Failed tests on the shared Mac never decide alone; the reporting job follows the twin.
        listed = kinds.classify_failed_jobs([self_hosted, gate], reader({1: RECORDED["real_failure_job_142938714006"], 2: follows}))
        self.assertEqual([(twin, "self-hosted"), (gate["name"], "follows")], listed)
        retry, reason = kinds.retry_decision(listed, 1)
        self.assertTrue(retry)
        self.assertIn("the re-run uses hosted runners", reason)
        # Unreadable annotations do not hide where the job ran.
        self.assertEqual([(twin, "self-hosted")], kinds.classify_failed_jobs([self_hosted], reader({})))
        # A person who cancelled the job decided; a real failure of a hosted job still blocks the retry.
        cancelled = {**self_hosted, "conclusion": "cancelled"}
        self.assertEqual([(twin, "cancelled")], kinds.classify_failed_jobs([cancelled], reader({1: []})))
        duo = job(3, "Nightly iOS UI tests (iPhone Duo)", "failure")
        both = kinds.classify_failed_jobs([self_hosted, duo], reader({1: [], 3: RECORDED["real_failure_job_142938714006"]}))
        self.assertFalse(kinds.retry_decision(both, 1)[0])
        # The repeat runs hosted: a failure in attempt 2 fails the run.
        self.assertFalse(kinds.retry_decision(listed, 2)[0])


class RetryDecisionTests(unittest.TestCase):
    def test_every_infrastructure_kind_but_the_full_disk_is_retried_once(self):
        for kind in kinds.RETRIED:
            self.assertTrue(kinds.retry_decision([("a", kind), ("b", kind)], 1)[0], kind)
        self.assertFalse(kinds.retry_decision([("a", "disk-full")], 1)[0])

    def test_one_real_failure_next_to_a_timeout_blocks_the_retry(self):
        retry, reason = kinds.retry_decision([("a", "job-timeout"), ("b", "real")], 1)
        self.assertFalse(retry)
        self.assertIn("b: real", reason)

    def test_a_cancelled_or_unknown_job_blocks_the_retry(self):
        for kind in ("cancelled", "unknown", "real"):
            self.assertFalse(kinds.retry_decision([("a", kind)], 1)[0], kind)

    def test_a_second_attempt_and_a_run_without_failed_job_are_never_retried(self):
        self.assertFalse(kinds.retry_decision([("a", "job-timeout")], 2)[0])
        self.assertFalse(kinds.retry_decision([], 1)[0])


class CommandLineTests(unittest.TestCase):
    def run_script(self, pages, attempt, annotations):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jobs.json").write_text(json.dumps(pages))
            (root / "gh").write_text("#!/usr/bin/env bash\ncat \"$STUB_ANNOTATIONS\"\n")
            (root / "gh").chmod(0o755)
            (root / "notes.json").write_text(json.dumps([annotations]))
            env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "STUB_ANNOTATIONS": str(root / "notes.json"),
                   "GITHUB_REPOSITORY": "owner/repository", "GITHUB_OUTPUT": str(root / "output"),
                   "GITHUB_STEP_SUMMARY": str(root / "summary")}
            done = subprocess.run([sys.executable, "-I", str(HERE / "ci_failure_kind.py"), "--classify-jobs", str(root / "jobs.json"),
                                   str(attempt)], capture_output=True, text=True, env=env)
            output = (root / "output").read_text() if (root / "output").exists() else ""
            return done, output

    def test_a_timeout_in_attempt_one_writes_retry_true_and_names_the_job(self):
        pages = [{"jobs": [job(1, "Nightly (iPhone Duo)", "cancelled")]}]
        done, output = self.run_script(pages, 1, RECORDED["timeout_job_144794957942"])
        self.assertEqual(0, done.returncode, done.stderr)
        self.assertIn("retry=true", output)
        self.assertIn("Infrastructure: Nightly (iPhone Duo): the job ran into its time limit.", done.stdout)

    def test_a_real_failure_writes_retry_false_and_says_real_failure(self):
        pages = [{"jobs": [job(1, "Nightly (default)", "failure")]}]
        done, output = self.run_script(pages, 1, RECORDED["real_failure_job_142938714006"])
        self.assertIn("retry=false", output)
        self.assertIn("Real failure: Nightly (default)", done.stdout)

    def test_unreadable_job_records_stop_with_a_message(self):
        done, _ = self.run_script({"jobs": []}, 1, [])
        self.assertNotEqual(0, done.returncode)
        self.assertIn("could not be read", done.stderr)


if __name__ == "__main__":
    unittest.main()
