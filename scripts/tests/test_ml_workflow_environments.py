"""A job that reads the ML model environments must never run code of a pull request or of a branch other than main."""

from __future__ import annotations

from pathlib import Path
import re
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"
PROTECTED = {"ml-model-production", "ml-model-preview"}


def triggers(text: str) -> set[str]:
    block = ("\n" + text).split("\non:\n", 1)[1].split("\n\n", 1)[0]
    return {match.group(1) for match in re.finditer(r"^  ([a-z_]+):", block, re.MULTILINE)}


def protected_jobs(text: str) -> list[tuple[str, str | None]]:
    """Each job that names a protected environment, with its `if:` expression or None."""
    jobs = ("\n" + text).split("\njobs:\n", 1)[1]
    result = []
    for match in re.finditer(r"^  ([A-Za-z0-9_-]+):\n((?:    .*\n|\n)*)", jobs, re.MULTILINE):
        body = match.group(2)
        environment = re.search(r"^    environment: (\S+)", body, re.MULTILINE)
        if environment and environment.group(1) in PROTECTED:
            condition = re.search(r"^    if: (.+)$", body, re.MULTILINE)
            result.append((match.group(1), condition.group(1) if condition else None))
    return result


def can_run(condition: str | None, event: str, ref: str) -> bool:
    """Evaluates a job condition that uses only github.event_name, github.ref, literals, ==, !=, && and ||."""
    if condition is None:
        return True
    expression = condition.replace("${{", "").replace("}}", "").strip()
    expression = expression.replace("github.event_name", repr(event)).replace("github.ref", repr(ref))
    expression = expression.replace("&&", " and ").replace("||", " or ")
    if re.sub(r"'[^']*'|==|!=|\band\b|\bor\b|[()\s]", "", expression):
        raise AssertionError(f"unsupported job condition: {condition}")
    return bool(eval(expression, {"__builtins__": {}}))  # noqa: S307 - only literals remain


class ProtectedEnvironmentWorkflowTests(unittest.TestCase):
    def test_no_protected_job_runs_for_a_pull_request_or_another_branch(self) -> None:
        checked = 0
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            text = workflow.read_text(encoding="utf-8")
            jobs = protected_jobs(text)
            if not jobs:
                continue
            events = triggers(text)
            self.assertNotIn("pull_request_target", events, workflow.name)
            for name, condition in jobs:
                checked += 1
                if "pull_request" in events:
                    self.assertFalse(can_run(condition, "pull_request", "refs/pull/1/merge"), f"{workflow.name}:{name}")
                for event in events & {"workflow_dispatch", "schedule"}:
                    self.assertFalse(can_run(condition, event, "refs/heads/feature"), f"{workflow.name}:{name}")
                    self.assertTrue(can_run(condition, event, "refs/heads/main"), f"{workflow.name}:{name}")
                self.assertNotIn("set -x", text, workflow.name)
        self.assertGreaterEqual(checked, 4)

    def test_the_check_rejects_a_job_that_a_pull_request_can_start(self) -> None:
        text = "on:\n  pull_request:\n  workflow_dispatch:\n\njobs:\n  leak:\n    environment: ml-model-production\n"
        [(name, condition)] = protected_jobs(text)
        self.assertEqual((name, condition), ("leak", None))
        self.assertIn("pull_request", triggers(text))
        self.assertTrue(can_run(condition, "pull_request", "refs/pull/1/merge"))
        self.assertTrue(can_run("github.event_name != 'release'", "pull_request", "refs/pull/1/merge"))


if __name__ == "__main__":
    unittest.main()
