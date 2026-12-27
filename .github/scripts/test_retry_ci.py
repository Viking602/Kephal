"""Offline regression tests for GitHub-hosted runner allocation failures."""

import unittest
from unittest.mock import patch

import retry_ci


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.run = dict(id=7, run_attempt=1, status="completed", conclusion="failure",
                        path=".github/workflows/ci.yml", event="push", head_sha="abc",
                        head_branch="main", head_repository={"id": 42})
        self.job = dict(id=10, runner_id=0, runner_name="", steps=[], conclusion="cancelled")
        self.jobs = [self.job, {"conclusion": "success"}, {"conclusion": "skipped"}]
        self.annotation = dict(annotation_level="failure", message=(
            "The job was not acquired by Runner of type hosted even after multiple attempts"))
        self.data = {
            "actions/runs/7": self.run,
            "git/ref/heads/main": {"object": {"sha": "abc"}},
            "check-runs/10/annotations": [self.annotation],
        }

    def check(self, target=None, total=None, **event):
        attempt = event.get("run_attempt", self.run["run_attempt"])
        self.data[f"actions/runs/7/attempts/{attempt}/jobs?per_page=100"] = {
            "total_count": len(self.jobs) if total is None else total, "jobs": self.jobs,
        }
        posts = []

        def api(path, method="GET"):
            if method == "POST":
                posts.append(path)
            else:
                return self.data[path]

        with patch.object(retry_ci, "api", api):
            retry_ci.retry({**self.run, **event})
        self.assertEqual(posts, [] if target is None else [target])

    def test_only_requeues_the_unassigned_job_up_to_three_times(self):
        for attempt in (1, 2, 3):
            self.run["run_attempt"] = attempt
            self.check("actions/jobs/10/rerun")
        self.run["run_attempt"] = 4
        self.check()

    def test_bulk_retry_requires_every_failed_job_to_have_missed_its_runner(self):
        self.jobs.append({**self.job, "id": 11})
        self.data["check-runs/11/annotations"] = [self.annotation]
        self.check("actions/runs/7/rerun-failed-jobs")
        self.jobs[-1].update(conclusion="failure", runner_id=123, steps=[{"name": "Test daemon"}])
        self.check()

    def test_capacity_notice_or_cancellation_alone_does_not_trigger_a_retry(self):
        self.check(conclusion="cancelled")
        self.check(conclusion="success")
        self.annotation["annotation_level"] = "notice"
        self.check()
        self.annotation.update(annotation_level="failure", message="The operation was canceled.")
        self.check()

    def test_requires_complete_results_for_the_expected_workflow(self):
        self.check(total=101)
        self.run["path"] = ".github/workflows/release.yml"
        self.check()
        self.run.update(path=".github/workflows/ci.yml", event="workflow_dispatch")
        self.check()

    def test_rejects_started_jobs_and_superseded_runs(self):
        self.job["runner_id"] = 123
        self.check()
        self.job["runner_id"] = 0
        self.job["steps"] = [{"name": "Set up job"}]
        self.check()
        self.job["steps"] = []
        self.run["run_attempt"] = 2
        self.check(run_attempt=1)
        self.run["status"] = "queued"
        self.check()
        self.run.update(status="completed", head_sha="old")
        self.check()

    def test_only_retries_the_current_head_of_an_open_pull_request(self):
        self.run.update(event="pull_request", head_branch="feature")
        head = dict(ref="feature", sha="abc", repo={"id": 42})
        pr = dict(state="open", base={"ref": "main"}, head=head)
        self.data["commits/abc/pulls"] = [pr]
        self.check("actions/jobs/10/rerun")
        head["repo"] = {"id": 43}
        self.check()
        head["repo"] = {"id": 42}
        head["sha"] = "new"
        self.check()
        head["sha"] = "abc"
        pr["state"] = "closed"
        self.check()


if __name__ == "__main__":
    unittest.main()
