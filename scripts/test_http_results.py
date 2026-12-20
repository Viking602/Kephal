"""Offline checks for benchmark gates, CSV integrity and published coverage."""
import contextlib
import csv
import io
from pathlib import Path
import unittest

import http_results as results


def pair(protocol="http2"):
    echo = protocol == "quic"
    rows = []
    for client in ("openssl" if echo else "curl", "zig"):
        for iteration in range(4):
            # An outlier in warmup must not affect the measured median.
            rate = 1 if iteration == 0 and client == "zig" else 10
            row = [protocol, "small", "8", "echo" if echo else "async", client,
                   iteration, rate, 100, 200, 0, 0, 1, 300, 0, 256, 42, 0, 0,
                   "openssl" if echo else "caddy", 0, 0, 0]
            if echo:
                row[19:] = [50, 100, 150]
            else:
                row[9], row[10], row[13] = 50, 100, 150
            rows.append(list(map(str, row)))
    return rows


class ResultsTest(unittest.TestCase):
    def test_gate_checks_each_latency_and_rate_independently(self):
        for protocol, arrival in (("http2", 9), ("quic", 19)):
            summary = results.Summary()
            self.assertTrue(results.report_protocol(pair(protocol), 3, summary))
            self.assertEqual(summary.metrics["Rate"][0][0], 1.0)
            for index in (6, 7, 8, arrival, arrival + 1):
                with self.subTest(protocol=protocol, field=results.PROTOCOL_FIELDS[index]):
                    rows = pair(protocol)
                    for row in rows[-2:]:
                        row[index] = str(int(row[index]) + (-1 if index == 6 else 1))
                    self.assertFalse(results.report_protocol(rows, 3, results.Summary()))

    def test_window_times_measure_individual_requests(self):
        for protocol in ("http2", "http3"):
            rows = pair(protocol)
            for row in rows:
                row[3] = "window"
            summary = results.Summary()
            self.assertTrue(results.report_protocol(rows, 3, summary))
            self.assertEqual(summary.metrics["Request P50"], [(1, protocol + "-window/small/8")])
            self.assertNotIn("Batch P50", summary.metrics)
            for row in rows[-2:]:
                row[8] = "201"
            self.assertFalse(results.report_protocol(rows, 3, results.Summary()))
        for protocol in ("http1", "quic"):
            rows = pair(protocol)
            for row in rows:
                row[2:4] = ["1", "window"]
            with self.assertRaisesRegex(ValueError, "dispatch"):
                results.report_protocol(rows, 3, results.Summary())

    def test_strict_checks_tail_latency_and_cost(self):
        for protocol, index in (("http2", 12), ("http2", 13), ("quic", 21), ("quic", 15), ("quic", 16)):
            with self.subTest(field=results.PROTOCOL_FIELDS[index]):
                rows = pair(protocol)
                if index == 16:
                    for row in rows:
                        row[index] = "900"
                        row[15] = "0"
                self.assertTrue(results.report_protocol(rows, 3, results.Summary(), strict=True))
                for row in rows[-2:]:
                    row[index] = str(int(row[index]) + 1)
                self.assertTrue(results.report_protocol(rows, 3, results.Summary()))
                self.assertFalse(results.report_protocol(rows, 3, results.Summary(), strict=True))
        rows = pair()
        for row in rows:
            row[15] = "0"
        with self.assertRaisesRegex(ValueError, "CPU"):
            results.report_protocol(rows, 3, results.Summary(), strict=True)

    def test_a_bad_round_cannot_be_hidden_by_the_median(self):
        good = pair()
        for rows in (good[:-1], good + [good[-1]], good[1:], good[1:4] + good[5:]):
            with self.assertRaises(ValueError):
                results.report_protocol(rows, 3, results.Summary())
        for index, value in ((6, 0), (7, -1), (8, 400), (10, 0), (11, 2),
                             (14, 0), (14, 255), (15, -10), (19, 50)):
            with self.subTest(field=results.PROTOCOL_FIELDS[index]):
                rows = pair()
                rows[-1][index] = str(value)
                with self.assertRaises(ValueError):
                    results.report_protocol(rows, 3, results.Summary())

    def test_reject_mixed_workloads_before_taking_medians(self):
        for index, value in ((0, "http3"), (1, "4k"), (2, "1"), (3, "post"),
                             (14, "512"), (17, "5000"), (18, "another")):
            with self.subTest(field=results.PROTOCOL_FIELDS[index]):
                rows = pair()
                rows[-1][index] = value
                with self.assertRaisesRegex(ValueError, "Mixed"):
                    results.report_protocol(rows, 3, results.Summary())

    def test_details_reports_slower_metrics_independent_of_gate(self):
        rows = pair()
        for row in rows[-2:]:
            row[12] = "2000"
            row[15] = "84"
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.assertTrue(results.report_protocol(rows, 3, results.Summary(details=True)))
        self.assertIn("Batch P99 0.300->2.000us", output.getvalue())
        self.assertIn("CPU/op 0.042->0.084us", output.getvalue())
        self.assertNotIn("Rate", output.getvalue())

    def test_published_coverage(self):
        # Check presence and grouping, independent of which client wins.
        docs = Path(__file__).resolve().parents[1] / "docs"
        expected = {f"{name}/{size}/{width}"
                    for name in ("http1", "http2", "http3", "ws", "wss", "quic")
                    for size in ("small", "4k", "64k")
                    for width in ((1,) if name == "http1" else (1, 8, 32))}
        for os in ("windows", "linux"):
            with self.subTest(system=os), contextlib.redirect_stdout(io.StringIO()):
                timed = {case for case in expected if case.startswith(("http2/", "http3/"))}
                window = {case.replace("/", "-window/", 1) for case in timed
                          if not case.endswith("/1") and
                          (os == "linux" or case.startswith("http2/"))}
                posts = {case.replace("/", "-post/", 1)
                         for case in expected if case.startswith("http")}
                uploads = {f"{name}-post/{size}/{width}"
                           for name in ("http1", "http2", "http3")
                           for size in ("256k", "1m")
                           for width in ((1,) if name == "http1" else (1, 8))}
                for kinds, timeout, cases in (
                    (("protocols", "bulk", "quic"), "0", expected),
                    (("deadlines",), "5000", timed),
                    (("window",), "5000", window),
                    (("post",), "5000", posts),
                    (("uploads",), "10000", uploads),
                ):
                    summary = results.Summary()
                    for kind in kinds:
                        path = docs / f"http-{kind}-{os}-x64.csv"
                        results.replay(path, 7, summary)
                        with path.open(newline="") as file:
                            for row in csv.DictReader(file):
                                proto, width = row["protocol"], row["width"]
                                peer = {"ws": "websockets", "wss": "websockets", "quic": "openssl"}.get(proto, "caddy")
                                self.assertEqual(row["peer"], peer)
                                self.assertEqual(row["timeout_ms"], timeout)
                                self.assertEqual(row["dispatch"], "echo" if peer != "caddy"
                                                 else "window" if kind == "window"
                                                 else "post" if kind in ("post", "uploads")
                                                 else "fetch" if width == "1" else "async")
                    self.assertEqual(len(summary.metrics), 8)
                    for points in summary.metrics.values():
                        self.assertCountEqual([key for _, key in points], cases)
                for kind, count in (("client", 10), ("provider-https", 4)):
                    path = docs / f"http-{kind}-{os}-x64.csv"
                    self.assertEqual(results.replay(path, 7, results.Summary())[0], count)


if __name__ == "__main__":
    unittest.main()
