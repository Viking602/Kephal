#!/usr/bin/env python3
"""Measure lazy forks, separate source edits or real Kephal builds in a disposable project.

Uses the committed HEAD only. Needs Git, tar, a local agenticFS-enabled Kephal
binary, and the pinned Zig compiler for --build. No model call, login or running daemon
is needed. Timings are observations, never pass/fail thresholds.
"""
import argparse
import concurrent.futures
import contextlib
import hashlib
import json
import math
import select
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import tempfile
import time


REPO = Path(__file__).resolve().parents[1]
ZIG_VERSION = (REPO / ".zigversion").read_text().strip()


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def report(event, **fields):
    print(json.dumps({"event": event, **fields}, ensure_ascii=False), flush=True)


def elapsed(start):
    return round(time.monotonic() - start, 3)


def disk_bytes(path):
    # du can count shared CoW blocks repeatedly. This is deliberately different
    # from APFS private size or the change in free space on the entire volume.
    return int(subprocess.check_output(["du", "-sk", path], text=True).split()[0]) * 1024


def private_file_bytes(root):
    """APFS private data only. Return None if the volume does not report it."""
    if platform.system() != "Darwin":
        return None
    import ctypes
    import struct

    # Darwin sys/attr.h. Request ATTR_CMN_RETURNED_ATTRS to confirm that
    # ATTR_CMNEXT_PRIVATESIZE is present even when its value is zero.
    private_size = 0x8
    attrs = ctypes.create_string_buffer(struct.pack("=HH5I", 5, 0, 0x80000000, 0, 0, 0, private_size))
    result = ctypes.create_string_buffer(32)
    getattrs = ctypes.CDLL(None).getattrlist
    total = 0
    for path in root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        # FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW
        if getattrs(os.fsencode(path), attrs, result, len(result), 0x21) != 0:
            return None
        length, _, _, _, _, supported, size = struct.unpack("=6IQ", result.raw)
        if length != len(result) or not (supported & private_size):
            return None
        total += size
    return total


class Fixture:
    def __init__(self, root, executable):
        self.root = root
        self.src = root / "project"
        self.data = root / "data"
        self.kephal = executable.resolve(strict=True)
        for path in (self.src, self.data, root / "home", root / "tmp"):
            path.mkdir(mode=0o700)
        self.env = {
            "HOME": str(root / "home"),
            "TMPDIR": str(root / "tmp"),
            "KEPHAL_DATA_DIR": str(self.data),
            "ZIG_GLOBAL_CACHE_DIR": str(root / "zig-global"),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "PATH": os.environ["PATH"],
            "SHELL": "/bin/sh",
            "LANG": "C",
        }
        self.thread = None

    def run(self, args, cwd=None, timeout=120, stdin=None):
        process = subprocess.run(
            args, env=self.env, cwd=cwd or self.root, text=True, capture_output=True, timeout=timeout, input=stdin
        )
        if process.returncode:
            raise RuntimeError(f"{args[0]} failed ({process.returncode})\n{process.stderr[-3000:]}")
        return process

    def seed(self, packed=False):
        archive = self.root / "source.tar"
        self.run(["git", "archive", f"--output={archive}", "HEAD"], REPO)
        self.run(["tar", "xf", archive], self.src)
        archive.unlink()
        git = ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"]
        self.run(git + ["init", "-q", "-b", "main"], self.src)
        self.run(git + ["add", "-f", "."], self.src)
        self.run(git + ["commit", "-qm", "baseline"], self.src)
        if packed:
            self.run(["git", "gc", "--quiet"], self.src)
        report("fixture", packed=packed, commit=self.run(["git", "rev-parse", "HEAD"], REPO).stdout.strip(),
               files=len(self.run(git + ["ls-files", "-z"], self.src).stdout.split("\0")) - 1)

    @contextlib.contextmanager
    def daemon(self):
        with (self.root / "daemon.log").open("a") as log:
            child = subprocess.Popen(
                [self.kephal, "daemon", "--data-dir", self.data, "--exit-with-parent"],
                cwd=self.root, env=self.env, stdin=subprocess.PIPE, stdout=log, stderr=log,
            )
            try:
                until = time.monotonic() + 20
                while True:
                    require(child.poll() is None, "isolated daemon exited before readiness")
                    try:
                        self.run([self.kephal, "ping", "--data-dir", self.data], timeout=3)
                        break
                    except (RuntimeError, subprocess.TimeoutExpired):
                        require(time.monotonic() < until, "isolated daemon did not respond")
                        time.sleep(0.05)
                yield
            finally:
                child.stdin.close()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.terminate()
                    try:
                        child.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()

    def rpc(self, method, **params):
        result = self.run([self.kephal, "ctl", "--data-dir", self.data, method, json.dumps(params)])
        return json.loads(result.stdout)

    def ws(self, action, body=None, *flags):
        args = [self.kephal, "workspace", "--data-dir", self.data, "--thread-id", self.thread, action]
        if body is not None:
            args.append(body if isinstance(body, str) else json.dumps(body))
        return json.loads(self.run(args + list(flags)).stdout)

    def open_project(self):
        project = self.rpc("project.open", Path=str(self.src), Name="agenticFS benchmark")
        self.thread = self.rpc("thread.create", ProjectID=project["ID"], WorkspaceMode="local",
                               Runtime="codex", PermissionMode="full-access")["ID"]
        require(self.rpc("agenticfs.configure", enabled=True)["control"]["enabled"], "global switch did not change")

    def first(self):
        """Time workspace new, including CLI startup and entry, before disk accounting."""
        self.open_project()
        store = self.data / "agenticfs"
        start = time.monotonic()
        first = self.ws("new")
        seconds = time.monotonic() - start
        require(first["backend"] == "agenticfs" and first["entered"], "wrong default backend")
        require(not list(store.glob("projects/*/runs/*")), "first workspace unexpectedly materialized")
        before = disk_bytes(store)
        report("protected_base", seconds=round(seconds, 4), du_bytes=before, private_file_bytes=private_file_bytes(store))
        return seconds, before

    def forks(self, count):
        _, before = self.first()
        store = self.data / "agenticfs"
        start = time.monotonic()
        for number in range(1, count):
            fork = self.ws("new", {"name": f"fork-{number}", "enter": False})
        status = self.ws("status")
        require(len(status["workspaces"]) == count, "missing forks")
        require(not list(store.glob("projects/*/runs/*")), "fork unexpectedly materialized")
        report("lazy_forks", additional=count - 1, seconds=elapsed(start),
               du_delta_bytes=disk_bytes(store) - before, runtime_directories=0)
        return fork["workspace_id"]

    def edits(self, chunked):
        # Use stdin to stay below platform-specific command-line limits.
        policy = self.ws("configure", {"chunk_large_files": chunked})["policy"]
        require(policy["chunk_large_files"] == chunked, "incorrect storage policy")
        path = "daemon/src/core/actor.zig"
        snapshot = self.ws("files", {"action": "read", "path": path})
        original = snapshot["content"]
        require(original.encode() == (self.src / path).read_bytes(), "bad source baseline")
        ids = [w["id"] for w in self.ws("status")["workspaces"]]
        store = self.data / "agenticfs"
        before = self.ws("maintain")
        prior_du = disk_bytes(store)
        roots = set()
        started = time.monotonic()
        for index, wid in enumerate(ids):
            selected = self.ws("switch", wid)["current"]
            require(selected["WorkspaceID"] == wid and not selected["Worktree"], "wrong branch")
            changes = [{"path": path, "expected_digest": snapshot["digest"],
                        "content": original + f"\n// branch {index:06d}\n"}]
            body = {"action": "edit", "ThreadID": self.thread, "WorkspaceToken": selected["WorkspaceToken"],
                    "revision": selected["WorkspaceRevision"], "changes": changes}
            reply = self.run([self.kephal, "ctl", "--data-dir", self.data, "agenticfs.files", "-"],
                             stdin=json.dumps(body))
            roots.add(json.loads(reply.stdout)["root"])
        seconds = elapsed(started)
        require(len(roots) == len(ids), "independent edits did not produce unique roots")
        require(not list(store.glob("projects/*/runs/*")), "edits unexpectedly materialized")
        after = self.ws("maintain")
        report("unique_edits", count=len(ids), chunked=chunked, seconds=seconds, source_bytes=len(original.encode()),
               packed_delta_bytes=after["packed_bytes"] - before["packed_bytes"],
               database_delta_bytes=after["database_bytes"] - before["database_bytes"],
               du_delta_bytes=disk_bytes(store) - prior_du, runtime_directories=0)
        if chunked:
            self.ws("configure", {"chunk_large_files": False})
        for index in {0, len(ids) - 1}:
            self.ws("switch", ids[index])
            read = self.ws("files", {"action": "read", "path": path})
            require(read["content"] == original + f"\n// branch {index:06d}\n", "wrong edited version")
        require(original.encode() == (self.src / path).read_bytes(), "main checkout changed")

    def activate(self, label, expect_existing=False):
        start = time.monotonic()
        view = self.ws("activate")
        profile = {"tool": "zig", "version": ZIG_VERSION, "mode": "Debug",
                   "target": f"{platform.machine()}-{platform.system()}", "inputs": "daemon-workspace-v1"}
        cache = self.ws("cache", {"profile": profile})
        require(cache["existing"] == expect_existing, "unexpected cache directory")
        view["bucket"] = Path(cache["path"])
        report(label, seconds=elapsed(start))
        return view

    def build(self, view, label, marker="", jobs=4):
        cwd = Path(view["Worktree"]) / "daemon"
        bucket = view["bucket"]
        out = self.root / f"out-{label}"
        start = time.monotonic()
        proc = self.run([
            "zig", "build", "install", "test-unit", "-Dtest-filter=workspace", "-Dlive-tests=true",
            f"-j{jobs}", "--summary", "all", "--test-timeout", "120s",
            "--cache-dir", bucket / "compile", "--pkg-dir", bucket / "packages", "--prefix", out,
        ], cwd, timeout=1200)
        seconds = elapsed(start)
        log = proc.stdout + proc.stderr
        program = out / "bin" / "kephal"
        version = self.run([program, "version"], cwd).stdout
        require((marker in version) if marker else ("afs-branch-" not in version), "wrong program")
        require(("workspace branch sentinel" in log) == bool(marker), "wrong test program")
        ran = re.findall(r"^\d+/\d+\s", log, re.MULTILINE)
        require(ran, "test runner did not report execution")
        digest = hashlib.sha256(program.read_bytes()).hexdigest()
        report(label, seconds=seconds, tests_started=len(ran), sha256=digest,
               sqlite_cached=bool(re.search(r"compile lib kephal_sqlite3 [^\n]* cached", log)))
        return digest

    def edit_marker(self, marker):
        version = f'pub const version: []const u8 = "{marker}";\n'
        main = (self.src / "daemon/src/main.zig").read_text()
        main += ('\ntest "workspace branch sentinel" {try std.testing.expectEqualStrings("'
                 + marker + '", version);}\n')
        changes = []
        for name, text in (("build_info.zig", version), ("main.zig", main)):
            path = "daemon/src/" + name
            read = self.ws("files", {"action": "read", "path": path})
            changes.append({"path": path, "expected_digest": read["digest"], "content": text})
        self.ws("files", {"action": "edit", "revision": read["revision"], "changes": changes})

    def exercise(self, count, build, edits, chunked, packed=False):
        self.seed(packed)
        with self.daemon():
            other = self.forks(count)
            if edits:
                self.edits(chunked)
            if not build:
                return
            a = self.activate("activate_A")
            original = self.build(a, "cold_A")
            require(original == self.build(a, "warm_A"), "warm binary changed")
            self.ws("switch", other)
            b = self.activate("activate_B")
            require(a["Worktree"] != b["Worktree"] and a["bucket"] != b["bucket"], "shared writer")
            self.edit_marker("afs-branch-B")
            with concurrent.futures.ThreadPoolExecutor(2) as pool:
                left = pool.submit(self.build, a, "parallel_A", "", 2)
                right = pool.submit(self.build, b, "parallel_B", "afs-branch-B", 3)
                unique = right.result()
                require(left.result() == original and unique != original, "branch contamination")
            tracked = Path(b["Worktree"]) / "third_party/sqlite3/sqlite3.c"
            stamp = tracked.stat()
            start = time.monotonic()
            result = self.ws("suspend", {"keep_sources": True}, "--exclusive")["result"]
            require(result["workspace"]["kept_sources"], "check retained_reason and unknown outputs")
            report("suspend_kept", seconds=elapsed(start), idle_bytes=self.ws("status")["cache"]["idle_bytes"])
        with self.daemon():
            resumed = self.activate("resume_kept", True)
            require(b["WorkspaceToken"] != resumed["WorkspaceToken"], "old lease reused")
            require(resumed["Worktree"] == b["Worktree"], "path changed")
            require(unique == self.build(resumed, "kept_B", "afs-branch-B"), "restored program changed")
            self.ws("suspend", {"keep_sources": True}, "--exclusive")
            self.edit_marker("afs-branch-B2")
            edited = self.activate("resume_edited", True)
            current = tracked.stat()
            require(stamp.st_ino == current.st_ino and stamp.st_mtime_ns == current.st_mtime_ns,
                    "untouched source was recreated")
            changed = self.build(edited, "edited_B", "afs-branch-B2")
            require(unique != changed, "stale program")
            # Use the exact same B2 tree for both suspension modes. Separate
            # activation, source removal and compilation in the output.
            start = time.monotonic()
            kept = self.ws("suspend", {"keep_sources": True}, "--exclusive")["result"]
            require(kept["workspace"]["kept_sources"], "could not keep B2")
            report("suspend_kept_B2", seconds=elapsed(start))
            hot = self.activate("resume_kept_B2", True)
            require(hot["WorkspaceRoot"] == edited["WorkspaceRoot"], "kept B2 source changed")
            require(changed == self.build(hot, "kept_B2", "afs-branch-B2"), "hot B2 program changed")
            start = time.monotonic()
            cold = self.ws("suspend", {}, "--exclusive")["result"]
            require(cold["workspace"]["state"] == "suspended", "source release blocked")
            require(cold["released_source_bytes"] > 0 and not tracked.exists(), "source was kept")
            report("suspend_cold", seconds=elapsed(start), logical_source_bytes_released=cold["released_source_bytes"])
            restored = self.activate("resume_cold", True)
            require(restored["WorkspaceRoot"] == hot["WorkspaceRoot"], "restored B2 source changed")
            require(restored["Worktree"] == hot["Worktree"] and restored["bucket"] == hot["bucket"],
                    "suspension changed project or cache path")
            rebuilt = self.build(restored, "restored_B2", "afs-branch-B2")
            report("compare_B2", same_source_root=True, same_binary=changed == rebuilt)
            back = self.ws("switch", a["WorkspaceID"])["current"]
            require(back["Worktree"] == a["Worktree"], "wrong checkout after switch")
            require(original == self.build(a, "return_A"), "original program changed")


def summary(name, values):
    ms = sorted(1000 * x for x in values)
    report(name, runs=len(ms), median_ms=round(statistics.median(ms), 2),
           p95_ms=round(ms[math.ceil(0.95 * len(ms)) - 1], 2), max_ms=round(ms[-1], 2))


@contextlib.contextmanager
def bridge(fixture, token=""):
    """Connected stdio bridge. A switch always needs a fresh binding."""
    env = dict(fixture.env, KEPHAL_THREAD_ID=fixture.thread, KEPHAL_WORKSPACE_BINDING=token,
               KEPHAL_WORKSPACE_TOKEN=os.urandom(32).hex())
    with subprocess.Popen([fixture.kephal, "mcp", "--data-dir", fixture.data, "--thread-id", fixture.thread],
                          cwd=fixture.root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
        counter = 0

        def call(name, **args):
            nonlocal counter
            counter += 1
            method = "tools/call" if name else "initialize"
            params = {"name": "workspace_" + name, "arguments": args} if name else {}
            data = json.dumps({"jsonrpc": "2.0", "id": counter, "method": method, "params": params})
            start = time.monotonic()
            child.stdin.write(data + "\n")
            child.stdin.flush()
            require(select.select([child.stdout], [], [], 60)[0], "MCP timeout")
            result = json.loads(child.stdout.readline())["result"]
            if name:
                result = json.loads(result["content"][0]["text"])
                require("message" not in result, str(result)[:500])
            return result, time.monotonic() - start

        try:
            call("")
            yield call
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                child.kill()


def native_runs(fixture, count, plain, clone=True):
    """Time branch, preview and publication separately from preparation and verification."""
    args = {}
    index = fixture.src / ".git" / "index"
    if plain:
        paths = fixture.run(["git", "ls-files", "-z"], fixture.src).stdout.split("\0")[:-1]
        shutil.rmtree(fixture.src / ".git")
        args["import_files"] = paths
        empty = fixture.root / "empty-path"
        empty.mkdir()
        fixture.env["PATH"] = str(empty)
    with fixture.daemon():
        fixture.open_project()
        if not clone:
            fixture.ws("configure", {"native_clone": False})
        prior = None if plain else index.read_bytes()
        with bridge(fixture) as call:
            first, seconds = call("new", **args)
        require(first["entered"] and first["current"]["WorkspaceFormat"] == "native_v2", "wrong backend")
        store = fixture.data / "agenticfs"
        require(not list(store.glob("projects/*/runs/*")), "first workspace materialized")
        report("native_first", plain=plain, clone=clone, ms=round(seconds * 1000, 2),
               private_file_bytes=private_file_bytes(store))
        if count == 0:
            return seconds
        forks, previews, writes = [], [], []
        token = first["current"]["WorkspaceToken"]
        for _ in range(count):
            with bridge(fixture, token) as call:
                branch, seconds = call("new")
            require(branch["entered"] and not branch["current"]["Worktree"], "fork materialized")
            token = branch["current"]["WorkspaceToken"]
            forks.append(seconds)
        summary("mcp_fork_and_enter", forks)
        require(not list(store.glob("projects/*/runs/*")), "unexpected checkout")
        fixture.ws("switch", first["workspace_id"])
        token = fixture.ws("status")["workspace_token"]
        name = "daemon/src/build_info.zig"
        other = fixture.src / "README.md"
        unrelated = other.read_bytes() + b"\nlocal edits\n"
        other.write_bytes(unrelated)
        with bridge(fixture, token) as call:
            for i in range(count):
                f, _ = call("files", action="read", path=name)
                data = f["content"] + f"\n// branch edit {i}\n"
                call("files", action="edit", revision=f["revision"],
                     changes=[dict(path=name, content=data, expected_digest=f["digest"])])
                preview, seconds = call("preview", target="main", require_validation=False)
                require(preview["clean"] and preview["changes"] == [name], "bad plan")
                previews.append(seconds)
                require((fixture.src / name).read_bytes() == f["content"].encode(), "preview wrote to target")
                result, seconds = call("apply", candidate_id=preview["id"], confirm=True)
                require(result["changed"] == 1 and (fixture.src / name).read_bytes() == data.encode(), "bad apply")
                writes.append(seconds)
        summary("mcp_preview_other_dirty", previews)
        summary("mcp_apply_unverified", writes)
        require(other.read_bytes() == unrelated and (plain or index.read_bytes() == prior), "unexpected local change")
        start = time.monotonic()
        active = fixture.ws("activate")
        seconds = time.monotonic() - start
        require(not (Path(active["Worktree"]) / ".git").exists(), "native checkout has Git state")
        report("activate_cli", ms=round(seconds * 1000, 2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kephal", type=Path, default=REPO / "bin/kephal")
    parser.add_argument("--count", type=int, default=100, help="total number of workspaces (minimum 2)")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--native-runs", type=int, metavar="N", help="sample N MCP forks, previews and unverified writes")
    mode.add_argument("--native-first-runs", type=int, metavar="N", help="measure first workspace_new calls with fresh projects and daemons")
    parser.add_argument("--folder", action="store_true", help="use approved files and no Git in PATH for native benchmarks")
    parser.add_argument("--no-clone", action="store_true", help="disable native clones for native benchmarks")
    mode.add_argument("--first-runs", type=int, metavar="N",
                      help="measure first creation N times, each with a fresh project, store and daemon")
    parser.add_argument("--packed", action="store_true", help="run git gc in the disposable source before measuring")
    mode.add_argument("--build", action="store_true", help="also compile and test the daemon")
    mode.add_argument("--edits", action="store_true", help="edit a large file once in each branch")
    parser.add_argument("--chunked", action="store_true", help="measure --edits with content-defined chunks")
    args = parser.parse_args()
    if args.native_first_runs is not None and args.native_first_runs < 1:
        parser.error("--native-first-runs must be at least 1")
    if (args.folder or args.no_clone) and not (args.native_runs or args.native_first_runs):
        parser.error("--folder and --no-clone require --native-runs or --native-first-runs")
    if args.folder and args.packed:
        parser.error("--folder and --packed cannot be combined")
    if args.native_runs is not None and args.native_runs < 1:
        parser.error("--native-runs must be at least 1")
    if args.first_runs is not None and args.first_runs < 1:
        parser.error("--first-runs must be at least 1")
    if args.chunked and not args.edits:
        parser.error("--chunked requires --edits")
    if args.count < 2:
        parser.error("--count must be at least 2")
    if not args.kephal.is_file():
        parser.error("supply a built Kephal daemon using --kephal")
    if platform.system() not in ("Darwin", "Linux"):
        parser.error("this benchmark currently requires macOS or Linux")
    for name in ("git", "tar", "du") + (("zig",) if args.build else ()):
        if not shutil.which(name):
            parser.error(f"missing {name}")
    if args.native_runs or args.native_first_runs:
        samples = []
        for _ in range(args.native_first_runs or 1):
            with tempfile.TemporaryDirectory(prefix="afs.", dir="/tmp") as tmp:
                fixture = Fixture(Path(tmp).resolve(), args.kephal)
                fixture.seed(args.packed)
                first = native_runs(fixture, args.native_runs or 0, args.folder, not args.no_clone)
                if first is not None:
                    samples.append(first)
        if samples:
            summary("mcp_first_create_and_enter", samples)
        return
    if args.first_runs:
        samples = []
        for _ in range(args.first_runs):
            with tempfile.TemporaryDirectory(prefix="afs.", dir="/tmp") as tmp:
                fixture = Fixture(Path(tmp).resolve(), args.kephal)
                fixture.seed(args.packed)
                with fixture.daemon():
                    seconds, _ = fixture.first()
                    samples.append(seconds * 1000)
        report("first_create", runs=len(samples), packed=args.packed, median_ms=round(statistics.median(samples), 2),
               min_ms=round(min(samples), 2), max_ms=round(max(samples), 2))
        return
    with tempfile.TemporaryDirectory(prefix="afs.", dir="/tmp") as tmp:
        fixture = Fixture(Path(tmp).resolve(), args.kephal)
        if args.build:
            require(fixture.run(["zig", "version"]).stdout.strip() == ZIG_VERSION, f"need Zig {ZIG_VERSION}")
        fixture.exercise(args.count, args.build, args.edits, args.chunked, args.packed)


if __name__ == "__main__":
    main()
