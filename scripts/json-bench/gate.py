"""Per-case Kephal / MoeGo acceptance checks. Exit 0 for pass, 1 for miss, 2 for bad data."""

import argparse
import csv
import json
import statistics
import sys
from fractions import Fraction
from pathlib import Path

MANIFEST = json.loads(Path(__file__).with_name("corpus.json").read_text(encoding="utf8"))
CASES = MANIFEST["cases"]
GROUPS = ("copy", "borrow", "history", "owned", "owned-history", "pages", "pages-history")
ROUNDS = range(1, 7)
MS = 1000
FIELDS = ("round", "case", "engine", "bytes", "sha256", "ns", "iterations", "ms", "cpu",
          "Go_B_per_op", "Go_allocs_per_op")
LIMIT = Fraction(1, 2)
GOAL = Fraction(1, 10)


def engines(case):
    result = ["mg-copy", "orig-copy", "tl-copy", "tl-owned", "tl-pages"]
    if case.startswith(("W1", "W2")):
        result.extend(("mg-borrow", "orig-borrow", "tl-borrow"))
    return result


def group_cases(group):
    if group in ("history", "owned-history", "pages-history"):
        return ["K128"]
    if group == "borrow":
        return [n for n in CASES if "mg-borrow" in engines(n)]
    if group in ("copy", "owned", "pages"):
        return [n for n in CASES if n.startswith("W")]
    raise ValueError(f"unknown group {group}")


def samples(rows):
    values = {}
    cpu = None
    for row in rows:
        # DictReader places extra columns under None and fills missing
        # columns with None even in strict CSV mode.
        if None in row or any(value is None for value in row.values()):
            raise ValueError("invalid timing CSV row width")
        name, engine = row["case"], row["engine"]
        rnd, ns, n = int(row["round"]), Fraction(row["ns"]), int(row["iterations"])
        key = (name, engine, rnd)
        if name not in CASES or engine not in engines(name) or rnd not in ROUNDS:
            raise ValueError(f"unexpected sample {key}")
        if int(row["bytes"]) != CASES[name]["bytes"] or row["sha256"] != CASES[name]["sha256"]:
            raise ValueError(f"wrong corpus for {key}")
        if cpu is None:
            cpu = int(row["cpu"])
        if int(row["cpu"]) != cpu or cpu < 0:
            raise ValueError(f"inconsistent CPU for {key}")
        for field in ("Go_B_per_op", "Go_allocs_per_op"):
            if engine.startswith("mg-"):
                if int(row[field]) < 0:
                    raise ValueError(f"negative {field} for {key}")
            elif row.get(field, "") != "":
                raise ValueError(f"unexpected {field} for {key}")
        # The runners print three fractional digits of nanoseconds.
        if (ns <= 0 or n <= 0 or int(row["ms"]) != MS or
                (ns + Fraction(1, 2000)) * n < MS * 1_000_000):
            raise ValueError(f"invalid or short timing for {key}")
        if key in values:
            raise ValueError(f"duplicate sample {key}")
        values[key] = ns
    return values


def paired(test, reference):
    return statistics.median(t / r for t, r in zip(test, reference))


def score(rows, mode="all"):
    values = samples(rows)
    result = []
    for group in GROUPS if mode == "all" else (mode,):
        variant = "borrow" if group == "borrow" else "copy"
        candidate = "tl-" + (group.split("-")[0] if group.startswith(("owned", "pages")) else variant)
        for case in group_cases(group):
            ref, old, current = (
                [values[case, engine, r] for r in ROUNDS]
                for engine in ("mg-" + variant, "orig-" + variant, candidate)
            )
            ratio = paired(current, ref)
            result.append(dict(
                group=group, case=case, bytes=CASES[case]["bytes"],
                moego_ns=float(statistics.median(ref)), baseline_ns=float(statistics.median(old)),
                kephal_ns=float(statistics.median(current)), min_ns=float(min(current)),
                max_ns=float(max(current)), target_ns=float(statistics.median(ref) * LIMIT),
                goal_ns=float(statistics.median(ref) * GOAL),
                speedup=float(1 / ratio), from_baseline=float(1 / paired(current, old)),
                passing_rounds=sum(z <= m * LIMIT for z, m in zip(current, ref)),
                goal_rounds=sum(z <= m * GOAL for z, m in zip(current, ref)),
                status="PASS" if ratio <= LIMIT else "FAIL",
                goal_status="PASS" if ratio <= GOAL else "FAIL",
            ))
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path)
    parser.add_argument("--mode", choices=(*GROUPS, "all"), default="all")
    parser.add_argument("--require", type=int, choices=(2, 10), default=2,
                        help="exit status uses the 2x minimum by default or the 10x stretch goal")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.out and args.data.resolve() == args.out.resolve():
            raise ValueError("input and output must differ")
        with args.data.open(encoding="utf-8-sig", newline="") as f:
            rows = csv.DictReader(f, strict=True)
            if rows.fieldnames != list(FIELDS):
                raise ValueError("invalid timing CSV header")
            result = score(rows, args.mode)
        if args.out:
            with args.out.open("w", newline="", encoding="utf8") as f:
                writer = csv.DictWriter(f, fieldnames=result[0].keys())
                writer.writeheader()
                writer.writerows(result)
        for row in result:
            print("{group:14} {case:21} {kephal_ns:12.3f} ns  {speedup:8.4f}x MoeGo  "
                  "2x {status}  10x {goal_status}".format(**row))
        for group in GROUPS:
            subset = [row for row in result if row["group"] == group]
            if subset:
                passed = sum(row["status"] == "PASS" for row in subset)
                goals = sum(row["goal_status"] == "PASS" for row in subset)
                print(f"{group} {passed}/{len(subset)} passed at 2x, {goals}/{len(subset)} at 10x")
        status = "status" if args.require == 2 else "goal_status"
        return int(any(row[status] != "PASS" for row in result))
    except (OSError, KeyError, TypeError, ValueError, ZeroDivisionError, OverflowError, csv.Error) as err:
        print(f"Missing or invalid sample {err!r}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
