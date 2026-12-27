"""Retry CI only when GitHub could not assign a hosted runner."""

import json
import os
import subprocess


# Run attempts include the original run and any manual retries.
MAX_ATTEMPTS = 4
NO_RUNNER = "The job was not acquired by Runner of type hosted"


def api(path, method="GET"):
    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    data = subprocess.check_output(["gh", "api", "--method", method, endpoint])
    return json.loads(data) if data.strip() else None


def missed_runner(job):
    if job["conclusion"] not in ("cancelled", "failure", "timed_out"):
        return False
    if job["runner_id"] or job["runner_name"] or job["steps"]:
        return False
    annotations = api(f"check-runs/{job['id']}/annotations")
    return any(
        a["annotation_level"] == "failure" and a["message"].startswith(NO_RUNNER)
        for a in annotations
    )


def still_current(run):
    # Replaying an old run could cancel newer CI in the same concurrency group.
    sha = run["head_sha"]
    if run["event"] == "push" and run["head_branch"] == "main":
        return api("git/ref/heads/main")["object"]["sha"] == sha
    if run["event"] == "pull_request" and run["head_repository"]:
        return any(
            pr["state"] == "open" and pr["base"]["ref"] == "main"
            and pr["head"]["sha"] == sha and pr["head"]["ref"] == run["head_branch"]
            and (pr["head"]["repo"] or {}).get("id") == run["head_repository"]["id"]
            for pr in api(f"commits/{sha}/pulls")
        )
    return False


def retry(event):
    attempt = event["run_attempt"]
    if event["conclusion"] != "failure" or attempt >= MAX_ATTEMPTS:
        return "CI did not fail or the retry limit was reached."

    path = f"actions/runs/{event['id']}"
    result = api(f"{path}/attempts/{attempt}/jobs?per_page=100")
    jobs = result["jobs"]
    # Never bulk-retry if a job is missing, a real test failed or someone cancelled CI.
    blocked = [j for j in jobs if j["conclusion"] not in ("success", "skipped")]
    if len(jobs) != result["total_count"] or not blocked or not all(missed_runner(j) for j in blocked):
        return "Skipping automatic retry. Every failed job must have missed its runner."

    run = api(path)
    if (run["path"] != ".github/workflows/ci.yml" or run["status"] != "completed"
            or run["conclusion"] != "failure" or run["run_attempt"] != attempt
            or not still_current(run)):
        return "This CI attempt is no longer current."

    # GitHub accepts only one re-run request at a time for a given run.
    if len(blocked) == 1:
        target = f"actions/jobs/{blocked[0]['id']}/rerun"
    else:
        target = f"{path}/rerun-failed-jobs"
    api(target, "POST")
    return f"Requeued {len(blocked)} job(s) for CI {run['id']}, attempt {attempt + 1}/{MAX_ATTEMPTS}."


if __name__ == "__main__":
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as payload:
        print(retry(json.load(payload)["workflow_run"]))
