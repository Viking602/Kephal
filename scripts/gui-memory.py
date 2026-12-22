#!/usr/bin/env python3
"""Prepare an isolated GUI workload or sample an already running GUI process."""

import argparse
import ctypes as ct
import json
import statistics
import struct
import sys
import tempfile
import time
from pathlib import Path


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()


def fixture(scenario):
    # Use a fresh directory even on repeat runs. A GUI writes preferences on exit.
    root = Path(tempfile.mkdtemp(prefix="kephal-memory-"))
    live = scenario == "live"
    if live:
        scenario = "running"
    active = scenario in ("running", "report", "generated", "table", "large-table")
    size = (2368, 1280) if active else (1440, 900)
    prefs = dict(Project="p", Thread="t", WindowWidth=size[0], WindowHeight=size[1],
                 WindowMaximized=False, WindowCustomSize=True, WindowDPI=96,
                 CloseToTray=False, ShowWorkspace=False, Surface="desktop", Language="en")
    state = "running" if active else "completed"
    started = "2026-12-15T12:00:00Z"
    user = dict(ID="request", Seq=1, Kind="user", RunID="run", Runtime="codex",
                Text="Review these reports, include test details per package.",
                Status="completed", StartedAt=started)
    if scenario in ("code", "generated"):
        count = 5000 if scenario == "code" else 45056
        body = "```zig\n" + "".join(
            f"const result_{i} = lookup({i}, entries[{i}], .strict); // measured output\n"
            for i in range(count)) + "```\n"
    elif scenario in ("table", "large-table"):
        count = 4096 if scenario == "table" else 32768
        body = ("| Module | Result | Cases | Time | Stage | Build |\n"
                "|:---|:---|---:|---:|:---|---:|\n") + "".join(
            f"| `pkg_{i}` | **passed** | {i % 55 + 1} | {i % 227} ms | test | {10000 + i} |\n"
            for i in range(count))
    elif scenario == "report":
        count = 45056
        body = "".join(
            f"**suite-{i}** passed `case_{i}` with **24 checks** in {i % 228} ms.\n\n"
            for i in range(count))
    else:
        count = {"running": 12288, "long": 24576, "medium": 4096}[scenario]
        body = "".join(
            f"Record {i} describes a workspace update with a **summary** and a short review. "
            f"At step {i} the tests completed and the review notes were added to the log.\n\n"
            for i in range(count))
    reply = dict(ID="reply", Seq=2, Kind="assistant", RunID="run", Runtime="codex",
                 Text=body, Status=state, StartedAt=started)
    unit = "lines" if scenario in ("code", "generated") else "paragraphs"
    if scenario in ("table", "large-table"):
        unit = "table rows"
    data = encode(dict(
        Projects=[dict(ID="p", Name="Memory lab", Path=str(root))],
        Threads=[dict(ID="t", ProjectID="p", Runtime="codex",
                      Title=f"Memory benchmark {count} {unit}")],
        Runs=[dict(ID="run", ThreadID="t", ProjectID="p", State=state,
                   Runtime="codex", StartedAt=started)],
        Timeline=[user, reply], CutoffSeq=3))
    # Mirror desktop/bootstrap_cache.zig with one thread ID and no optional sections.
    if len(data) > 4 * 1024 * 1024:
        raise ValueError("snapshot exceeds bootstrap cache limit")
    header = struct.pack("<4s4I", b"KBC1", 1, len(data), 0, 0)
    (root / "layout.json").write_bytes(encode(prefs))
    (root / "ui-bootstrap-cache.bin").write_bytes(header + b"t" + data)
    if live:
        # A reply after the command makes each update replace a non-final row.
        command = dict(ID="command", Seq=3, Kind="tool", RunID="run", Runtime="codex",
                       Title="Shell test batch 0", Status="running", Text="zig build test",
                       OutputTail="Starting command")
        note = dict(ID="update", Seq=4, Kind="assistant", RunID="run", Runtime="codex",
                    Status="running", Text="Live memory replay running. Waiting for the rest of the checks to finish.")
        (root / "memory-replay.json").write_bytes(encode([user, reply, command, note]))
    print(root)


def windows(pid):
    from ctypes import wintypes as wt

    class Counters(ct.Structure):
        # PROCESS_MEMORY_COUNTERS_EX2 extends EX by two SIZE_T fields.
        _fields_ = [("cb", wt.DWORD), ("faults", wt.DWORD)] + [
            (field, ct.c_size_t) for field in (
                "peak_ws", "ws", "peak_paged", "paged", "peak_nonpaged", "nonpaged",
                "pagefile", "peak_pagefile", "commit", "private_ws", "shared_commit")]

    k = ct.WinDLL("kernel32", use_last_error=True)
    k.OpenProcess.restype = wt.HANDLE
    k.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    k.CloseHandle.argtypes = [wt.HANDLE]
    k.K32GetProcessMemoryInfo.argtypes = [wt.HANDLE, ct.POINTER(Counters), wt.DWORD]
    handle = k.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not handle:
        raise ct.WinError(ct.get_last_error())
    try:
        m = Counters()
        if not k.K32GetProcessMemoryInfo(handle, ct.byref(m), ct.sizeof(m)):
            raise ct.WinError(ct.get_last_error())
        result = dict(working_set=m.ws, peak_working_set=m.peak_ws, private_commit=m.commit)
        if m.private_ws:
            result["private_working_set"] = m.private_ws
        return result
    finally:
        k.CloseHandle(handle)


def macos(pid):
    # Darwin sys/resource.h, struct rusage_info_v0. Use the same footprint field
    # as platform/macos.m. RSS and footprint account for shared pages differently.
    class Usage(ct.Structure):
        _fields_ = [("uuid", ct.c_uint8 * 16)] + [
            (field, ct.c_uint64) for field in (
                "user_time", "system_time", "idle_wakeups", "interrupt_wakeups",
                "pageins", "wired", "resident", "footprint", "start", "exit")]

    get_usage = ct.CDLL(None, use_errno=True).proc_pid_rusage
    get_usage.argtypes = [ct.c_int, ct.c_int, ct.POINTER(Usage)]
    usage = Usage()
    if get_usage(pid, 0, ct.byref(usage)) != 0:
        raise OSError(ct.get_errno(), "proc_pid_rusage failed")
    return dict(physical_footprint=usage.footprint, rss=usage.resident)


def linux(pid):
    keys = {"VmRSS": "rss", "VmHWM": "peak_rss", "RssAnon": "anonymous_rss"}
    fields = {}
    for line in Path(f"/proc/{pid}/status").read_text(errors="replace").splitlines():
        name, _, value = line.partition(":")
        if name in keys:
            fields[keys[name]] = int(value.split()[0]) * 1024
    if "rss" not in fields:
        raise RuntimeError("process has no RSS")
    return fields


def sample(pid, seconds, live=None):
    read = {"linux": linux, "darwin": macos, "win32": windows}[sys.platform]
    start = time.monotonic()
    samples = []
    checkpoints = []
    finish = None
    sent = -1
    while True:
        if live:
            text = (live / "memory-progress.txt").read_text(encoding="ascii").strip()
            if text:
                sent = int(text)
        samples.append(read(pid))
        elapsed = time.monotonic() - start
        if live and sent >= 0 and (not checkpoints or sent > checkpoints[-1]["updates"]):
            checkpoints.append(dict(updates=sent, seconds=round(elapsed, 2), **{
                name: round(value / 1048576, 2) for name, value in samples[-1].items()}))
            if sent == 8192:
                finish = elapsed + 4
        if finish is not None and elapsed >= finish:
            break
        if elapsed >= seconds:
            if live:
                raise TimeoutError(f"replay stopped at {sent} updates or timed out")
            break
        time.sleep(0.25)
    metrics = {}
    for name in sorted(set.intersection(*(set(s) for s in samples))):
        values = [s[name] for s in samples]
        metrics[name] = dict(
            median_last_12_mib=round(statistics.median(values[-12:]) / 1048576, 2),
            max_mib=round(max(values) / 1048576, 2))
    result = dict(platform=sys.platform, pid=pid, samples=len(samples),
                  seconds=round(time.monotonic() - start, 2), metrics=metrics)
    if live:
        result["checkpoints_mib"] = checkpoints
    print(json.dumps(result, indent=2))


def compare(before, after):
    # json.loads(bytes) handles UTF-8 and Windows PowerShell's UTF-16 output.
    old, new = (json.loads(path.read_bytes()) for path in (before, after))
    if old["platform"] != new["platform"]:
        raise ValueError("compare two builds on the same platform")
    metric = {"linux": "rss", "darwin": "physical_footprint", "win32": "working_set"}[old["platform"]]
    counts = [record.get("checkpoints_mib", [{}])[-1].get("updates") for record in (old, new)]
    if counts[0] != counts[1] or counts[0] not in (None, 8192):
        raise ValueError("use matching workloads and complete both replays")
    initial, final = (record["metrics"][metric]["median_last_12_mib"] for record in (old, new))
    if min(initial, final) <= 0:
        raise ValueError("missing process memory reading")
    print(json.dumps(dict(platform=old["platform"], metric=metric, updates=counts[0],
                          before_mib=initial, after_mib=final, factor=round(initial / final, 2),
                          reduction_percent=round(100 * (1 - final / initial), 2)), indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("fixture", help="print the path to a fresh isolated data directory")
    create.add_argument("scenario", choices=(
        "running", "live", "long", "medium", "code", "report", "generated", "table", "large-table"))
    measure = commands.add_parser("sample", help="sample one PID every 250 ms")
    measure.add_argument("pid", type=int)
    measure.add_argument("--seconds", type=int, help="sample for 16 s by default, or limit live replay to 1200 s")
    measure.add_argument("--live", type=Path, help="wait for the replay in this fixture directory")
    diff = commands.add_parser("compare", help="compare two samples of the same workload on one machine")
    diff.add_argument("before", type=Path)
    diff.add_argument("after", type=Path)
    args = parser.parse_args()
    if args.command == "fixture":
        fixture(args.scenario)
    elif args.command == "compare":
        try:
            compare(args.before, args.after)
        except (OSError, ValueError, KeyError, IndexError, TypeError) as exc:
            parser.error(str(exc))
    elif not 0 < args.pid <= 0x7fffffff or (args.seconds is not None and args.seconds < 1):
        parser.error("specify a positive PID and at least one second")
    else:
        sample(args.pid, args.seconds or (1200 if args.live else 16), args.live)
