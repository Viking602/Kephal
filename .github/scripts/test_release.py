"""Exercise the release policy and packaging entry points offline."""

import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError

import release


SHA = "8ba0c3553b54ef5de3913139d5b884c5d6619147"
TAG = "nightly-8ba0c35"


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        self.data = {}
        lookup = patch.object(release, "lookup", side_effect=self.data.get)
        self.lookup = lookup.start()
        self.addCleanup(lookup.stop)

    def resolve(self, event="schedule", **env):
        return release.metadata(dict(GITHUB_EVENT_NAME=event, GITHUB_SHA=SHA, **env))

    def test_first_nightly_or_changed_commit(self):
        self.assertEqual(self.resolve(), dict(tag=TAG, version=SHA[:7],
                                              arch_file="kephal-nightly-8ba0c35-1-x86_64.pkg.tar.zst",
                                              should_build=True, should_publish=True, prerelease=True))
        self.lookup.assert_called_once_with(f"git/ref/tags/{TAG}")

    def test_only_a_published_prerelease_for_this_commit_skips_builds(self):
        self.data[f"git/ref/tags/{TAG}"] = {"object": {"sha": SHA}}
        self.assertTrue(self.resolve()["should_build"])
        item = self.data[f"releases/tags/{TAG}"] = dict(draft=True, prerelease=True)
        self.assertTrue(self.resolve()["should_publish"])
        item["draft"] = False
        self.assertFalse(self.resolve()["should_build"])
        self.assertFalse(self.resolve()["should_publish"])
        item["prerelease"] = False
        with self.assertRaises(ValueError):
            self.resolve()

    def test_annotated_tag_points_to_the_same_nightly(self):
        self.data[f"git/ref/tags/{TAG}"] = {"object": {"type": "tag", "sha": "annotated"}}
        self.data["git/tags/annotated"] = {"object": {"sha": SHA}}
        self.data[f"releases/tags/{TAG}"] = dict(draft=False, prerelease=True)
        self.assertFalse(self.resolve()["should_build"])

    def test_collision_does_not_replace_an_unrelated_tag(self):
        self.data[f"git/ref/tags/{TAG}"] = {"object": {"sha": SHA[:7] + "0" * 33}}
        result = self.resolve()
        self.assertEqual(result["version"], SHA[:8])
        self.assertEqual(result["tag"], "nightly-" + SHA[:8])
        self.assertTrue(result["should_build"])

    def test_pr_builds_the_merge_without_release_access(self):
        for event in ("pull_request", "merge_group"):
            result = self.resolve(event, INPUT_PUBLISH="true", INPUT_VERSION="1.2.3")
            self.assertTrue(result["should_build"])
            self.assertFalse(result["should_publish"])
            self.assertEqual(result["version"], SHA[:7])
        self.lookup.assert_not_called()

    def test_tag_and_manual_releases_keep_their_version_policy(self):
        for tag, pre in (("v1.2.3", False), ("v1.2.3-rc.2", True)):
            result = self.resolve("push", GITHUB_REF_TYPE="tag", GITHUB_REF_NAME=tag)
            self.assertTrue(result["should_publish"])
            self.assertEqual(result["prerelease"], pre)
            self.assertEqual(result["arch_file"], f"kephal-{tag[1:].replace('-', '_')}-1-x86_64.pkg.tar.zst")
        self.assertFalse(self.resolve("workflow_dispatch", INPUT_PUBLISH="true")["should_publish"])
        preview = self.resolve("workflow_dispatch", INPUT_PUBLISH="true", INPUT_VERSION="V1.2.3",
                               INPUT_PRERELEASE="true")
        self.assertTrue(preview["should_publish"] and preview["prerelease"])
        self.assertEqual(preview["tag"], "v1.2.3")
        self.lookup.assert_not_called()

    def test_invalid_version_is_rejected_before_building(self):
        with self.assertRaises(ValueError):
            self.resolve("workflow_dispatch", INPUT_VERSION="1.2.3\nmore")


class LookupTest(unittest.TestCase):
    @patch.dict("os.environ", GITHUB_API_URL="https://example.invalid", GITHUB_REPOSITORY="example/app",
                GH_TOKEN="test")
    @patch("release.urlopen")
    def test_only_not_found_means_missing(self, request):
        for code in (403, 429, 500):
            request.side_effect = HTTPError("url", code, "", {}, None)
            with self.assertRaises(HTTPError):
                release.lookup("tag")
        request.side_effect = HTTPError("url", 404, "", {}, None)
        self.assertIsNone(release.lookup("tag"))


class MacPackagingTest(unittest.TestCase):
    root = Path(__file__).resolve().parents[2]

    def test_only_the_arm64_terminal_library_is_pinned_for_macos(self):
        pins = (self.root / "scripts/ghostty-vt.pin").read_text().splitlines()
        self.assertEqual([line.split()[0] for line in pins if line.startswith("darwin-")],
                         ["darwin-arm64"])

    def test_unsupported_mac_targets_fail_before_writing_output(self):
        package = self.root / "packaging/macos/package-macos.sh"
        deps = self.root / "packaging/macos/build-macos-deps.sh"
        gui = self.root / "scripts/build-gui-macos.sh"
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            for arch in ("amd64", "x86_64", "x64"):
                for command, options in (
                    ([package, "--arch", arch, "--no-dmg", output], {}),
                    ([package, "--no-dmg", output], {"KEPHAL_ARCH": arch}),
                    ([deps, "--arch", arch, "--prefix", output], {}),
                    ([gui, "--gui-only", output], {"KEPHAL_ZIG_TARGET": f"{arch}-macos"}),
                ):
                    with self.subTest(arch=arch, command=command):
                        result = subprocess.run(["bash", *command], cwd=tmp, capture_output=True, text=True,
                                                env={"HOME": tmp, "ZIG": "false", **options})
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("ARM64", result.stderr)
                        self.assertFalse(output.exists())


class RunnerHookTest(unittest.TestCase):
    def check_hook(self, allowed, **changes):
        env = dict(GITHUB_REPOSITORY="Viking602/Kephal", GITHUB_REPOSITORY_ID="1464764238",
                   GITHUB_ACTOR="Viking602", GITHUB_ACTOR_ID="27732503", GITHUB_TRIGGERING_ACTOR="Viking602",
                   GITHUB_EVENT_NAME="schedule", GITHUB_REF="refs/heads/main",
                   GITHUB_WORKFLOW_REF="Viking602/Kephal/.github/workflows/release.yml@refs/heads/main")
        env.update(changes)
        hook = Path(__file__).with_name("runner-owner-only.sh")
        result = subprocess.run(["bash", hook], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if allowed else 1, result.stdout + result.stderr)

    def test_owner_release_events(self):
        self.check_hook(True)
        self.check_hook(True, GITHUB_EVENT_NAME="push", GITHUB_REF="refs/tags/v1.2.3")
        self.check_hook(True, GITHUB_EVENT_NAME="workflow_dispatch")

    def test_only_the_owner_release_schedule_on_main_is_allowed(self):
        for field, value in (("GITHUB_REPOSITORY_ID", "42"), ("GITHUB_ACTOR_ID", "42"),
                             ("GITHUB_TRIGGERING_ACTOR", "someone-else"), ("GITHUB_REF", "refs/heads/dev"),
                             ("GITHUB_WORKFLOW_REF", "Viking602/Kephal/.github/workflows/ci.yml@refs/heads/main"),
                             ("GITHUB_EVENT_NAME", "merge_group")):
            with self.subTest(field=field):
                self.check_hook(False, **{field: value})


if __name__ == "__main__":
    unittest.main()
