import contextlib
import csv
import io
import tempfile
import unittest
from pathlib import Path

import gate


def fixture():
    return [
        dict(case=name, engine=engine, round=r, **info, ms=1000, cpu=10,
             iterations=200_000_000, ns=100 if engine.startswith("mg-") else 10,
             Go_B_per_op=0 if engine.startswith("mg-") else "",
             Go_allocs_per_op=0 if engine.startswith("mg-") else "")
        for name, info in gate.CASES.items()
        for engine in gate.engines(name)
        for r in gate.ROUNDS
    ]


class GateTests(unittest.TestCase):
    def test_inclusive_threshold_and_groups(self):
        rows = fixture()
        self.assertEqual(len(rows), 708)
        for group, size in zip(gate.GROUPS, (16, 11, 1, 16, 1, 16, 1)):
            result = gate.score(rows, group)
            self.assertEqual(len(result), size)
            self.assertTrue(all(r["status"] == r["goal_status"] == "PASS" and r["speedup"] == 10 for r in result))

    def test_exact_minimum_is_accepted_without_claiming_tenfold(self):
        rows = fixture()
        for row in rows:
            if row["engine"].startswith("tl-"):
                row["ns"] = "50.000"
        self.assertTrue(all(r["status"] == "PASS" and r["goal_status"] == "FAIL" and
                            r["speedup"] == 2 and r["passing_rounds"] == 6 and r["goal_rounds"] == 0
                            for r in gate.score(rows)))

    def test_single_miss_cannot_hide_behind_pool_or_another_case(self):
        rows = fixture()
        for row in rows:
            if row["case"] == "W6-16x1536" and row["engine"] == "tl-copy":
                row["ns"] = "50.000001"
        failed = [(r["group"], r["case"]) for r in gate.score(rows) if r["status"] == "FAIL"]
        self.assertEqual(failed, [("copy", "W6-16x1536")])

    def test_median_of_paired_ratios(self):
        rows = fixture()
        for row in rows:
            if row["case"] != "W1-1KiB":
                continue
            r = row["round"] - 1
            if row["engine"] == "mg-copy":
                row["ns"] = [100, 100, 100, 900, 900, 900][r]
            if row["engine"] == "tl-copy":
                row["ns"] = [20, 20, 10, 90, 90, 90][r]
        row = gate.score(rows, "copy")[0]
        self.assertEqual((row["goal_rounds"], row["speedup"], row["goal_status"]), (4, 10, "PASS"))
        self.assertEqual(row["passing_rounds"], 6)
        self.assertNotEqual(row["moego_ns"] / row["kephal_ns"], 10)

    def test_reject_unpaired_or_wrong_run(self):
        rows = fixture()
        with self.assertRaises(KeyError):
            gate.score(rows[1:])
        with self.assertRaises(ValueError):
            gate.score(rows + rows[:1])
        for key, value in (
            ("round", 7), ("bytes", 1), ("sha256", "0" * 64), ("ns", "nan"),
            ("ns", 0), ("ns", -1), ("ms", 250), ("iterations", 0), ("iterations", 1),
            ("cpu", 0), ("engine", "tl-precomputed"), ("case", "Other"),
            ("Go_B_per_op", -1), ("Go_allocs_per_op", ""), (None, ["extra"]),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate.score([{**rows[0], key: value}, *rows[1:]])

    def test_reject_shifted_columns(self):
        for field, value in (("Go_B_per_op", 0), ("Go_allocs_per_op", None)):
            rows = fixture()
            next(row for row in rows if row["engine"] == "tl-copy")[field] = value
            with self.assertRaises(ValueError):
                gate.score(rows)

    def test_command_exit_codes(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "raw.csv"
            rows = fixture()
            for code in (0, 1, 2):
                if code in (0, 1):
                    for row in rows:
                        if row["engine"] == "tl-borrow":
                            row["ns"] = 15 if code == 0 else 51
                if code == 2:
                    rows.pop()
                with path.open("w", newline="") as f:
                    writer = csv.DictWriter(f, fieldnames=gate.FIELDS)
                    writer.writeheader()
                    writer.writerows(rows)
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(gate.main([str(path)]), code)
                    self.assertEqual(gate.main([str(path), "--require", "10"]), 1 if code != 2 else 2)
                    self.assertEqual(gate.main([str(path), "--out", str(path)]), 2)


if __name__ == "__main__":
    unittest.main()
