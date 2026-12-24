#!/usr/bin/env python3
"""Prepare an isolated GUI workload or sample an already running GUI process."""

import argparse
import ctypes as ct
import functools
import json
import math
import statistics
import struct
import sys
import tempfile
import time
from pathlib import Path


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()


def fixture(scenario, bounds=None):
    # Use a fresh directory even on repeat runs. A GUI writes preferences on exit.
    root = Path(tempfile.mkdtemp(prefix="kephal-memory-"))
    growing_reply = scenario == "live-reply"
    file_tree = scenario in ("live-files", "live-reply", "live-mixed", "live-images")
    live = scenario == "live" or file_tree
    if live:
        (root / "memory-fixture.txt").write_text(scenario, encoding="ascii")
        scenario = {"live-mixed": "mixed", "live-images": "images"}.get(scenario, "running")
    active = live or scenario in ("running", "report", "generated", "table", "large-table")
    size = (2368, 1280) if active else (1440, 900)
    prefs = dict(Project="p", Thread="t", WindowWidth=size[0], WindowHeight=size[1],
                 WindowMaximized=False, WindowCustomSize=True, WindowDPI=96,
                 CloseToTray=False, ShowWorkspace=False, Surface="desktop", Language="en")
    if bounds:
        x, y, width, height, dpi = bounds
        prefs.update(WindowX=x, WindowY=y, WindowWidth=width, WindowHeight=height, WindowDPI=dpi)
    if file_tree:
        prefs.update(LayoutVersion=4, ShowWorkspace=True, WorkspacePage=0, Main=61)
        names = [f"state_row_{i:04}.zig" for i in range(140)]
        (root / "memory-files.json").write_bytes(encode([
            dict(Name=name, Path=name, Directory=False) for name in names]))
    state = "running" if active else "completed"
    started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    user = dict(ID="request", Seq=1, Kind="user", RunID="run", Runtime="codex",
                Text="Review these reports, include test details per package.",
                Status="completed", StartedAt=started)
    if scenario == "images":
        # Keep the thumbnail outside the initial viewport. A short upward
        # gesture first decodes it, then moves it behind the header glass.
        icon = Path(__file__).resolve().parents[1] / "packaging/windows/kephal-notify.png"
        (root / "badge.png").write_bytes(icon.read_bytes())
        paragraphs = "".join(
            f"检查第 {i} 段滚动时的折行和下方附件。 Preview `guide.zig` {i}.\n\n" for i in range(6))
        preview = "**海报预览** 🌿 固定尺寸 256 × 256\n\n![icon](badge.png)\n\n"
        body = paragraphs * 120 + preview + paragraphs * 10
        count = body.count("\n\n")
    elif scenario == "mixed":
        # Each header crosses the prefetch boundary. Light FireFly uses
        # a clipped horizontal Oklab gradient for these code cards.
        prefs.update(Theme="spring-missive", Appearance="light")
        count = 768
        body = "".join(
            f"### 列表更新 {i}\n\n- **路径** `gui/src/main.zig`\n- 新增 {i} 行\n\n"
            f"```zig\nconst value = {i}; // 检查换行和滚动\n```\n\n"
            f"| Key | Value |\n| :--- | ---: |\n| index | {i} |\n| test | ✅ |\n\n"
            for i in range(count))
    elif scenario in ("code", "generated"):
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
    if growing_reply:
        body = body.replace("Record ", "🌿 ✅ Record ")
    reply = dict(ID="reply", Seq=2, Kind="assistant", RunID="run", Runtime="codex",
                 Text=body, Status=state, StartedAt=started)
    unit = "lines" if scenario in ("code", "generated") else "paragraphs"
    if scenario in ("table", "large-table"):
        unit = "table rows"
    elif scenario == "mixed":
        unit = "mixed sections"
    data = encode(dict(
        Projects=[dict(ID="p", Name="模拟测试 · Memory lab", Path=str(root))],
        Threads=[dict(ID="t", ProjectID="p", Runtime="codex",
                      Title=f"离线模拟 · Offline test · {count} {unit}")],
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
                    Status="running", Text="本地模拟回放，工具输出在上方更新。Local replay, tool output updates above.")
        if growing_reply:
            note["Text"] = "模拟回复 · Local replay"
            stream = "".join(
                f"Step {i}. 这次回放正在持续输出。 Rendering **a changing tail** and inline code "
                "`zig build test`。检查换行和上一屏的内容。 The file tree remains visible. 🌿\n\n"
                for i in range(2048))
            (root / "memory-reply.txt").write_bytes(stream.encode())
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


@functools.lru_cache(maxsize=1)
def macos_usage_api():
    # Darwin sys/resource.h, struct rusage_info_v0. Use the same footprint field
    # as platform/macos.m. RSS and footprint account for shared pages differently.
    class Usage(ct.Structure):
        _fields_ = [("uuid", ct.c_uint8 * 16)] + [
            (field, ct.c_uint64) for field in (
                "user_time", "system_time", "idle_wakeups", "interrupt_wakeups",
                "pageins", "wired", "resident", "footprint", "start", "exit")]

    get_usage = ct.CDLL(None, use_errno=True).proc_pid_rusage
    get_usage.argtypes = [ct.c_int, ct.c_int, ct.POINTER(Usage)]
    return Usage, get_usage


def macos(pid):
    Usage, get_usage = macos_usage_api()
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


def scroll_summary(times, values, window):
    start, stop = window
    before = [v for t, v in zip(times, values) if t < start]
    moving = [v for t, v in zip(times, values) if start <= t < stop]
    tail = [v for t, v in zip(times, values) if stop <= t < stop + 3]
    if not before or not moving or not tail or times[-1] < stop + 3:
        raise ValueError("sample the baseline, scroll and three seconds after stopping")
    baseline = statistics.median(before)
    if baseline <= 0:
        raise ValueError("missing process memory baseline")
    peak = max(max(moving), max(tail))
    delta = peak - baseline
    return dict(start_s=start, stop_s=stop, tail_s=3,
                baseline_samples=len(before), scroll_samples=len(moving), tail_samples=len(tail),
                baseline_median_mib=round(baseline / 1048576, 2),
                scroll_median_mib=round(statistics.median(moving) / 1048576, 2),
                scroll_peak_mib=round(max(moving) / 1048576, 2),
                tail_peak_mib=round(max(tail) / 1048576, 2),
                peak_mib=round(peak / 1048576, 2),
                peak_delta_mib=round(delta / 1048576, 2),
                within_10_mb=delta <= 10_000_000,
                within_10_mib=delta <= 10 * 1048576,
                peak_percent_of_baseline=round(100 * peak / baseline, 2),
                within_half=peak * 2 <= baseline)


REPLAY_BASELINE_S = 2.35


def read_gesture(path, pid, start):
    # The GUI writes this once, after drawing the last scroll event. The
    # macOS uptime clock and Python's mach_absolute_time share an epoch.
    try:
        marker = path.read_text(encoding="ascii")
    except FileNotFoundError:
        return None
    if not marker.endswith("\n"):
        return None
    fields = marker.split()
    if len(fields) != 8:
        raise ValueError("invalid scroll marker")
    owner, first, last, steps, active, width, height = map(int, fields[:7])
    span = float(fields[7])
    if owner != pid or not 0 < first < last or min(width, height) <= 0:
        raise ValueError("scroll marker and GUI process do not match")
    if steps <= 0 or steps != active or not math.isfinite(span) or span <= 0:
        raise ValueError("the conversation must move while the run stays active")
    window = first / 1e9 - start, last / 1e9 - start
    details = dict(width_px=width, height_px=height, events=steps,
                   active_events=active, range_dip=span, events_per_second=round(steps * 1e9 / (last - first), 2))
    return window, details


def sample(pid, seconds, live=None, interval_ms=250, scroll_window=None, replay_scroll=False):
    if replay_scroll and (sys.platform != "darwin" or not live or scroll_window):
        raise ValueError("--replay-scroll requires macOS and --live and supplies its own window")
    read = {"linux": linux, "darwin": macos, "win32": windows}[sys.platform]
    start = time.monotonic()
    samples = []
    times = []
    checkpoints = []
    finish = None
    gesture = None
    next_check = 0
    sent = -1
    while True:
        if live and finish is None:
            text = (live / "memory-progress.txt").read_text(encoding="ascii").strip()
            if text:
                sent = int(text)
        samples.append(read(pid))
        elapsed = time.monotonic() - start
        if scroll_window or replay_scroll:
            times.append(elapsed)
        if live and sent >= 0 and (not checkpoints or sent > checkpoints[-1]["updates"]):
            checkpoints.append(dict(updates=sent, seconds=round(elapsed, 2), **{
                name: round(value / 1048576, 2) for name, value in samples[-1].items()}))
            if sent == 8192:
                finish = elapsed + 4
                # A long gesture may still be in progress after the last update.
                if scroll_window:
                    finish = max(finish, scroll_window[1] + 3)
        if replay_scroll and gesture is None and elapsed >= next_check:
            next_check = elapsed + 0.25
            marker = read_gesture(live / "memory-scroll.txt", pid, start)
            if marker:
                scroll_window, gesture = marker
                if finish is not None:
                    finish = max(finish, scroll_window[1] + 3)
        if finish is not None and elapsed >= finish and (not replay_scroll or gesture):
            break
        if elapsed >= seconds:
            if replay_scroll and gesture is None:
                raise TimeoutError("missing final scroll marker")
            if live:
                raise TimeoutError(f"replay stopped at {sent} updates or timed out")
            break
        time.sleep(interval_ms / 1000)
    metrics = {}
    # A multi-minute run at a 2 ms interval can have over 100,000
    # readings. Avoid constructing a separate set per reading.
    names = set(samples[0])
    for reading in samples:
        names.intersection_update(reading)
    for name in sorted(names):
        values = [s[name] for s in samples]
        metrics[name] = dict(
            median_last_12_mib=round(statistics.median(values[-12:]) / 1048576, 2),
            median_mib=round(statistics.median(values) / 1048576, 2),
            mean_mib=round(statistics.mean(values) / 1048576, 2),
            p95_mib=round(sorted(values)[(95 * len(values) - 1) // 100] / 1048576, 2),
            max_mib=round(max(values) / 1048576, 2))
    result = dict(platform=sys.platform, pid=pid, samples=len(samples),
                  interval_ms=interval_ms, seconds=round(time.monotonic() - start, 2), metrics=metrics)
    if live:
        result["checkpoints_mib"] = checkpoints
        result["workload"] = "reply" if (live / "memory-reply.txt").exists() else "tool"
        fixture_name = live / "memory-fixture.txt"
        if fixture_name.exists():
            result["fixture"] = fixture_name.read_text(encoding="ascii").strip()
    if scroll_window:
        metric = {"linux": "rss", "darwin": "physical_footprint", "win32": "working_set"}[sys.platform]
        if gesture:
            cutoff = scroll_window[0] - REPLAY_BASELINE_S
            if times[0] > cutoff:
                raise ValueError("start sampling before the full pre-gesture baseline")
            first = next(i for i, t in enumerate(times) if t >= cutoff)
            times, samples = times[first:], samples[first:]
            result["gesture"] = gesture
        result["scroll"] = dict(metric=metric, **scroll_summary(times, [s[metric] for s in samples], scroll_window))
    print(json.dumps(result, indent=2))


def compare(before, after):
    # json.loads(bytes) handles UTF-8 and Windows PowerShell's UTF-16 output.
    old, new = (json.loads(path.read_bytes()) for path in (before, after))
    if old["platform"] != new["platform"]:
        raise ValueError("compare two builds on the same platform")
    if old.get("workload", "tool") != new.get("workload", "tool"):
        raise ValueError("compare two tool replays or two growing replies")
    if "fixture" in old and "fixture" in new and old["fixture"] != new["fixture"]:
        raise ValueError("compare two runs of the same GUI fixture")
    if "gesture" in old and "gesture" in new:
        for key in ("width_px", "height_px", "events"):
            if old["gesture"][key] != new["gesture"][key]:
                raise ValueError("compare the same window size and number of scroll events")
    metric = {"linux": "rss", "darwin": "physical_footprint", "win32": "working_set"}[old["platform"]]
    counts = [record.get("checkpoints_mib", [{}])[-1].get("updates") for record in (old, new)]
    if counts[0] != counts[1] or counts[0] not in (None, 8192):
        raise ValueError("use matching workloads and complete both replays")
    initial, final = (record["metrics"][metric]["median_last_12_mib"] for record in (old, new))
    if min(initial, final) <= 0:
        raise ValueError("missing process memory reading")
    result = dict(platform=old["platform"], metric=metric, updates=counts[0],
                  before_mib=initial, after_mib=final, factor=round(initial / final, 2),
                  reduction_percent=round(100 * (1 - final / initial), 2))
    # A settled window can look identical after two very different gestures.
    # Keep the original residency comparison and report the two peaks separately.
    if "scroll" in old and "scroll" in new:
        first, last = old["scroll"], new["scroll"]
        if min(first["peak_mib"], last["peak_mib"]) <= 0:
            raise ValueError("missing scroll peak")
        result["scroll"] = dict(
            before_peak_mib=first["peak_mib"], after_peak_mib=last["peak_mib"],
            peak_reduction_percent=round(100 * (1 - last["peak_mib"] / first["peak_mib"]), 2),
            after_baseline_median_mib=last["baseline_median_mib"],
            after_peak_percent_of_baseline=last["peak_percent_of_baseline"],
            within_half=last["within_half"])
        # Older recordings only store rounded totals. They cannot resolve a
        # one-byte overrun, so keep the delta and budget absent for such runs.
        for label, sample in (("before", first), ("after", last)):
            if "peak_delta_mib" in sample and "within_10_mib" in sample:
                result["scroll"][label + "_peak_delta_mib"] = sample["peak_delta_mib"]
        for budget in ("within_10_mb", "within_10_mib"):
            if budget in last:
                result["scroll"][budget] = last[budget]
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("fixture", help="print the path to a fresh isolated data directory")
    create.add_argument("--bounds", type=int, nargs=5, metavar=("X", "Y", "WIDTH", "HEIGHT", "DPI"),
                        help="initial screen coordinates, pixel dimensions and DPI")
    create.add_argument("scenario", choices=(
        "running", "live", "live-files", "live-reply", "live-mixed", "live-images", "long", "medium",
        "code", "report", "generated", "table", "large-table"))
    measure = commands.add_parser("sample", help="sample one PID every 250 ms by default")
    measure.add_argument("pid", type=int)
    measure.add_argument("--seconds", type=int, help="sample for 16 s by default, or limit live replay to 1200 s")
    measure.add_argument("--interval-ms", type=int, default=250, help="sample interval in ms, e.g. 10 for short spikes")
    measure.add_argument("--live", type=Path, help="wait for the replay in this fixture directory")
    measure.add_argument("--replay-scroll", action="store_true",
                         help="use the native macOS benchmark's gesture timestamps and 2.35 s baseline")
    measure.add_argument("--scroll-window", type=float, nargs=2, metavar=("START", "STOP"),
                         help="scroll start and stop in seconds from sampling start, allowing a 3 s tail")
    diff = commands.add_parser("compare", help="compare two samples of the same workload on one machine")
    diff.add_argument("before", type=Path)
    diff.add_argument("after", type=Path)
    args = parser.parse_args()
    if args.command == "fixture":
        if args.bounds and (min(args.bounds[2:4]) <= 0 or not 48 <= args.bounds[4] <= 960):
            parser.error("choose positive window dimensions and a DPI from 48 through 960")
        fixture(args.scenario, args.bounds)
    elif args.command == "compare":
        try:
            compare(args.before, args.after)
        except (OSError, ValueError, KeyError, IndexError, TypeError) as exc:
            parser.error(str(exc))
    elif not 0 < args.pid <= 0x7fffffff or (args.seconds is not None and args.seconds < 1):
        parser.error("specify a positive PID and at least one second")
    elif args.interval_ms < 1:
        parser.error("specify a positive sample interval")
    else:
        seconds = args.seconds or (1200 if args.live else 16)
        if args.scroll_window:
            start, stop = args.scroll_window
            if not 0 < start < stop <= seconds - 3:
                parser.error("choose a positive START, a later STOP and at least three more seconds")
        try:
            sample(args.pid, seconds, args.live, args.interval_ms, args.scroll_window, args.replay_scroll)
        except ValueError as exc:
            parser.error(str(exc))
