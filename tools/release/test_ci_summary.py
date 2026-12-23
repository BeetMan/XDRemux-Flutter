import contextlib
import io
import os
from pathlib import Path
import re
import subprocess
import unittest
from unittest.mock import patch

import ci_summary as ci


WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"


def job(name, result, *steps):
    return {
        "name": name,
        "conclusion": result,
        "steps": [{"name": n, "conclusion": c} for n, c in steps],
        "html_url": "https://github.com/example/project/actions/runs/3/job/4",
        "labels": ["ubuntu-latest"],
        "head_sha": "head-commit",
    }


def render(*jobs, event="push", platforms="all", messages=()):
    return ci.summary(
        jobs, event=event, platforms=platforms, attempt=1, notes=lambda _: messages
    )


class DiagnosticsTests(unittest.TestCase):
    def test_failure_reports_first_step_and_exit_without_dumping_logs(self):
        tests = job("Flutter", "failure", ("Setup", "success"), ("Run Flutter tests", "failure"))
        msg = render(tests, job("Rust", "success"), messages=[
            "Process completed with exit code 1.", "private test output"
        ])
        self.assertIn("ubuntu-latest | Run Flutter tests | Failed · exit 1", msg)
        self.assertIn(tests["html_url"], msg)
        self.assertNotIn("private test output", msg)
        self.assertNotIn("Rust", msg)

    def test_cleanup_failure_cannot_replace_or_supply_exit_for_original_failure(self):
        slow = job("Transfer", "failure", ("Test DLL", "failure"), ("Upload", "failure"))
        slow["steps"][0]["completed_at"] = "2026-12-20T01:01:00Z"
        slow["completed_at"] = "2026-12-20T01:05:00Z"
        fast = job("Library", "failure", ("Build", "failure"))
        fast["completed_at"] = "2026-12-20T01:02:00Z"
        msg = render(fast, slow, messages=["Process completed with exit code 2."])
        self.assertLess(msg.index("Test DLL"), msg.index("Build"))
        self.assertNotIn("Upload", msg)
        self.assertNotIn("Test DLL | Failed · exit", msg)

    def test_cancelled_before_assignment_requires_evidence_for_capacity(self):
        task = job("macOS", "cancelled")
        task.update(steps=None, runner_id=0, labels=["macos-latest"])
        notice = "Due to capacity constraints, jobs may experience longer queue times."
        unavailable = "The job was not acquired by Runner of type hosted even after multiple attempts"
        self.assertNotIn("capacity", render(task, messages=[notice]))
        self.assertNotIn("capacity", render(task, messages=[unavailable]))
        self.assertIn("no runner assigned (capacity)", render(task, messages=[unavailable, notice]))
        started = job("macOS", "cancelled", ("Build", "cancelled"))
        self.assertNotIn("capacity", render(started, messages=[unavailable, notice]))

    def test_timeout_does_not_turn_every_cancellation_into_a_timeout(self):
        build = job("Transfer", "cancelled", ("Worker smoke", "cancelled"))
        self.assertIn("Worker smoke | Cancelled", render(build))
        message = "The job running on runner X has exceeded the maximum execution time of 35 minutes."
        self.assertIn("Worker smoke | Timed out", render(build, messages=[message]))
        self.assertIn("Timed out", render(job("Build", "timed_out")))

    def test_release_skips_distinguish_dependencies_and_manual_scope(self):
        tasks = [job("Android APK", "failure", ("Build Android APK", "failure")),
                 job(ci.MANIFEST, "skipped"), job(ci.PUBLISH, "skipped")]
        self.assertEqual(render(*tasks).count("required jobs did not succeed"), 2)
        all_build = render(*tasks, event="workflow_dispatch")
        self.assertIn(f"{ci.MANIFEST} — required jobs did not succeed", all_build)
        self.assertIn(f"{ci.PUBLISH} — manual runs never publish", all_build)
        android = render(*tasks, event="workflow_dispatch", platforms="android")
        self.assertIn(f"{ci.MANIFEST} — android-only build", android)
        self.assertNotIn("required jobs did not succeed", android)
        missing = render(job(ci.VERSION, "failure"), job("macOS DMG", "skipped"))
        self.assertIn("macOS DMG — version resolution did not succeed", missing)

    def test_checks_denied_still_names_failed_step(self):
        task = job("Rust", "failure", ("Test", "failure"))
        task["check_run_url"] = "https://api.github.com/repos/example/project/check-runs/4"
        with patch.object(ci, "api", side_effect=subprocess.CalledProcessError(1, "gh")):
            msg = ci.summary([task], event="push", platforms=None, attempt=1)
        self.assertIn("Test | Failed", msg)
        self.assertNotIn("exit", msg)

    def test_rerun_uses_requested_attempt_and_distinguishes_merge_from_head(self):
        out = io.StringIO()
        with patch.dict(os.environ, {"GITHUB_SHA": "merge-commit", "GITHUB_RUN_ID": "3"}), \
                patch("sys.argv", ["ci_summary.py", "3", "--attempt", "2"]), \
                patch.object(ci, "api", side_effect=[
                    {"event": "pull_request", "run_attempt": 3},
                    {"jobs": [job("Flutter", "failure")]},
                ]) as api, contextlib.redirect_stdout(out):
            ci.main()
        self.assertIn("/runs/3/attempts/2/jobs?", api.call_args.args[0])
        self.assertIn("Workflow commit `merge-commit`", out.getvalue())
        self.assertIn("Run head `head-commit`", out.getvalue())

    def test_diagnostics_only_depend_on_original_jobs_and_use_read_only_permissions(self):
        for workflow in ("ci", "transfer-ci", "release"):
            with self.subTest(workflow=workflow):
                text = (WORKFLOWS / f"{workflow}.yml").read_text()
                jobs, diagnostics = text.split("\njobs:\n")[1].split("\n  diagnostics:\n")
                ids = re.findall(r"^  ([\w-]+):$", jobs, re.M)
                self.assertCountEqual(ids, re.search(r"needs: \[([^\]]+)\]", diagnostics)[1].split(", "))
                self.assertNotRegex(jobs, r"needs: [^\n]*\bdiagnostics\b")
                self.assertIn("contains(needs.*.result, 'failure')", diagnostics)
                self.assertIn("contains(needs.*.result, 'cancelled')", diagnostics)
                self.assertNotIn("write", diagnostics)
                self.assertIn('>> "$GITHUB_STEP_SUMMARY"', diagnostics)
