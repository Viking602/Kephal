"""Resolve the version and decide whether to run the release packaging matrix."""

import json
import os
import re
from urllib.error import HTTPError
from urllib.request import Request, urlopen


def lookup(path):
    url = f"{os.environ['GITHUB_API_URL']}/repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    request = Request(url, headers={"Authorization": f"Bearer {os.environ['GH_TOKEN']}"})
    try:
        with urlopen(request, timeout=30) as response:
            return json.load(response)
    except HTTPError as error:
        if error.code != 404:
            raise
        return None


def nightly(sha):
    # GitHub creates a lightweight tag when the draft with its assets goes live.
    # A tag alone cannot prove a successful publication. Check the full commit
    # and lengthen the abbreviation if another commit uses the same prefix.
    for length in range(7, len(sha) + 1):
        version = sha[:length]
        tag = f"nightly-{version}"
        ref = lookup(f"git/ref/tags/{tag}")
        if ref is None:
            return version, True
        if ref["object"].get("type") == "tag":
            ref = lookup(f"git/tags/{ref['object']['sha']}")
        if ref["object"]["sha"] != sha:
            continue
        release = lookup(f"releases/tags/{tag}")
        if release is None or release["draft"]:
            return version, True
        if not release["prerelease"]:
            raise ValueError(f"Refusing to replace a non-nightly release at {tag}")
        return version, False
    raise ValueError(f"No unused nightly tag for {sha}")


def metadata(env):
    event = env["GITHUB_EVENT_NAME"]
    sha = env["GITHUB_SHA"]
    build = True
    publish = False
    prerelease = True
    if event == "schedule":
        version, build = nightly(sha)
        tag = f"nightly-{version}"
        publish = build
    elif event in ("pull_request", "merge_group"):
        # GITHUB_SHA is the proposed merge, not the contributor's branch tip.
        version = sha[:7]
        tag = f"nightly-{version}"
    elif event == "push" and env["GITHUB_REF_TYPE"] == "tag":
        tag = env["GITHUB_REF_NAME"]
        version = tag.removeprefix("v")
        prerelease = "-" in version
        publish = True
    elif event == "workflow_dispatch":
        raw = env.get("INPUT_VERSION", "").strip().removeprefix("v").removeprefix("V")
        version = raw or f"1.0.0-dev.{sha[:7]}"
        tag = f"v{version}"
        publish = bool(raw) and env.get("INPUT_PUBLISH") == "true"
        prerelease = "-" in version or env.get("INPUT_PRERELEASE") == "true"
    else:
        raise ValueError(f"Unsupported release event: {event}")

    if not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z._+-]*", version):
        raise ValueError("Invalid release version")
    name = "kephal-nightly" if tag.startswith("nightly-") else "kephal"
    arch_file = f"{name}-{version.replace('-', '_')}-1-x86_64.pkg.tar.zst"
    return dict(tag=tag, version=version, arch_file=arch_file,
                prerelease=prerelease, should_build=build, should_publish=publish)


if __name__ == "__main__":
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        for key, value in metadata(os.environ).items():
            line = f"{key}={str(value).lower() if isinstance(value, bool) else value}"
            print(line)
            print(line, file=output)
