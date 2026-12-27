"""Retry CI only when GitHub could not assign a hosted runner."""

import json
import os
import subprocess
from urllib.parse import urlencode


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


def current_head(run):
    sha = run["head_sha"]
    if run["event"] == "push" and run["head_branch"] == "main":
        return api("git/ref/heads/main")["object"]["sha"] == sha
    if run["event"] == "pull_request":
        # Commit associations can omit PRs from the default branch of a fork.
        repo = run["head_repository"]
        head = f"{repo['owner']['login']}:{run['head_branch']}"
        query = urlencode({"state": "open", "base": "main", "head": head})
        return any(
            pr["state"] == "open" and pr["base"]["ref"] == "main"
            and pr["head"]["sha"] == sha and pr["head"]["ref"] == run["head_branch"]
            and (pr["head"]["repo"] or {}).get("id") == repo["id"]
            for pr in api(f"pulls?{query}")
        )
    return False


def still_current(run):
    if not run["head_repository"] or not current_head(run):
        return False

    # A PR reopen or a manual main dispatch can reuse the same commit. Retrying
    # its predecessor would cancel the new run via CI's github.ref concurrency.
    events = ("pull_request",) if run["event"] == "pull_request" else ("push", "workflow_dispatch")
    runs = api(f"actions/workflows/{run['workflow_id']}/runs?head_sha={run['head_sha']}&per_page=100")
    if runs["total_count"] != len(runs["workflow_runs"]):
        return False
    for other in runs["workflow_runs"]:
        if (other["event"] in events and other["head_branch"] == run["head_branch"]
                and (other["head_repository"] or {}).get("id") == run["head_repository"]["id"]
                and other["id"] != run["id"]
                and (other["run_number"] > run["run_number"] or other["status"] != "completed")):
            return False
    return True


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
