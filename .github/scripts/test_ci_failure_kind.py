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

LOST = {"annotation_level": "failure", "message": "The hosted runner lost communication with the server. (synthetic)"}


def job(job_id, name):
    return {"id": job_id, "name": name, "status": "completed", "conclusion": "cancelled", "steps": []}


def reader(notes_by_id):
    def read(job_id):
        if job_id not in notes_by_id:
            raise OSError(f"the annotations of job {job_id} cannot be read")
        return notes_by_id[job_id]
    return read


class ClassifyTests(unittest.TestCase):
    def test_queue_replacement_is_bound_to_one_exact_worker_in_the_live_group(self):
        # Queue run 49601871269: two workers did not start. The third had already reached the Release build.
        note = {"annotation_level": "failure", "message": "The job was not acquired by Runner of type hosted even after multiple attempts"}
        worker = {**job(7, "iOS verification"), "runner_id": 0, "steps": [], "labels": ["xcode-27"],
                  "head_sha": "a" * 40, "run_id": 42, "run_attempt": 1}
        def eligible(jobs, notes):
            return kinds.queue_replacement(jobs, "iOS verification", 42, "a" * 40, reader(notes))
        self.assertTrue(eligible([worker, job(8, "macOS verification")], {7: [note]}))
        self.assertTrue(eligible([dict(worker, runner_name=None)], {7: [note]}))
        # GitHub sometimes adds a capacity notice, including when a newer commit cancels the queued job.
        notice = {"annotation_level": "notice", "message": "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."}
        for notes in [[note, notice], [notice, note]]:
            self.assertTrue(eligible([worker], {7: notes}))
        for notes in [[notice], [note, note], [note, dict(notice, message="Other notice")],
                      [dict(note, message="Canceling since a higher priority waiting request exists"), notice]]:
            self.assertFalse(eligible([worker], {7: notes}))
        for changes in [dict(run_id=43), dict(run_id=42.0), dict(run_attempt=True), dict(run_attempt=2),
                        dict(head_sha="b" * 40), dict(name="macOS verification"), dict(runner_name="assigned"),
                        dict(labels=["self-hosted"]), dict(labels=[]), dict(runner_id=42), dict(steps=[{"conclusion": "failure"}])]:
            self.assertFalse(eligible([{**worker, **changes}], {7: [note]}), changes)
        for jobs, notes in [([worker, worker], {7: [note]}), ([worker], {}), ([worker], {7: [LOST]}),
                            ([worker], {7: [note, LOST]}), ([worker], {7: []}), ([], {})]:
            self.assertFalse(eligible(jobs, notes))


class CommandLineTests(unittest.TestCase):
    def run_script(self, pages, annotations):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jobs.json").write_text(json.dumps(pages))
            (root / "gh").write_text("#!/usr/bin/env bash\ncat \"$STUB_ANNOTATIONS\"\n")
            (root / "gh").chmod(0o755)
            (root / "notes.json").write_text(json.dumps([annotations]))
            env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "STUB_ANNOTATIONS": str(root / "notes.json"),
                   "GITHUB_REPOSITORY": "owner/repository", "GITHUB_OUTPUT": str(root / "output"),
                   "GITHUB_STEP_SUMMARY": str(root / "summary"), "GITHUB_RUN_ID": "42", "GITHUB_RUN_ATTEMPT": "1",
                   "GITHUB_SHA": "a" * 40, "GITHUB_EVENT_NAME": "merge_group"}
            done = subprocess.run([sys.executable, "-I", str(HERE / "ci_failure_kind.py"),
                                   "--queue-worker", str(root / "jobs.json"), "iOS verification"],
                                  capture_output=True, text=True, env=env)
            output = (root / "output").read_text() if (root / "output").exists() else ""
            return done, output

    def test_queue_requires_all_pages_but_does_not_wait_for_unrelated_workers(self):
        missed = dict(job(7, "iOS verification"), run_id=42, run_attempt=1, runner_id=0,
                      steps=[], labels=["xcode-27"], head_sha="a" * 40)
        other = dict(missed, name="macOS verification", id=8, status="in_progress", conclusion=None)
        note = {"annotation_level": "failure", "message": kinds.upgrade.NOT_ACQUIRED}
        for rows, expected in [([missed, other], "true"), ([missed], "false"), ([missed, dict(other, id=7)], "false"),
                               ([missed, dict(other, run_id=41)], "false"), ([missed, dict(other, run_attempt=2)], "false"),
                               ([missed, dict(other, run_id=42.0)], "false"), ([missed, dict(other, run_attempt=True)], "false")]:
            pages = [{"total_count": 2, "jobs": [row]} for row in rows]
            done, output = self.run_script(pages, [note])
            self.assertEqual(0, done.returncode, done.stderr)
            self.assertEqual("replace=" + expected, output.strip(), rows)

    def test_unreadable_job_records_stop_with_a_message(self):
        done, _ = self.run_script({"jobs": []}, [])
        self.assertNotEqual(0, done.returncode)
        self.assertIn("could not be read", done.stderr)


if __name__ == "__main__":
    unittest.main()
