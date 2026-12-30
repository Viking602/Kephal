"""Check the generated corpus and run the fixed, paired, in-memory decode matrix."""

import argparse
import csv
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import subprocess
import sys
import tempfile
import time

import gate


def pin(cpu, goamd64):
    if cpu < 0:
        raise ValueError("negative CPU")
    os.environ.update(GOMAXPROCS="1", GOAMD64=goamd64)
    if os.name == "nt":
        k = ctypes.windll.kernel32
        k.GetCurrentProcess.restype = ctypes.c_void_p
        k.SetProcessAffinityMask.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        if cpu >= 64 or not k.SetProcessAffinityMask(k.GetCurrentProcess(), 1 << cpu):
            raise OSError(f"cannot pin to CPU {cpu}")
        if k.GetCurrentProcessorNumber() != cpu:
            raise OSError("affinity check failed")
    else:
        os.sched_setaffinity(0, {cpu})
        if os.sched_getaffinity(0) != {cpu}:
            raise OSError("affinity check failed")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_corpus():
    for case, info in gate.CASES.items():
        path = Path(case + ".json")
        if path.stat().st_size != info["bytes"] or digest(path) != info["sha256"]:
            raise ValueError(f"input changed for {case}")


def output(command):
    return subprocess.check_output(command, stderr=subprocess.STDOUT, timeout=60, text=True).split()


def compare(expected, actual, path, full=False):
    if isinstance(expected, dict):
        if not isinstance(actual, dict) or (full and expected.keys() != actual.keys()):
            raise ValueError(f"object mismatch at {path}")
        for key, value in expected.items():
            if key not in actual:
                raise ValueError(f"missing {path}/{key}")
            compare(value, actual[key], f"{path}/{key}", full)
    elif isinstance(expected, list):
        if not isinstance(actual, list) or len(expected) != len(actual):
            raise ValueError(f"array mismatch at {path}")
        for index, (a, b) in enumerate(zip(expected, actual)):
            compare(a, b, f"{path}/{index}", full)
    elif expected != actual or isinstance(expected, bool) != isinstance(actual, bool):
        raise ValueError(f"value mismatch at {path}")


def variants(zig, go, records):
    """Exercise different field order, escaping, array shapes and contents off the clock."""
    rng = random.Random(661971)

    def shuffled(value):
        if isinstance(value, dict):
            keys = list(value)
            rng.shuffle(keys)
            return {k: shuffled(value[k]) for k in keys}
        if isinstance(value, list):
            return [shuffled(v) for v in value]
        return value

    with tempfile.TemporaryDirectory(dir=records) as folder:
        dest = Path(folder)
        for case in gate.CASES:
            source = shuffled(json.loads(Path(case + ".json").read_bytes()))
            suffix = '\t中文\n🙂 \\" ' + ("a" * rng.randrange(1, 128))
            if case.startswith("W6"):
                source["data"][0]["embedding"] = [0.0, -0.0, 1e-15, *source["data"][0]["embedding"][7:]]
            elif case == "K128":
                source[0]["Text"] += suffix
                source.pop()
            elif case.startswith("W1t"):
                source["messages"][0]["content"] += suffix
                source["messages"].append(source["messages"][0])
            else:
                source["model"] += suffix
            (dest / (case + ".json")).write_text(json.dumps(source, ensure_ascii=True), encoding="utf8")
            subprocess.run([go, case, "verify", "0"], cwd=dest, check=True, timeout=60)
            if case.startswith("W1-"):
                del source["group"]
            compare(source, json.loads((dest / ("ref-" + case + ".json")).read_bytes()), case)
            for label in ("std-copy", "tl-copy", "tl-owned", "tl-pages", "tl-borrow"):
                engine, mode = label.split("-")
                subprocess.run([zig, case, mode, "0", engine], cwd=dest, check=True, timeout=60)
                value = json.loads((dest / "checked.json").read_bytes())
                if engine == "std":
                    compare(source, value, case)
                    reference = value
                else:
                    compare(reference, value, case + "/" + label, full=True)
    print(f"{len(gate.CASES)} varied inputs OK", flush=True)


def verify(zig, go, records):
    check_corpus()
    with (records / "memory.csv").open("w", newline="", encoding="utf8") as f:
        writer = csv.writer(f)
        writer.writerow(("case", "engine", "call", "allocations", "resizes", "peak_bytes", "retained_bytes"))
        for case in gate.CASES:
            subprocess.run([go, case, "verify", "0"], check=True, timeout=60)
            source = json.loads(Path(case + ".json").read_bytes())
            if case.startswith("W1-"):
                del source["group"]  # neither schema models this property
            go_reference = json.loads(Path("ref-" + case + ".json").read_bytes())
            compare(source, go_reference, case)
            reference = None
            for label in ("std-copy", "orig-copy", "tl-copy", "tl-owned", "tl-pages", "orig-borrow", "tl-borrow"):
                engine, mode = label.split("-")
                subprocess.run([zig, case, mode, "0", engine], check=True, timeout=60)
                value = json.loads(Path("checked.json").read_bytes())
                if reference is None:
                    compare(source, value, case)
                    # K128 uses native defaults for absent optional fields.
                    if case != "K128":
                        compare(go_reference, value, case)
                    reference = value
                else:
                    compare(reference, value, case + "/" + label, full=True)
                stats = [int(x) for x in output([zig, case, mode, "metrics", engine])]
                if len(stats) != 8:
                    raise ValueError(f"bad memory statistics for {case}/{label}")
                for i in (0, 1):
                    metrics = stats[4 * i:4 * i + 4]
                    if (metrics[-1] > metrics[-2] or (mode == "copy" and metrics[-1]) or
                            (mode == "pages" and metrics[-1] > 16 << 20)):
                        raise ValueError(f"invalid retained size for {case}/{label}")
                    writer.writerow((case, label, i + 1, *metrics))
            print(case, "OK", flush=True)


def timings(zig, go, records, cpu):
    cases = list(gate.CASES)
    with (records / "timings.csv").open("x", newline="", encoding="utf8") as f:
        writer = csv.DictWriter(f, fieldnames=gate.FIELDS)
        writer.writeheader()
        for rnd in gate.ROUNDS:
            start = time.monotonic()
            offset = (rnd - 1) * 3 % len(cases)
            for case in cases[offset:] + cases[:offset]:
                engines = gate.engines(case)
                first = (rnd - 1 + cases.index(case)) % len(engines)
                for engine in engines[first:] + engines[:first]:
                    impl, mode = engine.split("-")
                    command = [go if impl == "mg" else zig, case, mode, str(gate.MS)]
                    if impl != "mg":
                        command.append(impl)
                    numbers = output(command)
                    if len(numbers) != (4 if impl == "mg" else 2):
                        raise ValueError(f"invalid result for {case}/{engine}")
                    row = dict(case=case, engine=engine, round=rnd, **gate.CASES[case],
                               ns=numbers[0], iterations=numbers[1], cpu=cpu, ms=gate.MS)
                    if impl == "mg":
                        row.update(Go_B_per_op=int(numbers[2]), Go_allocs_per_op=int(numbers[3]))
                    gate.samples([row])
                    writer.writerow(row)
                    f.flush()
            print(f"round {rnd} completed in {time.monotonic() - start:.1f} s", flush=True)
    check_corpus()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir", type=Path, help="scratch directory containing both programs and the JSON fixtures")
    parser.add_argument("records", type=Path, help="new output directory")
    parser.add_argument("--cpu", type=int, default=10)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    records = args.records.resolve()
    records.mkdir(parents=True, exist_ok=False)
    os.chdir(args.workdir)
    build = Path("build.json")
    build_info = json.loads(build.read_bytes()) if build.exists() else {}
    # Initial v1-only work directories predate the optional control run.
    goamd64 = build_info.get("goamd64", "v1")
    if goamd64 not in ("v1", "v4"):
        raise ValueError("unknown GOAMD64 level")
    pin(args.cpu, goamd64)
    ext = ".exe" if os.name == "nt" else ""
    zig, go = (Path(name + ext).resolve(strict=True) for name in ("zbench", "mg"))
    meta = dict(platform=platform.platform(), cpu=args.cpu,
                go_env=dict(GOMAXPROCS=1, GOAMD64=goamd64, CGO_ENABLED=0),
                milliseconds=gate.MS, rounds=len(gate.ROUNDS),
                executables={exe.name: digest(exe) for exe in (go, zig)})
    if build.exists():
        meta["build"] = build_info
        if "executables" in build_info and meta["executables"] != build_info["executables"]:
            raise ValueError("benchmark executable changed since compilation")
        for key in ("baseline", "moego"):
            if meta["build"][key] != gate.MANIFEST[key]:
                raise ValueError(f"wrong revision for {key}")
        for name, checksum in meta["build"]["sources"].items():
            if digest(Path(name)) != checksum:
                raise ValueError(f"source changed since compilation for {name}")
        if build_info.get("profile", "").startswith("portable-"):
            if output([zig, "--print-isa"]) != [build_info["selected"]]:
                raise ValueError("runtime CPU selection changed since compilation")
    elif not args.verify_only:
        raise ValueError("prepare.py build metadata required for formal timings")
    verify(zig, go, records)
    variants(zig, go, records)
    meta["verified_cases"] = meta["varied_cases"] = len(gate.CASES)
    (records / "verified.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf8")
    if args.verify_only:
        return 0
    timings(zig, go, records, args.cpu)
    if any(digest(exe) != meta["executables"][exe.name] for exe in (go, zig)):
        raise ValueError("benchmark executable changed during run")
    return gate.main([str(records / "timings.csv"), "--out", str(records / "scores.csv")])


if __name__ == "__main__":
    sys.exit(main())
