"""Retry CI only for missed hosted assignments or an expired virtual-1 queue."""

import json
import os
import subprocess
from urllib.parse import urlencode


# Run attempts include the original run and any manual retries.
MAX_ATTEMPTS = 4
NO_RUNNER = "The job was not acquired by Runner of type hosted"
RELEASE = ".github/workflows/release.yml"


def api(path, method="GET"):
    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    data = subprocess.check_output(["gh", "api", "--method", method, endpoint])
    return json.loads(data) if data.strip() else None


def missed_vm(job, run):
    # Only the owner's first attempt may target the private Mac.
    if (run["run_attempt"] != 1 or run["actor"]["id"] != 27732503
            or run["triggering_actor"]["id"] != 27732503
            or (run["head_repository"] or {}).get("id") != 1464764238):
        return False
    # The VM can accept during the last poll. It must still pass the shared
    # deadline before checkout. A started build is never a queue timeout.
    admission = "Check VM start deadline"
    steps = {s["name"]: s["conclusion"] for s in job["steps"] if s["conclusion"] != "skipped"}
    if (steps.get(admission) == "success" or
            steps.keys() - {"Set up job", "Set up runner", admission, "Complete job"}):
        return False
    if job["conclusion"] == "failure":
        # Re-registering a VM changes its numeric ID. Match the same label
        # used by runs-on, with proof that a runner reached the deadline step.
        return (run["conclusion"] == "failure" and bool(job["runner_id"])
                and steps.get(admission) == "failure")
    if job["conclusion"] != "cancelled":
        return False
    # Never resume a user cancellation or a superseded workflow.
    group = f"macos-vm-{run['id']}-1"
    annotations = api(f"check-runs/{job['id']}/annotations")
    return any(a["annotation_level"] == "failure" and
               a["message"] == f"Canceling since a higher priority waiting request for {group} exists"
               for a in annotations)


def missed_runner(job, run):
    if job["conclusion"] not in ("cancelled", "failure", "timed_out"):
        return False
    if "virtual-1" in job.get("labels", []):
        return missed_vm(job, run)
    if run["conclusion"] == "cancelled" or job["runner_id"] or job["runner_name"] or job["steps"]:
        return False
    annotations = api(f"check-runs/{job['id']}/annotations")
    return any(
        a["annotation_level"] == "failure" and a["message"].startswith(NO_RUNNER)
        for a in annotations
    )


def open_pr(run):
    # Commit associations can omit PRs from the default branch of a fork.
    repo = run["head_repository"]
    head = f"{repo['owner']['login']}:{run['head_branch']}"
    query = urlencode({"state": "open", "base": "main", "head": head})
    for pr in api(f"pulls?{query}"):
        if (pr["state"] == "open" and pr["base"]["ref"] == "main"
                and pr["head"]["sha"] == run["head_sha"] and pr["head"]["ref"] == run["head_branch"]
                and (pr["head"]["repo"] or {}).get("id") == repo["id"]):
            return pr
    return None


def belongs_to_pr(run, pr):
    # A branch can be reused after closing a different PR. GitHub sometimes
    # returns an empty association list for forks and for closed PRs.
    if run["event"] != "pull_request" or run["created_at"] < pr["created_at"]:
        return False
    links = run["pull_requests"]
    return not links or any(link["number"] == pr["number"] for link in links)


def still_current(run):
    if not run["head_repository"]:
        return False
    if run["path"] == RELEASE:
        # Never re-publish a version tag or a manual release automatically.
        if run["event"] not in ("pull_request", "merge_group", "schedule"):
            return False
    elif run["path"] != ".github/workflows/ci.yml":
        return False
    pr = None
    if run["event"] == "pull_request":
        pr = open_pr(run)
        if not pr or not belongs_to_pr(run, pr):
            return False
    elif run["event"] == "merge_group" and run["head_branch"].startswith("gh-readonly-queue/main/"):
        # A closed merge group has no queue ref left. Matching refs then returns [].
        branch = f"heads/{run['head_branch']}"
        refs = api(f"git/matching-refs/{branch}")
        if not any(r["ref"] == f"refs/{branch}" and r["object"]["sha"] == run["head_sha"] for r in refs):
            return False
    elif run["event"] in ("push", "schedule") and run["head_branch"] == "main":
        if api("git/ref/heads/main")["object"]["sha"] != run["head_sha"]:
            return False
    else:
        return False

    # A PR reopen or a manual main dispatch can reuse the same commit. Retrying
    # its predecessor would cancel the new run via CI's github.ref concurrency.
    runs = api(f"actions/workflows/{run['workflow_id']}/runs?head_sha={run['head_sha']}&per_page=100")
    if runs["total_count"] != len(runs["workflow_runs"]):
        return False
    for other in runs["workflow_runs"]:
        if (other["id"] == run["id"] or other["head_branch"] != run["head_branch"]
                or (other["head_repository"] or {}).get("id") != run["head_repository"]["id"]):
            continue
        if pr is not None:
            if not belongs_to_pr(other, pr):
                continue
        elif run["event"] in ("schedule", "merge_group"):
            if other["event"] != run["event"]:
                continue
        elif other["event"] not in ("push", "workflow_dispatch"):
            continue
        if other["run_number"] > run["run_number"] or other["status"] != "completed":
            return False
    return True


def retry(event):
    attempt = event["run_attempt"]
    if event["conclusion"] not in ("failure", "cancelled") or attempt >= MAX_ATTEMPTS:
        return "CI did not fail or the retry limit was reached."

    path = f"actions/runs/{event['id']}"
    result = api(f"{path}/attempts/{attempt}/jobs?per_page=100")
    jobs = result["jobs"]
    run = api(path)
    if (run["status"] != "completed" or run["conclusion"] != event["conclusion"]
            or run["run_attempt"] != attempt):
        return "This CI attempt is no longer current."

    # Never bulk-retry if a job is missing, a real test failed or someone cancelled CI.
    blocked = [j for j in jobs if j["conclusion"] not in ("success", "skipped")]
    if run["path"] == RELEASE and run["event"] in ("pull_request", "merge_group"):
        # The aggregate check also fails when an upstream runner was unavailable.
        # Rerunning the upstream job automatically reruns its dependent check.
        blocked = [j for j in blocked if not (j.get("name") == "Release packages"
                                              and j.get("runner_id") and j["conclusion"] == "failure")]
    if len(jobs) != result["total_count"] or not blocked or not all(missed_runner(j, run) for j in blocked):
        return "Skipping automatic retry. Every failed job must have missed its runner."

    if not still_current(run):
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
