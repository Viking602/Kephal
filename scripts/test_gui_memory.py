"""Offline checks for the GUI scroll and replay measurements."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("gui_memory", Path(__file__).with_name("gui-memory.py"))
memory = importlib.util.module_from_spec(spec)
spec.loader.exec_module(memory)
MIB = 1 << 20


class ScrollMemoryTest(unittest.TestCase):
    def test_replay_bounds_include_negative_screen_coordinates(self):
        with tempfile.TemporaryDirectory() as d:
            bounds = (-5120, 170, 5080, 2650, 192)
            with patch.object(memory.tempfile, "mkdtemp", return_value=d), contextlib.redirect_stdout(io.StringIO()):
                memory.fixture("live-files", bounds)
            prefs = json.loads((Path(d) / "layout.json").read_bytes())
            self.assertEqual(tuple(prefs["Window" + k] for k in ("X", "Y", "Width", "Height", "DPI")), bounds)
            self.assertTrue(prefs["ShowWorkspace"])

    def test_image_replay_reads_only_a_local_copy_beyond_the_first_viewport(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            with patch.object(memory.tempfile, "mkdtemp", return_value=d), contextlib.redirect_stdout(io.StringIO()):
                memory.fixture("live-images")
            bootstrap = json.loads((root / "ui-bootstrap-cache.bin").read_bytes()[21:])
            body = bootstrap["Timeline"][1]["Text"]
            replay = json.loads((root / "memory-replay.json").read_bytes())
            self.assertEqual(body, replay[1]["Text"])
            self.assertEqual(body.count("![icon](badge.png)"), 1)
            self.assertEqual(body.split("![icon](badge.png)")[1].count("Preview"), 60)
            self.assertTrue((root / "badge.png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertEqual((root / "memory-fixture.txt").read_text(encoding="ascii"), "live-images")
            self.assertTrue((root / "memory-files.json").exists())

    def test_mixed_replay_has_the_same_clipped_code_headers_as_the_bootstrap(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            with patch.object(memory.tempfile, "mkdtemp", return_value=d), contextlib.redirect_stdout(io.StringIO()):
                memory.fixture("live-mixed")
            layout = json.loads((root / "layout.json").read_bytes())
            self.assertEqual((layout["Theme"], layout["Appearance"]), ("spring-missive", "light"))
            self.assertTrue(layout["ShowWorkspace"])
            bootstrap = (root / "ui-bootstrap-cache.bin").read_bytes()
            self.assertEqual(bootstrap[:4], b"KBC1")
            body = json.loads(bootstrap[21:])["Timeline"][1]["Text"]
            self.assertEqual(body.count("```zig\n"), 768)
            self.assertEqual(body.count("| test | ✅ |"), 768)
            replay = json.loads((root / "memory-replay.json").read_bytes())
            self.assertEqual(body, replay[1]["Text"])
            self.assertEqual((root / "memory-fixture.txt").read_text(encoding="ascii"), "live-mixed")

    def test_first_motion_and_three_seconds_after_release(self):
        times = [0, 0.5, 1, 2, 3, 5.99, 6]
        values = [90, 110, 50, 30, 40, 40, 300]
        summary = memory.scroll_summary(times, [v * MIB for v in values], (1, 3))
        self.assertEqual(summary["baseline_median_mib"], 100)
        self.assertEqual(summary["scroll_median_mib"], 40)
        self.assertEqual(summary["tail_peak_mib"], 40)
        self.assertEqual(summary["peak_percent_of_baseline"], 50)
        self.assertEqual(summary["peak_delta_mib"], -50)
        self.assertTrue(summary["within_10_mib"])
        self.assertTrue(summary["within_half"])
        for i in (2, 3, 4, 5):
            with self.subTest(t=times[i]):
                samples = [v * MIB for v in values]
                samples[i] = 50 * MIB + 1
                summary = memory.scroll_summary(times, samples, (1, 3))
                self.assertEqual(summary["peak_percent_of_baseline"], 50)
                self.assertFalse(summary["within_half"])

    def test_delta_budget_uses_unrounded_bytes_and_includes_release(self):
        times = [0, 0.5, 1, 3, 5.99, 6]
        for excess in (0, 1):
            for pos in (2, 3, 4):
                with self.subTest(excess=excess, time=times[pos]):
                    data = [v * MIB for v in (58, 62, 61, 62, 61, 72)]
                    data[pos] = 70 * MIB + excess
                    summary = memory.scroll_summary(times, data, (1, 3))
                    self.assertEqual(summary["peak_delta_mib"], 10)
                    self.assertEqual(summary["within_10_mib"], excess == 0)
                    self.assertFalse(summary["within_10_mb"])
                    self.assertFalse(summary["within_half"])

    def test_decimal_budget_is_distinct_even_when_mib_values_round_to_the_same_number(self):
        for excess in (0, 1):
            baseline = 60_000_000
            peak = baseline + 10_000_000 + excess
            summary = memory.scroll_summary([0, 1, 3, 6], [baseline, peak, peak, baseline], (1, 3))
            self.assertEqual(summary["peak_delta_mib"], 9.54)
            self.assertEqual(summary["within_10_mb"], excess == 0)
            self.assertTrue(summary["within_10_mib"])

    def test_incomplete_measurements_are_not_passes(self):
        for times in ([1, 3, 6], [0, 3, 6], [0, 1, 6], [0, 1, 3, 5.99]):
            with self.subTest(times=times), self.assertRaises(ValueError):
                memory.scroll_summary(times, [MIB] * len(times), (1, 3))
        with self.assertRaises(ValueError):
            memory.scroll_summary([0, 1, 3, 6], [0, MIB, MIB, MIB], (1, 3))

    def test_replay_end_does_not_cut_off_the_tail(self):
        clock = 0

        def advance(seconds):
            nonlocal clock
            clock += seconds

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "memory-progress.txt").write_text("8192", encoding="ascii")
            (root / "memory-fixture.txt").write_text("live-files", encoding="ascii")
            out = io.StringIO()
            with patch.object(memory.sys, "platform", "darwin"), \
                    patch.object(memory, "macos", return_value={"physical_footprint": 10 * MIB}), \
                    patch.object(memory.time, "monotonic", lambda: clock), \
                    patch.object(memory.time, "sleep", advance), contextlib.redirect_stdout(out):
                memory.sample(123, 8, root, 250, (1, 4))
            result = json.loads(out.getvalue())
            self.assertEqual(result["seconds"], 7)
            self.assertEqual(result["fixture"], "live-files")
            self.assertEqual(result["scroll"]["tail_samples"], 12)
            self.assertEqual([c["updates"] for c in result["checkpoints_mib"]], [8192])

    def test_native_gesture_requires_motion_and_an_active_run_in_every_frame(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "memory-scroll.txt"
            self.assertIsNone(memory.read_gesture(path, 123, 100))
            row = "123 105000000000 107000000000 120 120 5080 2650 300"
            path.write_text(row, encoding="ascii")
            self.assertIsNone(memory.read_gesture(path, 123, 100))
            for i, value in ((0, "1"), (1, "0"), (2, "105000000000"), (3, "0"), (4, "119"),
                             (5, "0"), (6, "-1"), (7, "0"), (7, "NaN"), (7, "inf"), (7, "")):
                with self.subTest(field=i, value=value), self.assertRaises(ValueError):
                    fields = row.split()
                    fields[i] = value
                    path.write_text(" ".join(fields) + "\n", encoding="ascii")
                    memory.read_gesture(path, 123, 100)

    def test_native_marker_uses_recent_baseline_and_keeps_tail_after_last_update(self):
        clock = 100

        def advance(seconds):
            nonlocal clock
            clock += seconds
            if clock == 107:
                (root / "memory-scroll.txt").write_text(
                    "123 105000000000 107000000000 120 120 5080 2650 300\n", encoding="ascii")

        def read(pid):
            mib = 500 if clock < 102.65 else 71 if clock == 109.75 else 60
            return {"physical_footprint": mib * MIB}

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "memory-progress.txt").write_text("8192", encoding="ascii")
            out = io.StringIO()
            with patch.object(memory.sys, "platform", "darwin"), patch.object(memory, "macos", read), \
                    patch.object(memory.time, "monotonic", lambda: clock), \
                    patch.object(memory.time, "sleep", advance), contextlib.redirect_stdout(out):
                memory.sample(123, 11, root, 250, replay_scroll=True)
            result = json.loads(out.getvalue())
            self.assertEqual(result["seconds"], 10)
            self.assertEqual(result["gesture"]["events_per_second"], 60)
            s = result["scroll"]
            self.assertEqual((s["start_s"], s["stop_s"]), (5, 7))
            self.assertEqual((s["baseline_samples"], s["scroll_samples"], s["tail_samples"]), (9, 8, 12))
            self.assertEqual((s["baseline_median_mib"], s["tail_peak_mib"]), (60, 71))
            self.assertFalse(s["within_10_mb"])

    def test_compare_rejects_different_native_replays(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old", Path(d) / "new"
            data = dict(platform="darwin", gesture=dict(width_px=5080, height_px=2650, events=120))
            old.write_text(json.dumps(data), encoding="ascii")
            for k in data["gesture"]:
                with self.subTest(field=k), self.assertRaisesRegex(ValueError, "window size"):
                    other = dict(data, gesture=dict(data["gesture"], **{k: 1}))
                    new.write_text(json.dumps(other), encoding="ascii")
                    memory.compare(old, new)

    def test_compare_uses_the_new_runs_own_baseline(self):
        def record(baseline, peak):
            return dict(platform="darwin", workload="tool",
                        metrics=dict(physical_footprint=dict(median_last_12_mib=100)),
                        scroll=memory.scroll_summary([0, 1, 3, 6],
                                                     [baseline * MIB, peak * MIB, MIB, MIB], (1, 3)))

        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old", Path(d) / "new"
            old.write_text(json.dumps(record(400, 300)), encoding="utf-8")
            data = record(100, 75)
            new.write_text(json.dumps(data), encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                memory.compare(old, new)
            result = json.loads(out.getvalue())
            self.assertEqual(result["reduction_percent"], 0)
            self.assertEqual(result["scroll"]["peak_reduction_percent"], 75)
            self.assertEqual(result["scroll"]["before_peak_delta_mib"], -100)
            self.assertEqual(result["scroll"]["after_peak_delta_mib"], -25)
            self.assertTrue(result["scroll"]["within_10_mib"])
            self.assertTrue(result["scroll"]["within_10_mb"])
            self.assertFalse(result["scroll"]["within_half"])
            del data["scroll"]["within_10_mib"], data["scroll"]["within_10_mb"], data["scroll"]["peak_delta_mib"]
            new.write_text(json.dumps(data), encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                memory.compare(old, new)
            self.assertNotIn("within_10_mib", json.loads(out.getvalue())["scroll"])
            self.assertNotIn("within_10_mb", json.loads(out.getvalue())["scroll"])
            data["workload"] = "reply"
            new.write_text(json.dumps(data), encoding="utf-8")
            with self.assertRaises(ValueError):
                memory.compare(old, new)
            old.write_text(json.dumps(dict(record(400, 300), fixture="live-files")), encoding="utf-8")
            new.write_text(json.dumps(dict(record(100, 75), fixture="live-mixed")), encoding="utf-8")
            with self.assertRaises(ValueError):
                memory.compare(old, new)


if __name__ == "__main__":
    unittest.main()
