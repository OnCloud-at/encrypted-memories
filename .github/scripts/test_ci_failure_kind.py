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
# A recorded job: a step with a one-minute limit, then the evidence steps of the nightly UI jobs. The job ended with the
# three failed steps and the failure annotations of the fixture. The home directory of the runner is left out of the path.
STEP_TIMEOUT_RUN = json.loads((HERE / "fixtures" / "ci_step_timeout_annotations.json").read_text())


def preparation_timeout():
    """Use the recorded annotation shape for a timeout before the test step could start."""
    source, notes = STEP_TIMEOUT_RUN["job"], STEP_TIMEOUT_RUN["annotations"]
    action = "Run all UI tests without building on the iPhone Duo"
    build = "Build the app and both simulator test bundles once"
    steps = list(source["steps"])
    index = next(index for index, step in enumerate(steps) if step["name"] == action)
    steps[index:index + 1] = [dict(steps[index], name=build), dict(steps[index], conclusion="skipped")]
    return (dict(source, name="Nightly iOS UI tests (iPhone Duo)", steps=steps),
            [dict(note, message=note["message"].replace(action, build)) for note in notes])
LOST = {"annotation_level": "failure", "message": "The hosted runner lost communication with the server. (synthetic)"}
DISK = {"annotation_level": "failure", "message": "System.IO.IOException: No space left on device : 'x' (synthetic)"}
# Real annotations of an upgrade job of a release run that ended with a full runner disk.
RECORDED_DISK = json.loads((HERE / "fixtures" / "upgrade_annotations_runs_38193953552_38181793360.json").read_text())
STEP_TIMEOUT = {"annotation_level": "failure", "message": "The action 'Run all UI tests' has timed out after 170 minutes."}
WARNING_ONLY = {"annotation_level": "warning", "message": "The job has exceeded the maximum execution time of 2h30m0s (synthetic)"}


def job(job_id, name, conclusion="failure", status="completed"):
    return {"id": job_id, "name": name, "status": status, "conclusion": conclusion, "steps": []}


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
    def test_nightly_timeout_requires_a_known_job_and_consistent_test_and_evidence_steps(self):
        source, notes = STEP_TIMEOUT_RUN["job"], STEP_TIMEOUT_RUN["annotations"]
        source = dict(source, name="Nightly iOS UI tests (iPhone Duo)")
        running = {"name": kinds.NIGHTLY_JOBS[source["name"]][1], "status": "in_progress", "conclusion": None}
        written = {"name": kinds.EVIDENCE_STEP, "status": "completed", "conclusion": "success"}
        retained = {"name": kinds.RETAIN_STEP, "status": "pending", "conclusion": None}
        action = running["name"]
        build, build_notes = preparation_timeout()
        for record, annotations in (
            (dict(source, name="", steps=[dict(running, status="completed", conclusion="failure"),
                                          dict(written, status="pending", conclusion=None), retained]), [note for note in notes if "has timed out" in note["message"]]),
            (dict(source, steps=[written, running]), RECORDED["timeout_job_144794957942"]),
            (dict(source, steps=[dict(step, name=action + " ") if step["name"] == action else step
                                 for step in source["steps"]]),
             [dict(note, message=note["message"].replace(action, action + " ")) for note in notes]),
            (dict(build, steps=[build["steps"][0], running, *build["steps"][1:]]), build_notes),
        ):
            with self.subTest(record=record):
                self.assertNotIn(kinds.classify_job(record, reader({record["id"]: annotations})),
                                 ("step-timeout", "job-timeout"))

    def test_preparation_timeout_cannot_excuse_a_cancelled_alternate_test(self):
        record, notes = preparation_timeout()
        record["steps"].insert(3, {"name": "Run all UI tests without building on the iPhone Duo (2)",
                                   "status": "completed", "conclusion": "cancelled"})
        self.assertNotEqual("step-timeout", kinds.classify_timeout(record, "step-timeout", notes))

    def test_timeout_cannot_excuse_another_active_step(self):
        record, notes = preparation_timeout()
        for name in (kinds.NIGHTLY_JOBS[record["name"]][1] + " (2)", "Run all UI tests without building"):
            steps = record["steps"] + [{"name": name, "status": "in_progress", "conclusion": None}]
            candidate = dict(record, steps=steps)
            with self.subTest(name=name):
                failed = kinds.classify_failed_jobs([candidate], reader({candidate["id"]: notes}))
                self.assertFalse(kinds.retry_decision(failed, 1)[0])

    def test_job_timeout_cannot_accept_an_active_duplicate_after_passing_evidence(self):
        record, _ = preparation_timeout()
        _, action = kinds.NIGHTLY_JOBS[record["name"]]
        steps = [dict(step, status="completed", conclusion="success") for step in record["steps"]]
        steps += [{"name": action + " (2)", "status": "in_progress", "conclusion": None}]
        record = dict(record, steps=steps, conclusion="timed_out")
        notes = RECORDED["timeout_job_144794957942"]
        self.assertFalse(kinds.retry_decision(kinds.classify_failed_jobs([record], reader({record["id"]: notes})), 1)[0])

    def test_timeout_annotations_match_the_whole_message(self):
        for message in ("The action 'test' has timed out after 1 minutesless",
                        "The action 'test' has timed out after 1 minutes; separate assertion failure",
                        "The job has exceeded the maximum execution time of 2h30m0s; separate assertion failure"):
            with self.subTest(message=message):
                self.assertEqual("none", kinds.annotation_kind([{"annotation_level": "failure", "message": message}]))

    def test_health_summary_reports_an_unverified_job_timeout_without_authorizing_retry(self):
        import ci_health_summary

        steps = [{"name": "Run tests", "status": "in_progress", "conclusion": None}]
        record = dict(job(7, "iOS verification", "timed_out"), steps=steps)
        annotations = reader({7: RECORDED["timeout_job_144794957942"]})
        failed = kinds.classify_failed_jobs([record], annotations)
        self.assertFalse(kinds.retry_decision(failed, 1)[0])
        summary = ci_health_summary.summary([record], 1, annotations, {})
        self.assertIn("the job ran into its time limit", summary.lower())
        self.assertNotIn("Infrastructure only: no test or build failed", summary)

    def test_queue_replacement_is_bound_to_one_exact_worker_in_the_live_group(self):
        # Queue run 49601871269: two workers did not start. The third had already reached the Release build.
        note = {"annotation_level": "failure", "message": "The job was not acquired by Runner of type hosted even after multiple attempts"}
        worker = {**job(7, "iOS verification", "cancelled"), "runner_id": 0, "steps": [], "labels": ["xcode-27"],
                  "head_sha": "a" * 40, "run_id": 42, "run_attempt": 1}
        def eligible(jobs, notes):
            return kinds.queue_replacement(jobs, "iOS verification", 42, "a" * 40, reader(notes))
        self.assertTrue(eligible([worker, job(8, "macOS verification", "cancelled")], {7: [note]}))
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

    def test_only_confirmed_nonallocation_can_repeat_a_cancelled_nightly_job(self):
        # Job 151730451684 never received a runner. A manual cancellation of its sibling still blocks a retry.
        note = {"annotation_level": "failure", "message": "The job was not acquired by Runner of type hosted even after multiple attempts"}
        pending = {**job(1, "Duo", "cancelled"), "runner_id": 0, "runner_name": "", "steps": [], "labels": ["xcode-27"]}
        listed = kinds.classify_failed_jobs([pending], reader({1: [note]}))
        self.assertEqual([("Duo", "unassigned-runner")], listed)
        self.assertTrue(kinds.retry_decision(listed, 1)[0])
        self.assertFalse(kinds.retry_decision(listed, 2)[0])
        for changes, notes in [({"runner_id": 3}, [note]), ({"runner_id": False}, [note]), ({"runner_id": None}, [note]),
                               ({"runner_name": "assigned"}, [note]), ({"runner_name": False}, [note]),
                               ({"steps": None}, [note]), ({"steps": [{"conclusion": "failure"}]}, [note]),
                               ({}, [dict(note, annotation_level="warning")]), ({}, [note, DISK]),
                               ({}, [note, LOST]), ({}, [STEP_TIMEOUT, note]),
                               ({}, [note, dict(note, message="The run was canceled by its owner.")]),
                               ({}, [dict(note, message=note["message"] + " other text")])]:
            bad = kinds.classify_failed_jobs([{**pending, **changes}], reader({1: notes}))
            self.assertFalse(kinds.retry_decision(bad, 1)[0], (changes, notes))
        for other in ("cancelled", "failure"):
            mixed = kinds.classify_failed_jobs([pending, job(2, "iPhone", other)], reader({1: [note], 2: []}))
            self.assertFalse(kinds.retry_decision(mixed, 1)[0])

    def classify(self, conclusion, notes):
        return kinds.classify_job(job(1, "Nightly", conclusion), reader({1: notes}))

    def test_a_job_that_hit_its_time_limit_is_infrastructure_although_it_was_cancelled(self):
        record, _ = preparation_timeout()
        states = {next(iter(kinds.PRE_TEST_STEPS & {step["name"] for step in record["steps"]})): ("in_progress", None),
                  kinds.EVIDENCE_STEP: ("pending", None), kinds.RETAIN_STEP: ("pending", None)}
        record = dict(record, conclusion="cancelled", steps=[dict(step, status=states[step["name"]][0],
                                                                  conclusion=states[step["name"]][1])
                      if step["name"] in states else step for step in record["steps"]])
        self.assertEqual("job-timeout", kinds.classify_job(record, reader({record["id"]: RECORDED["timeout_job_144794957942"]})))

    def test_failed_tests_are_a_real_failure(self):
        failures = RECORDED["real_failure_job_142938714006"]
        for extra in ([], [LOST], [STEP_TIMEOUT], RECORDED["timeout_job_144794957942"]):
            self.assertEqual("real", self.classify("failure", failures + extra), extra)
        for notes in ([LOST], RECORDED["timeout_job_144794957942"]):
            for steps, expected in (([{"conclusion": "failure"}], "real"), (None, "unknown"), ([None], "unknown"),
                                    ([{}], "unknown"), ([{"status": "completed", "conclusion": None}], "unknown"),
                                    ([{"status": "completed", "conclusion": "timed_out"}], "unknown")):
                record = dict(job(1, "Nightly"), steps=steps)
                self.assertEqual(expected, kinds.classify_job(record, reader({1: notes})))
            record.pop("steps")
            self.assertEqual("unknown", kinds.classify_job(record, reader({1: notes})))

    def test_only_the_named_step_can_fail_during_a_step_timeout(self):
        timeout = {"name": "Run all UI tests", "status": "completed", "conclusion": "failure"}
        other = dict(timeout, name="Build the app")
        record, notes = preparation_timeout()
        for result in ("cancelled", "failure", "timed_out"):
            steps = [dict(step, conclusion=result) if step["name"] in kinds.PRE_TEST_STEPS else step
                     for step in record["steps"]]
            self.assertEqual("step-timeout", kinds.classify_job(dict(record, steps=steps), reader({record["id"]: notes})))
        for steps in ([other], [timeout, other], [timeout, timeout], [dict(timeout, conclusion="success")],
                      [timeout, {}], [dict(timeout, status="pending")], None, []):
            record = dict(job(1, "Nightly"), steps=steps)
            failed = kinds.classify_failed_jobs([record], reader({1: [STEP_TIMEOUT]}))
            if steps and other in steps:
                self.assertEqual(failed, [("Nightly", "real")])
            self.assertFalse(kinds.retry_decision(failed, 1)[0], steps)

    def test_a_step_timeout_that_leaves_no_evidence_is_retried_once(self):
        record, notes = preparation_timeout()
        listed = kinds.classify_failed_jobs([record], reader({record["id"]: notes}))
        self.assertEqual([(record["name"], "step-timeout")], listed)
        self.assertTrue(kinds.retry_decision(listed, 1)[0])
        self.assertFalse(kinds.retry_decision(listed, 2)[0])

    def test_only_the_evidence_steps_that_the_step_timeout_causes_are_excused(self):
        record, notes = preparation_timeout()
        timeout = next(note for note in notes if "has timed out" in note["message"])
        exit_one = next(note for note in notes if note["message"] == "Process completed with exit code 1.")
        no_evidence = next(note for note in notes if "has no evidence" in note["message"])
        failed_tests = [{"annotation_level": "failure", "message": "2 UI tests failed in iphone-duo."}]
        no_file = next(note for note in notes if note["message"].startswith("No files were found"))
        def steps_with(extra):
            return dict(record, steps=record["steps"] + [{"name": extra, "status": "completed", "conclusion": "failure"}])
        def kind(job_record, with_notes):
            return kinds.classify_job(job_record, reader({job_record["id"]: with_notes}))
        self.assertEqual("step-timeout", kind(record, notes))
        # Another failed step, a failed test, an unknown error or a repeated cause is a real failure.
        self.assertEqual("real", kind(steps_with("Build the app"), notes))
        self.assertEqual("real", kind(record, notes + failed_tests))
        self.assertEqual("real", kind(record, notes + [dict(exit_one)]))
        self.assertEqual("real", kind(record, notes + [dict(no_evidence)]))
        self.assertEqual("real", kind(record, notes + [dict(no_file)]))
        # The cause of the evidence step must be a missing result bundle, not a mismatch of the checkout.
        mismatch = dict(no_evidence, message="The checked-out commit abc is not the commit of the run def. The nightly run has no evidence for iphone-duo.")
        self.assertEqual("real", kind(record, [note for note in notes if note is not no_evidence] + [mismatch]))
        # A step of the same name twice cannot hide a second failure behind the excuse.
        doubled = dict(record, steps=record["steps"] + [dict(next(s for s in record["steps"] if s["name"] == "Write the UI test evidence"))])
        self.assertEqual("real", kind(doubled, notes))
        # Without the timeout the evidence steps decide: the job is a real failure.
        self.assertEqual("none", kinds.annotation_kind([note for note in notes if note is not timeout]))
        self.assertEqual("real", kind(record, [note for note in notes if note is not timeout]))
        # The excuse needs the timed-out step BEFORE the evidence step: a timeout of a later step cannot leave no bundle.
        action = timeout["message"].split("'")[1]
        later = "Record the runner state at the end"
        late_steps = [dict(step, conclusion="success") if step["name"] == action else step for step in record["steps"]]
        late_steps.insert(-2, {"name": later, "status": "completed", "conclusion": "failure"})
        late_notes = [dict(note, message=note["message"].replace(action, later)) if note is timeout else note for note in notes]
        self.assertEqual("real", kind(dict(record, steps=late_steps), late_notes))
        # The exit code of another step is no consequence: without the evidence cause it stays a failure annotation.
        self.assertEqual("none", kinds.annotation_kind([timeout, exit_one]))
        self.assertEqual("none", kinds.annotation_kind([timeout, no_file, exit_one]))
        # A job timeout does not excuse them: no step runs after it.
        job_timeout = dict(timeout, message="The job has exceeded the maximum execution time of 2h30m0s")
        self.assertEqual("none", kinds.annotation_kind([job_timeout, no_evidence, exit_one]))

    def test_the_evidence_script_prints_the_cause_that_the_classifier_excuses(self):
        script = HERE / "nightly_ui_evidence.py"
        with tempfile.TemporaryDirectory() as directory:
            run = subprocess.run([sys.executable, "-I", str(script), "--job", "iphone-duo", "--result", f"{directory}/none.xcresult",
                                  "--run-id", "1", "--run-attempt", "1", "--commit", "a" * 40, "--checkout-head", "a" * 40,
                                  "--out", f"{directory}/evidence.json"], capture_output=True, text=True)
        self.assertEqual(1, run.returncode)
        printed = [{"annotation_level": "failure", "message": line.removeprefix("::error::")}
                   for line in run.stderr.splitlines() if line.startswith("::error::")]
        self.assertEqual(1, len(printed), run.stderr)
        timeout = [note for note in STEP_TIMEOUT_RUN["annotations"] if "has timed out" in note["message"]]
        exit_one = [note for note in STEP_TIMEOUT_RUN["annotations"] if note["message"] == "Process completed with exit code 1."]
        self.assertEqual("step-timeout", kinds.annotation_kind(timeout + printed + exit_one))

    def test_a_hosted_test_timeout_with_an_unreadable_bundle_cannot_cover_a_test_failure(self):
        source, notes = STEP_TIMEOUT_RUN["job"], STEP_TIMEOUT_RUN["annotations"]
        record = dict(source, name="Nightly iOS UI tests (iPhone Duo)")
        notes = [dict(note, message=note["message"].replace(
            "There is no UI test result bundle, so no UI test ran.", "xcresulttool could not read the result bundle."))
                 for note in notes]
        classified = kinds.classify_failed_jobs([record], reader({record["id"]: notes}))
        self.assertFalse(kinds.retry_decision(classified, 1)[0])

    def test_a_hosted_job_timeout_during_tests_requires_passing_test_evidence(self):
        source = STEP_TIMEOUT_RUN["job"]
        action = "Run all UI tests without building on the iPhone Duo"
        steps = [dict(step, status="in_progress", conclusion=None) if step["name"] == action
                 else dict(step, status="pending", conclusion=None) if step["name"] in (kinds.EVIDENCE_STEP, kinds.RETAIN_STEP)
                 else step for step in source["steps"]]
        record = dict(source, name="Nightly iOS UI tests (iPhone Duo)", steps=steps)
        notes = [{"annotation_level": "failure", "message": "The job has exceeded the maximum execution time of 2h30m0s"}]
        listed = kinds.classify_failed_jobs([record], reader({record["id"]: notes}))
        self.assertFalse(kinds.retry_decision(listed, 1)[0])

    def test_incomplete_or_wrong_simulator_evidence_never_allows_a_retry(self):
        record, notes = preparation_timeout()
        write = next(step for step in record["steps"] if step["name"] == "Write the UI test evidence")
        retain = next(step for step in record["steps"] if step["name"] == "Retain the UI test evidence")
        cases = [
            ("missing status", [({k: v for k, v in step.items() if k != "status"} if step is write else step)
                                for step in record["steps"]], notes),
            ("missing conclusion", [({k: v for k, v in step.items() if k != "conclusion"} if step is write else step)
                                    for step in record["steps"]], notes),
            ("missing retain", [step for step in record["steps"] if step is not retain],
             [note for note in notes if not note["message"].startswith("No files were found")]),
            ("wrong order", [retain if step is write else write if step is retain else step for step in record["steps"]], notes),
            ("wrong simulator", record["steps"],
             [dict(note, message=note["message"].replace("for iphone-duo.", "for default-simulator.")) for note in notes]),
        ]
        for label, steps, annotations in cases:
            with self.subTest(label=label):
                listed = kinds.classify_failed_jobs([dict(record, steps=steps)], reader({record["id"]: annotations}))
                self.assertFalse(kinds.retry_decision(listed, 1)[0])

    def test_a_job_that_a_person_cancelled_is_not_infrastructure(self):
        self.assertEqual("cancelled", self.classify("cancelled", [{"annotation_level": "failure", "message": "The operation was canceled."}]))

    def test_a_job_whose_annotations_cannot_be_read_is_unknown(self):
        self.assertEqual("unknown", kinds.classify_job(job(7, "Nightly"), reader({})))
        self.assertEqual("unknown", kinds.classify_job({"name": "no id", "conclusion": "failure"}, reader({})))

    def test_only_finished_jobs_that_did_not_succeed_are_listed(self):
        jobs = [job(1, "ok", "success"), job(2, "skipped", "skipped"), job(3, "running", None, "in_progress"),
                job(4, "red", "failure"), job(5, "timed out", "cancelled")]
        listed = kinds.classify_failed_jobs(jobs, reader({4: RECORDED["real_failure_job_142938714006"], 5: RECORDED["timeout_job_144794957942"]}))
        self.assertEqual([("red", "real"), ("timed out", "unknown")], listed)


    def test_a_job_that_reports_a_failed_job_follows_it_and_is_real_without_it(self):
        twin = "Nightly iOS UI tests (default simulator) on a hosted runner"
        follows = [{"annotation_level": "failure", "message": f"This job reports the failed job '{twin}'."}]
        jobs = [job(1, twin, "failure"), job(2, "Nightly iOS UI tests (default simulator)", "failure")]
        listed = kinds.classify_failed_jobs(jobs, reader({1: [LOST], 2: follows}))
        self.assertEqual([(twin, "lost-runner"), ("Nightly iOS UI tests (default simulator)", "follows")], listed)
        self.assertTrue(kinds.retry_decision(listed, 1)[0])
        # Job 152958485372 also has the standard exit annotation. A separate failure must still block a retry.
        exit_note = {"annotation_level": "failure", "message": "Process completed with exit code 1."}
        self.assertEqual(kinds.classify_failed_jobs(jobs, reader({1: [LOST], 2: [exit_note] + follows})), listed)
        mixed = kinds.classify_failed_jobs(jobs, reader({1: [LOST], 2: follows + [dict(exit_note, message="Test failed")]}))
        self.assertFalse(kinds.retry_decision(mixed, 1)[0])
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
        # A full disk is a capacity problem, also on the self-hosted runner: the re-run would only hide it.
        full = RECORDED_DISK["disk_full"]["annotations"]
        disk = kinds.classify_failed_jobs([self_hosted], reader({1: full}))
        self.assertEqual([(twin, "disk-full")], disk)
        self.assertFalse(kinds.retry_decision(disk, 1)[0])
        # Unreadable annotations do not hide where the job ran.
        self.assertEqual([(twin, "self-hosted")], kinds.classify_failed_jobs([self_hosted], reader({})))
        # A person who cancelled the job decided; a real failure of a hosted job still blocks the retry.
        cancelled = {**self_hosted, "conclusion": "cancelled"}
        self.assertEqual([(twin, "cancelled")], kinds.classify_failed_jobs([cancelled], reader({1: []})))
        self.assertFalse(kinds.retry_decision(kinds.classify_failed_jobs([cancelled], reader({})), 1)[0])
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
    def run_script(self, pages, attempt, annotations, run_id=None, worker=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jobs.json").write_text(json.dumps(pages))
            (root / "gh").write_text("#!/usr/bin/env bash\ncat \"$STUB_ANNOTATIONS\"\n")
            (root / "gh").chmod(0o755)
            (root / "notes.json").write_text(json.dumps([annotations]))
            env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "STUB_ANNOTATIONS": str(root / "notes.json"),
                   "GITHUB_REPOSITORY": "owner/repository", "GITHUB_OUTPUT": str(root / "output"),
                   "GITHUB_STEP_SUMMARY": str(root / "summary")}
            if run_id is not None:
                env["RUN_ID"] = str(run_id)
            if worker:
                env.update(GITHUB_RUN_ID=str(run_id), GITHUB_RUN_ATTEMPT=str(attempt), GITHUB_SHA="a" * 40,
                           GITHUB_EVENT_NAME="merge_group")
            done = subprocess.run([sys.executable, "-I", str(HERE / "ci_failure_kind.py"),
                                   "--queue-worker" if worker else "--classify-jobs", str(root / "jobs.json"),
                                   worker or str(attempt)], capture_output=True, text=True, env=env)
            output = (root / "output").read_text() if (root / "output").exists() else ""
            return done, output

    def test_queue_requires_all_pages_but_does_not_wait_for_unrelated_workers(self):
        missed = dict(job(7, "iOS verification", "cancelled"), run_id=42, run_attempt=1, runner_id=0,
                      steps=[], labels=["xcode-27"], head_sha="a" * 40)
        other = dict(missed, name="macOS verification", id=8, status="in_progress", conclusion=None)
        note = {"annotation_level": "failure", "message": kinds.upgrade.NOT_ACQUIRED}
        for rows, expected in [([missed, other], "true"), ([missed], "false"), ([missed, dict(other, id=7)], "false"),
                               ([missed, dict(other, run_id=41)], "false"), ([missed, dict(other, run_attempt=2)], "false"),
                               ([missed, dict(other, run_id=42.0)], "false"), ([missed, dict(other, run_attempt=True)], "false")]:
            pages = [{"total_count": 2, "jobs": [row]} for row in rows]
            done, output = self.run_script(pages, 1, [note], run_id=42, worker=missed["name"])
            self.assertEqual(0, done.returncode, done.stderr)
            self.assertEqual("replace=" + expected, output.strip(), rows)

    def test_a_partial_nightly_response_cannot_hide_a_failed_sibling(self):
        missed = dict(job(7, "Duo", "cancelled"), run_id=42, run_attempt=1, runner_id=0, steps=[], labels=["xcode-27"])
        note = {"annotation_level": "failure", "message": kinds.upgrade.NOT_ACQUIRED}
        def result(jobs, total):
            done, output = self.run_script([{"jobs": jobs, "total_count": total}], 1, [note], run_id=42)
            self.assertEqual(0, done.returncode, done.stderr)
            return output.strip()
        self.assertEqual("retry=true", result([missed], 1))
        self.assertEqual("retry=false", result([missed], 2))
        for sibling in [missed, dict(missed, id=8, run_id=41), dict(missed, id=8, run_attempt=2),
                        dict(missed, id=8, run_id=42.0), dict(missed, id=8, run_attempt=True),
                        dict(missed, id=8, status="in_progress"), dict(missed, id=8, conclusion="unknown")]:
            self.assertEqual("retry=false", result([missed, sibling], 2))

    def test_a_timeout_in_attempt_one_writes_retry_true_and_names_the_job(self):
        record, _ = preparation_timeout()
        steps = [dict(step, conclusion="success") for step in record["steps"]]
        done, output = self.run_script([{"jobs": [dict(record, steps=steps, conclusion="cancelled")]}], 1,
                                       RECORDED["timeout_job_144794957942"])
        self.assertEqual(0, done.returncode, done.stderr)
        self.assertIn("retry=true", output)
        self.assertIn(f"Infrastructure: {record['name']}: the job ran into its time limit.", done.stdout)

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
