"""Shared benchmark statistics and offline CSV validation. Needs only Python."""
import argparse
import csv
from pathlib import Path
from statistics import geometric_mean, median


HTTP_FIELDS = [
    "scenario", "concurrency", "version", "round", "p50_ns", "p95_ns", "requests_s", "tcp",
]
PROTOCOL_FIELDS = [
    "protocol", "payload", "width", "dispatch", "client", "round", "requests_s",
    "batch_p50_ns", "batch_p95_ns", "headers_p50_ns", "headers_p95_ns", "connections",
    "batch_p99_ns", "headers_p99_ns", "samples", "cpu_ns_per_op", "cpu_cycles_per_op",
    "timeout_ms", "peer", "echo_p50_ns", "echo_p95_ns", "echo_p99_ns",
]


def paired(rows, reference, candidate, rounds=None):
    """Input rows contain version, round (including warmup) and numeric metrics."""
    groups = {reference: {}, candidate: {}}
    for name, iteration, *values in rows:
        i = int(iteration)
        if name not in groups or i in groups[name]:
            raise ValueError(f"Unexpected or duplicate sample {name}/{iteration}")
        groups[name][i] = list(map(int, values))
    if rounds is None:
        rounds = len(groups[reference]) - 1
    expected = set(range(rounds + 1))
    if rounds < 1 or any(set(group) != expected for group in groups.values()):
        raise ValueError("Expected warmup and matching, consecutive benchmark rounds")
    return tuple([median(col) for col in zip(*(g[i] for i in range(1, rounds + 1)), strict=True)]
                 for g in groups.values())


def regressed(old, new, rate, latencies):
    return new[rate] < old[rate] or any(new[i] > old[i] for i in latencies)


class Summary:
    """Each workload has equal weight. A faster candidate has a ratio > 1."""
    def __init__(self, *, details=False):
        self.metrics = {}
        self.details = details

    def add(self, label, old, new, rate, metrics):
        if old[rate] <= 0 or new[rate] <= 0:
            raise ValueError(f"Invalid throughput in {label}")
        slower = []
        for key, i in [("Rate", rate), *metrics]:
            if old[i] <= 0 or new[i] <= 0:
                raise ValueError(f"Invalid {key} in {label}")
            ratio = new[i] / old[i] if i == rate else old[i] / new[i]
            self.metrics.setdefault(key, []).append((ratio, label))
            if self.details and ratio < 1:
                unit = "us" if " P" in key or key.startswith("P") or key == "CPU/op" else ""
                scale = 1000 if unit else 1
                slower.append(f"{key} {old[i]/scale:.3f}->{new[i]/scale:.3f}{unit} ({ratio:.4f}x)")
        if slower:
            print(f"  {label}  " + ", ".join(slower))

    def show(self):
        print("Speedup by workload (geometric mean, >1 is faster)")
        labels = list(self.metrics)
        print(f"{'Workload':16}" + "".join(f"{key:>13}" for key in labels))
        for name in dict.fromkeys(label.split("/")[0] for _, label in self.metrics["Rate"]):
            line = f"{name:16}"
            for key in labels:
                ratios = [v for v, label in self.metrics[key] if label.startswith(name + "/")]
                line += f"{geometric_mean(ratios):13.3f}" if ratios else f"{'-':>13}"
            print(line)
        print("Metric          >=1x       Min    GeoMean    Max   Slowest relative to reference")
        for metric, samples in self.metrics.items():
            low, label = min(samples)
            values = [v for v, _ in samples]
            n = sum(v >= 1 for v in values)
            print(f"{metric:<15} {n:2}/{len(values):<2}   {low:6.3f}x  {geometric_mean(values):6.3f}x  "
                  f"{max(values):6.2f}x  {label}")


def report_http(rows, check, https, summary=None):
    groups = {}
    for name, width, *sample in rows:
        p50, p95, rate, connections = map(int, sample[2:])
        if not (0 < p50 <= p95 and rate > 0 and 0 < connections <= (128 if https else 256)):
            raise ValueError(f"Invalid HTTP measurement in {name}/{width}")
        groups.setdefault((name, width), []).append(sample)
    scenarios = ("https_system", "https_fixture") if https else (
        "bot_post", "bot_sse", "opencode", "platform_post", "async_post")
    if set(groups) != {(name, width) for name in scenarios for width in ("1", "8")}:
        raise ValueError("Incomplete HTTP benchmark")
    regressions = []
    if summary is None:
        print(f"Median of 7 rounds of {128 if https else 256} validated requests. Times in us. Old -> new")
        print("Scenario       Clients    p50              p95              req/s              TCP")
    for (scenario, width), data in groups.items():
        old, new = paired(data, "old", "new", 7)
        if summary is None:
            print(f"{scenario:15}{width:>4}       {old[0]/1000:6.1f}->{new[0]/1000:6.1f}   "
                  f"{old[1]/1000:6.1f}->{new[1]/1000:6.1f}   {old[2]:6}->{new[2]:6}   "
                  f"{old[3]:4}->{new[3]:2}")
        else:
            summary.add(f"{scenario}/{width}", old, new, 2, [("P50", 0), ("P95", 1)])
        if regressed(old, new, 2, (0, 1)):
            regressions.append(f"{scenario}/{width}")
    if check and regressions:
        raise SystemExit("Regressed p50, p95 or throughput in " + ", ".join(regressions))
    return len(groups), regressions


def add_checks(cli):
    cli.add_argument("--check", action="store_true", help="Fail on lower throughput or higher P50/P95")
    cli.add_argument("--strict", action="store_true",
                     help="Also fail on higher P99 or CPU cost per operation (protocol benchmarks only)")


def report_protocol(rows, rounds=None, summary=None, *, strict=False):
    protocol, size, width, dispatch = rows[0][:4]
    echo = protocol in ("ws", "wss", "quic")
    reference = "openssl" if protocol == "quic" else "curl"
    label = "OpenSSL" if protocol == "quic" else "libcurl"
    if protocol not in ("http1", "http2", "http3", "ws", "wss", "quic"):
        raise ValueError(f"Unknown protocol {protocol}")
    if size not in ("small", "4k", "64k", "256k", "1m"):
        raise ValueError(f"Unknown payload {size}")
    window = dispatch == "window"
    if ((echo and dispatch != "echo") or (window and protocol not in ("http2", "http3")) or
            (not echo and not window and dispatch not in (("post", "fetch") if width == "1" else ("post", "batch", "async"))) or
            (protocol == "http1" and width != "1")):
        raise ValueError(f"Invalid dispatch for {protocol}/{size}/{width}")
    # Numeric columns from requests_s through cpu_cycles_per_op. Use the
    # appropriate arrival percentiles for each kind of protocol.
    samples = []
    for row in rows:
        if (len(row) != len(PROTOCOL_FIELDS) or row[:4] != rows[0][:4] or
                row[14] != rows[0][14] or row[17:19] != rows[0][17:19]):
            raise ValueError("Mixed or incomplete benchmark workloads")
        # Validate every round before reducing it to medians. A corrupt or
        # absent percentile must not make the candidate appear faster.
        values = row[4:17]
        if echo:
            if any(int(row[i]) for i in (9, 10, 13)):
                raise ValueError("Unexpected response headers for an echo")
            values[5], values[6], values[9] = row[19:22]
        elif any(map(int, row[19:22])):
            raise ValueError("Unexpected echo timings for HTTP")
        rate, b50, b95, a50, a95, conns, b99, a99, count, cpu, cycles = map(int, values[2:])
        width = int(row[2])
        if (not 1 <= width <= 32 or count <= 0 or count % width or conns != 1 or
                rate <= 0 or not 0 < b50 <= b95 <= b99 or not 0 < a50 <= a95 <= a99 or
                min(cpu, cycles, int(row[17])) < 0):
            raise ValueError(f"Invalid measurement in {protocol}/{size}/{width}")
        samples.append(values)
    old, new = paired(samples, reference, "zig", rounds)
    # Process CPU time can round to zero on Windows. Use the finer-grained
    # cycle counter on that platform, consistently for both clients.
    cpu_index = 10 if old[10] and new[10] else 9
    has_cost = bool(old[cpu_index] and new[cpu_index])
    if strict and not has_cost:
        raise ValueError("Strict checks need a comparable CPU measurement")
    measured = (1, 2, 3, 4, 6, 7, cpu_index) if strict else (1, 2, 3, 4)
    passed = not regressed(old, new, 0, measured)
    duration = "Request" if window else "Batch"
    if summary is not None:
        metrics = [(duration + " P50", 1), (duration + " P95", 2), (duration + " P99", 6),
                   ("Arrival P50", 3), ("Arrival P95", 4), ("Arrival P99", 7)]
        if has_cost:
            metrics.append(("Cycles/op" if cpu_index == 10 else "CPU/op", cpu_index))
        method = "-" + dispatch if dispatch in ("post", "window") else ""
        summary.add("/".join([protocol + method, *rows[0][1:3]]), old, new, 0, metrics)
        return passed
    rate = "msg/s" if echo else "req/s"
    mib = {"64k": 1/16, "256k": 1/4, "1m": 1}.get(size)
    bulk = f" {old[0]*mib:.1f}->{new[0]*mib:.1f} MiB/s." if mib else ""
    point = "Echo" if echo else "Headers"
    head = (
        f" {point} P50 {old[3]/1000:.1f}->{new[3]/1000:.1f} us, "
        f"P95 {old[4]/1000:.1f}->{new[4]/1000:.1f} us, P99 {old[7]/1000:.1f}->{new[7]/1000:.1f} us.")
    cpu = (f"Client cycles/op {old[10]:.0f}->{new[10]:.0f}." if cpu_index == 10 else
           f"Client CPU {old[9]/1000:.1f}->{new[9]/1000:.1f} us/op.")
    print(f"  {label} -> shared {dispatch}. {old[0]:.0f}->{new[0]:.0f} {rate} ({new[0]/old[0]:.2f}x). "
          f"{duration} P50 {old[1]/1000:.1f}->{new[1]/1000:.1f} us, "
          f"P95 {old[2]/1000:.1f}->{new[2]/1000:.1f} us, "
          f"P99 {old[6]/1000:.1f}->{new[6]/1000:.1f} us.{head}{bulk} "
          f"{cpu}", flush=True)
    return passed


def replay(path, rounds, summary=None, *, strict=False):
    with path.open(newline="") as f:
        rows = csv.reader(f)
        fields = next(rows, None)
        data = list(rows)
    if not data or any(len(r) != len(fields) for r in data):
        raise ValueError(f"Incomplete CSV in {path}")
    print(path)
    if fields == HTTP_FIELDS:
        if strict:
            raise ValueError("Legacy HTTP results have no P99 or CPU data. Use --check.")
        return report_http(data, False, data[0][0].startswith("https_"), summary)
    if fields != PROTOCOL_FIELDS:
        raise ValueError(f"Unknown benchmark columns in {path}")

    groups = {}
    for row in data:
        protocol, size, width, dispatch = row[:4]
        # Keep sample sizes, deadlines and different echo servers separate.
        key = (protocol, size, width, dispatch, row[14], row[17], row[18])
        groups.setdefault(key, []).append(row)
    regressions = []
    for key, samples in groups.items():
        label = "/".join(key[:3])
        if summary is None:
            print(label)
        if not report_protocol(samples, rounds, summary, strict=strict):
            regressions.append(label)
    return len(groups), regressions


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("files", nargs="+", type=Path)
    cli.add_argument("--rounds", type=int, help="Expected measured rounds for protocol CSVs")
    add_checks(cli)
    cli.add_argument("--summary", action="store_true", help="Range and geometric mean over the supplied workloads")
    cli.add_argument("--details", action="store_true",
                     help="Include summary and show all slower medians, including P99 and CPU")
    args = cli.parse_args()
    total = 0
    failed = []
    summary = Summary(details=args.details) if args.summary or args.details else None
    for file in args.files:
        count, failures = replay(file, args.rounds, summary, strict=args.strict)
        total += count
        failed.extend(f"{file.name}/{key}" for key in failures)
    if summary is not None:
        summary.show()
    checks = "Throughput, P50/P95/P99 and CPU" if args.strict else "Throughput and P50/P95"
    print(f"{checks} checks passed for {total-len(failed)}/{total} cases")
    if failed:
        print("Regressions in " + ", ".join(failed))
        if args.check or args.strict:
            raise SystemExit(1)
