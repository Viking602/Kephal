"""Decide whether an unsigned CI check needs a Mac, using the proposed merge."""

import json
import os
from pathlib import Path
import re
import subprocess


# Shared build inputs and ABI boundaries consumed by the Mac app and its helpers.
MAC_INPUTS = {
    ".zigversion", ".github/actions/setup-zig/action.yml",
    "scripts/fetch-ghostty-vt.sh", "scripts/ghostty-vt.pin",
    "gui/src/platform/mod.zig", "gui/src/platform/large_allocator.zig",
    "gui/src/gpu/draw_types.zig", "gui/src/gpu/renderer_common.zig",
    "browser-engine/src/cef_types.zig",
}
MAC_PATH = re.compile(r"(?:^|[./_-])(?:macos|mac|darwin|appkit|cocoa)(?:[./_-]|$)", re.I)
MAC_CODE = re.compile(rb"macos|darwin|__APPLE__|appkit|cocoa|core(graphics|text|animation|foundation)|"
                      rb"quartzcore|iosurface|\.framework\b|objc_msgSend|\bNSWindow\b|"
                      rb"pub const engine_revision|namespace-profile-vk-mac|"
                      rb"\b(codesign|notarytool|xcrun|hdiutil|brew)\b", re.I)


def native_input(path):
    p = Path(path)
    if p.suffix.lower() in (".md", ".rst") or path.startswith("docs/"):
        return False
    if path in MAC_INPUTS or path.startswith(("packaging/macos/", "gui/src/gpu/ca_")):
        return True
    if p.name in ("build.zig", "build.zig.zon"):
        return not path.startswith("installer/")
    return bool(MAC_PATH.search(path)) or p.suffix.lower() in (
        ".m", ".mm", ".swift", ".icns", ".entitlements", ".plist",
    )


def macos_required(base, head):
    if not base or not base.strip("0"):
        return True
    # Comparing the base to the merge tree covers force-pushes and the entire PR.
    # Report both sides of a rename. Do not depend on a truncated API file list.
    diff = ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-renames"]
    names = subprocess.check_output([*diff, "--name-only", "-z", base, head, "--"])
    if any(native_input(os.fsdecode(name)) for name in names.split(b"\0") if name):
        return True
    # Catch platform branches in otherwise portable code without treating every
    # edit in a mixed source file as a Mac change.
    patch = subprocess.check_output([
        *diff, "--unified=3", base, head, "--", "*.zig", "*.h", "*.c", "*.cpp",
        ".github/workflows/ci.yml", ".github/workflows/release.yml", ":(exclude)docs/**",
    ])
    return any(line.startswith((b"+", b"-", b" ")) and MAC_CODE.search(line)
               for line in patch.splitlines())


def required_for(event, payload, head):
    if event == "pull_request":
        base = payload.get("pull_request", {}).get("base", {}).get("sha")
    elif event == "merge_group":
        base = payload.get("merge_group", {}).get("base_sha")
    elif event == "push" and payload.get("ref") == "refs/heads/main":
        base = payload.get("before")
    else:
        # Manual runs, release tags and nightlies always build all platforms.
        return True
    try:
        return macos_required(base, head)
    except subprocess.CalledProcessError:
        # A shallow checkout or force-push can leave the base unavailable.
        print("::warning::Unable to compare the proposed tree. Running macOS checks.")
        return True


if __name__ == "__main__":
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as f:
        payload = json.load(f)
    needed = required_for(os.environ["GITHUB_EVENT_NAME"], payload, os.environ["GITHUB_SHA"])
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as f:
        print(f"macos_required={str(needed).lower()}", file=f)
    print(f"macOS required: {needed}")
