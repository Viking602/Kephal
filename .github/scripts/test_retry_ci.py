"""Offline regression tests for runner allocation failures."""

import unittest
from unittest.mock import patch

import retry_ci


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.run = dict(id=7, workflow_id=5, run_number=3, run_attempt=1, status="completed", conclusion="failure",
                        path=".github/workflows/ci.yml", event="push", head_sha="abc",
                        created_at="2026-12-27T10:00:00Z", pull_requests=[],
                        head_branch="main", head_repository={"id": 42, "owner": {"login": "alice"}})
        self.pr = dict(number=88, state="open", base={"ref": "main"}, created_at="2026-12-27T09:00:00Z",
                       head=dict(ref="main", sha="abc", repo={"id": 42}))
        self.job = dict(id=10, runner_id=0, runner_name="", steps=[], conclusion="cancelled")
        self.jobs = [self.job, {"conclusion": "success"}, {"conclusion": "skipped"}]
        self.annotation = dict(annotation_level="failure", message=(
            "The job was not acquired by Runner of type hosted even after multiple attempts"))
        self.data = {
            "actions/runs/7": self.run,
            "git/ref/heads/main": {"object": {"sha": "abc"}},
            "pulls?state=open&base=main&head=alice%3Amain": [self.pr],
            "check-runs/10/annotations": [self.annotation],
            "actions/workflows/5/runs?head_sha=abc&per_page=100": {
                "total_count": 1, "workflow_runs": [self.run],
            },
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

    def hosted_mac_job(self):
        self.run.update(conclusion="cancelled", path=retry_ci.RELEASE, event="pull_request",
                        actor={"id": 27732503}, triggering_actor={"id": 27732503})
        self.run["head_repository"]["id"] = self.pr["head"]["repo"]["id"] = 1464764238
        self.job.update(labels=["macos-15"])
        self.jobs.append(dict(name="Release packages", conclusion="failure", runner_id=5))
        self.annotation["message"] = "Canceling since a higher priority waiting request for macos-hosted-7-1 exists"

    def test_only_an_expired_unclaimed_hosted_mac_is_requeued_on_namespace(self):
        self.hosted_mac_job()
        self.check("actions/jobs/10/rerun")
        self.run["conclusion"] = "failure"
        self.check("actions/jobs/10/rerun")
        self.run["run_attempt"] = 2
        self.check()
        self.run["run_attempt"] = 1
        self.run["triggering_actor"]["id"] = 123
        self.check()
        self.run["triggering_actor"]["id"] = 27732503
        self.annotation["message"] = "Canceling since a higher priority waiting request for macos-hosted-77-1 exists"
        self.check()
        self.annotation["message"] = "The operation was canceled."
        self.check()

    def test_explicit_hosted_allocation_error_never_loops_after_fallback(self):
        self.hosted_mac_job()
        self.run["conclusion"] = "failure"
        self.annotation["message"] = retry_ci.NO_RUNNER + " even after multiple attempts"
        self.check("actions/jobs/10/rerun")
        self.run["run_attempt"] = 2
        self.job["labels"] = ["namespace-profile-vk-mac"]
        self.check()
        self.job["labels"] = ["self-hosted", "macOS", "ARM64"]
        self.check()

    def test_owner_ci_on_main_can_fall_back_without_republishing_a_release(self):
        self.hosted_mac_job()
        self.jobs.pop()  # Only Release has a dependent package gate.
        self.run.update(event="workflow_dispatch", path=".github/workflows/ci.yml")
        self.check("actions/jobs/10/rerun")
        self.run.update(event="push")
        self.check("actions/jobs/10/rerun")
        self.run.update(event="workflow_dispatch", path=retry_ci.RELEASE)
        self.check()
        self.run.update(event="push", head_branch="v1.0.0")
        self.check()

    def test_queue_expiration_does_not_hide_a_failed_build_or_user_cancellation(self):
        self.hosted_mac_job()
        self.jobs.append(dict(conclusion="failure", runner_id=88, steps=[{"name": "Build Linux"}]))
        self.check()
        self.jobs.pop()
        self.job.update(runner_id=21, steps=[
            dict(name="Run actions/checkout@v4", conclusion="success"),
            dict(name="Test macOS modules", conclusion="cancelled"),
        ])
        self.check()

    def test_queue_expiration_racing_with_setup_stops_at_checkout(self):
        self.hosted_mac_job()
        self.job.update(runner_id=21, steps=[dict(name="Set up job", conclusion="success"),
                                             dict(name="Run actions/checkout@v4", conclusion="skipped")])
        self.check("actions/jobs/10/rerun")
        self.job["steps"][1]["conclusion"] = "cancelled"
        self.check()
        self.run["conclusion"] = self.job["conclusion"] = "failure"
        self.job["steps"][1]["conclusion"] = "failure"
        self.check()
        self.job["steps"].pop()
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

    def test_release_retries_scheduled_builds_but_never_a_tag_or_manual_publication(self):
        self.run.update(path=retry_ci.RELEASE, event="schedule")
        self.check("actions/jobs/10/rerun")
        self.run.update(event="workflow_dispatch")
        self.check()
        self.run.update(event="push", head_branch="v1.0.0")
        self.check()

    def test_release_retries_only_an_active_merge_group(self):
        branch = "gh-readonly-queue/main/pr-88-abc"
        self.run.update(path=retry_ci.RELEASE, event="merge_group", head_branch=branch)
        self.jobs.append(dict(name="Release packages", conclusion="failure", runner_id=5))
        refs = self.data[f"git/matching-refs/heads/{branch}"] = []
        self.check()
        refs.append({"ref": f"refs/heads/{branch}", "object": {"sha": "abc"}})
        self.check("actions/jobs/10/rerun")
        refs[0]["object"]["sha"] = "new"
        self.check()

    def test_release_gate_does_not_hide_an_unassigned_runner_or_a_real_failure(self):
        self.run.update(path=retry_ci.RELEASE, event="pull_request")
        self.jobs.append(dict(name="Release packages", conclusion="failure", runner_id=5))
        self.check("actions/jobs/10/rerun")
        self.job.update(runner_id=10, conclusion="failure")
        self.check()
        self.job.update(conclusion="success")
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
        self.run.update(event="pull_request", head_branch="fix/feature+retry")
        head = self.pr["head"]
        head["ref"] = self.run["head_branch"]
        self.data["pulls?state=open&base=main&head=alice%3Afix%2Ffeature%2Bretry"] = [self.pr]
        self.check("actions/jobs/10/rerun")
        head["repo"] = {"id": 43}
        self.check()
        head["repo"] = {"id": 42}
        head["sha"] = "new"
        self.check()
        head["sha"] = "abc"
        self.pr["state"] = "closed"
        self.check()

    def test_newer_dispatch_on_the_same_main_commit_supersedes_the_push(self):
        runs = self.data["actions/workflows/5/runs?head_sha=abc&per_page=100"]
        other = dict(self.run, id=8, run_number=4, event="workflow_dispatch", status="queued")
        runs.update(total_count=2, workflow_runs=[self.run, other])
        self.check()
        other.update(status="completed", conclusion="success")
        self.check()

    def test_fork_default_branch_is_independent_of_main_but_not_a_reopened_pr(self):
        self.run.update(event="pull_request")
        other = dict(self.run, id=8, run_number=4, head_repository={"id": 43})
        runs = self.data["actions/workflows/5/runs?head_sha=abc&per_page=100"]
        runs.update(total_count=2, workflow_runs=[other, self.run])
        self.check("actions/jobs/10/rerun")
        other["head_repository"] = self.run["head_repository"]
        self.check()

    def test_old_pr_on_a_reused_branch_does_not_block_the_new_pr(self):
        self.run.update(event="pull_request", pull_requests=[{"number": 88}])
        old = dict(self.run, id=6, run_number=2, status="in_progress", pull_requests=[{"number": 87}])
        runs = self.data["actions/workflows/5/runs?head_sha=abc&per_page=100"]
        runs.update(total_count=2, workflow_runs=[old, self.run])
        self.check("actions/jobs/10/rerun")
        old.update(pull_requests=[], created_at="2026-12-27T08:00:00Z")
        self.check("actions/jobs/10/rerun")
        self.run["pull_requests"] = [{"number": 87}]
        self.check()


if __name__ == "__main__":
    unittest.main()
