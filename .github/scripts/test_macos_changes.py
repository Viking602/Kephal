"""Exercise the Mac build filter on real Git trees without network access."""

from pathlib import Path
import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from macos_changes import macos_required, native_input, required_for


class MacChangesTest(unittest.TestCase):
    def test_mac_inputs(self):
        for path in (".zigversion", ".github/actions/setup-zig/action.yml",
                     "packaging/macos/package-macos.sh", "scripts/build-gui-macos.sh",
                     ".github/workflows/macos-queue.yml", "gui/src/gpu/ca_surface.zig",
                     "gui/src/platform/macos.m", "daemon/src/cua/mac_install.zig",
                     "shared/build.zig.zon", "gui/build.zig", "scripts/ghostty-vt.pin",
                     "gui/src/gpu/draw_types.zig", "src/platform/darwin/file.zig"):
            with self.subTest(path=path):
                self.assertTrue(native_input(path))
        for path in ("docs/macos.md", "packaging/macos/README.md", "gui/src/views/workbench/chat.zig",
                     "installer/build.zig", "gui/src/platform/windows.zig", ".github/scripts/runner-owner-only.sh",
                     "packaging/linux/package-linux.sh", "daemon/src/core/actor.zig"):
            with self.subTest(path=path):
                self.assertFalse(native_input(path))

    @patch("macos_changes.macos_required", return_value=False)
    def test_events_use_the_proposed_tree(self, detect):
        for event, data in (("pull_request", {"pull_request": {"base": {"sha": "base"}}}),
                            ("merge_group", {"merge_group": {"base_sha": "base"}}),
                            ("push", {"ref": "refs/heads/main", "before": "base"})):
            self.assertFalse(required_for(event, data, "merge"))
            detect.assert_called_once_with("base", "merge")
            detect.reset_mock()
        for event in ("schedule", "workflow_dispatch", "push"):
            self.assertTrue(required_for(event, {"ref": "refs/tags/v1.2.3"}, "release"))
        detect.assert_not_called()

    @patch("macos_changes.subprocess.check_output", side_effect=subprocess.CalledProcessError(128, "git diff"))
    @patch("builtins.print")
    def test_missing_base_does_not_silently_skip_the_mac(self, warning, _):
        self.assertTrue(required_for("push", {"ref": "refs/heads/main", "before": "missing"}, "head"))
        self.assertTrue(required_for("pull_request", {}, "head"))
        warning.assert_called_once()

    def test_git_diff(self):
        def git(*args):
            return subprocess.check_output(["git", *args], text=True).strip()

        def commit():
            git("add", "-A")
            git("-c", "user.name=Test", "-c", "user.email=test@example.org",
                "-c", "commit.gpgsign=false", "commit", "-qm", "test")
            return git("rev-parse", "HEAD")

        home = os.getcwd()
        with tempfile.TemporaryDirectory() as tree:
            os.chdir(tree)
            try:
                git("init", "-q")
                mixed = Path("mixed.zig")
                content = "if (os == .macos) {\n    apple();\n}\n" + "// other\n" * 20
                mixed.write_text(content)
                Path("macos.zig").write_text("native();")
                first = commit()
                mixed.write_text(content + "portable();\n")
                Path("macos.md").write_text("macOS")
                portable = commit()
                self.assertFalse(macos_required(first, portable))
                mixed.write_text(content.replace("apple();", "changed();"))
                changed = commit()
                self.assertTrue(macos_required(portable, changed))
                mixed.write_text("portable();\n")
                deleted = commit()
                self.assertTrue(macos_required(changed, deleted))
                Path("macos.zig").rename("ordinary.zig")
                renamed = commit()
                self.assertTrue(macos_required(deleted, renamed))
                self.assertTrue(macos_required("0" * 40, renamed))
                workflow = Path(".github/workflows/ci.yml")
                workflow.parent.mkdir(parents=True)
                workflow.write_text("runs-on: ubuntu-latest\n")
                linux = commit()
                self.assertFalse(macos_required(renamed, linux))
                workflow.write_text("runs-on: macos-15\n")
                self.assertTrue(macos_required(linux, commit()))
                workflow.write_text("runs-on: namespace-profile-vk-mac\n")
                self.assertTrue(macos_required(linux, commit()))
            finally:
                os.chdir(home)


if __name__ == "__main__":
    unittest.main()
