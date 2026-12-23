"""Summarize one GitHub Actions attempt, in the job summary or via gh locally."""

import argparse
import json
import os
import re
import subprocess

ERRORS = {"failure", "timed_out", "cancelled", "startup_failure", "action_required"}
MANIFEST = "Verify seven release assets"
PUBLISH = "Publish GitHub Release"
VERSION = "Resolve release version"


def api(path):
    result = subprocess.run(
        ["gh", "api", path], capture_output=True, text=True, check=True
    )
    return json.loads(result.stdout)


def annotations(job):
    url = job.get("check_run_url")
    if not url:
        return []
    try:
        notes = api(url + "/annotations?per_page=100")
    except subprocess.CalledProcessError:
        # A job and its failing step remain useful without Checks access.
        return []
    return [note["message"] for note in notes]


def affected_step(job):
    return next(
        (step for step in job.get("steps") or [] if step["conclusion"] in ERRORS), {}
    )


def reason(job, messages):
    result = job["conclusion"]
    steps = job.get("steps") or []
    text = "\n".join(messages)
    if result == "timed_out" or re.search(
        r"\b(?:job|step) (?:running .+? )?(?:has exceeded the maximum execution time|timed out)\b",
        text, re.I,
    ):
        detail = "Timed out"
    elif result == "cancelled" and not steps and not job.get("runner_id"):
        detail = "Cancelled before any step ran"
        if "not acquired by Runner" in text:
            detail += " · no runner assigned"
            if "capacity constraints" in text.lower():
                detail += " (capacity)"
    elif result == "cancelled":
        detail = "Cancelled"
    else:
        detail = "Failed" if result == "failure" else result
        # Check annotations are job-wide. An upload failure may have its own exit code.
        codes = re.findall(r"Process completed with exit code (-?\d+)\.", text)
        if len(codes) == 1 and sum(s["conclusion"] in ERRORS for s in steps) == 1:
            detail += f" · exit {codes[0]}"
    return detail


def summary(jobs, *, event, platforms, attempt, sha=None, notes=annotations):
    problems = [j for j in jobs if j.get("conclusion") in ERRORS]
    problems.sort(
        key=lambda j: affected_step(j).get("completed_at") or j.get("completed_at") or ""
    )
    lines = [f"## CI diagnostics · attempt {attempt}", ""]
    if sha:
        lines.append(f"Workflow commit `{sha}`")
    if jobs and jobs[0]["head_sha"] != sha:
        lines.append(f"Run head `{jobs[0]['head_sha']}`")
    if problems:
        lines.extend([
            "",
            "| Job | Runner | First affected step | Result |",
            "| --- | --- | --- | --- |",
        ])
        for job in problems:
            stage = affected_step(job).get("name", "—")
            detail = reason(job, notes(job))
            name = job["name"].replace("|", r"\|")
            step = stage.replace("|", r"\|")
            labels = ", ".join(job.get("labels") or []) or "—"
            lines.append(f"| [{name}]({job['html_url']}) | {labels} | {step} | {detail} |")
    else:
        lines.extend(["", "No failed or cancelled jobs reported for this attempt."])

    skipped = [j["name"] for j in jobs if j.get("conclusion") == "skipped"]
    if skipped:
        lines.extend(["", "### Skipped jobs", ""])
    version_failed = any(j["name"] == VERSION for j in problems)
    for name in skipped:
        why = "condition not met"
        if name == PUBLISH and event == "workflow_dispatch":
            why = "manual runs never publish"
        elif event == "workflow_dispatch" and platforms in ("ios", "android") and name not in (
            VERSION, "Android APK" if platforms == "android" else "iOS unsigned IPA"
        ):
            why = f"{platforms}-only build"
        elif name in (PUBLISH, MANIFEST) and problems:
            why = "required jobs did not succeed"
        elif version_failed:
            why = "version resolution did not succeed"
        lines.append(f"- {name} — {why}")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id", type=int)
    parser.add_argument("--repo", default=os.getenv("GITHUB_REPOSITORY", "{owner}/{repo}"))
    parser.add_argument("--attempt", type=int)
    parser.add_argument("--platforms", choices=("all", "ios", "android"))
    args = parser.parse_args()
    base = f"repos/{args.repo}/actions/runs/{args.run_id}"
    run = api(base)
    attempt = args.attempt or run["run_attempt"]
    # These workflows have fewer than 100 jobs, including expanded matrices.
    jobs = api(f"{base}/attempts/{attempt}/jobs?per_page=100")["jobs"]
    sha = os.getenv("GITHUB_SHA") if str(args.run_id) == os.getenv("GITHUB_RUN_ID") else None
    print(summary(jobs, event=run["event"], platforms=args.platforms, attempt=attempt, sha=sha))


if __name__ == "__main__":
    main()
