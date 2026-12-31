"""Run the HTTP/1.1 loopback comparison with the pinned Zig compiler and Git."""
import argparse
import asyncio
import csv
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from http_results import HTTP_FIELDS, report_http as report
from http_build import ROOT, build


def original(ref, path):
    return subprocess.check_output(["git", "show", f"{ref}:daemon/src/{path}"], cwd=ROOT)


def opencode(source):
    def function(name):
        begin = source.index(b"fn " + name + b"(")
        return source[begin:source.index(b"\n}", begin) + 2]

    code = function(b"opencodeHttpReq")
    if b"opencodeHttpReqTimeout(" in code:
        code += b"\n\n" + function(b"opencodeHttpReqTimeout")
    return (b'const std = @import("std");\nconst shared = @import("shared");\n'
            b'const Allocator = std.mem.Allocator;\npub ' + code)


async def compare_https(folder, exe, context):
    accepted = 0
    served = 0

    async def handle(reader, writer):
        nonlocal accepted, served
        accepted += 1
        try:
            while True:
                raw = await reader.readuntil(b"\r\n\r\n")
                lines = raw.lower().split(b"\r\n")
                if lines[0] != b"post /json http/1.1" or b"content-length: 2" not in lines:
                    raise AssertionError(lines)
                if await reader.readexactly(2) != b"{}":
                    raise AssertionError("unexpected JSON request")
                body = b'{"result":"ok"}'
                close = b"connection: close" in lines
                headers = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                if close:
                    headers += b"Connection: close\r\n"
                writer.write(headers + b"Content-Length: %d\r\n\r\n" % len(body) + body)
                await writer.drain()
                served += 1
                if close:
                    break
        except (asyncio.IncompleteReadError, ConnectionResetError):
            pass
        finally:
            writer.close()

    rows = []
    async with await asyncio.start_server(handle, "127.0.0.1", 0, ssl=context) as server:
        url = f"https://127.0.0.1:{server.sockets[0].getsockname()[1]}/json"
        for iteration in range(8):
            for roots in ("system", "fixture"):
                for width in (1, 8):
                    for client in (("old", "new") if iteration % 2 == 0 else ("new", "old")):
                        accepted = served = 0
                        # A selector loop can serve TLS on Windows but cannot
                        # run subprocess transports. Run the blocking driver
                        # outside the loop and enforce the same deadline.
                        driver = await asyncio.to_thread(
                            subprocess.run, [exe, url, str(width), client, str(iteration), roots],
                            cwd=folder, stderr=subprocess.PIPE, timeout=60)
                        output = driver.stderr.decode(errors="replace")
                        result = [r[1:] for r in csv.reader(output.splitlines()) if r and r[0] == "sample"]
                        if driver.returncode or len(result) != 1 or served != 128:
                            raise RuntimeError(f"{client} HTTPS {roots}/{width}, {accepted} connections, {served} requests, {output[-1500:]}")
                        if not 1 <= accepted <= (width if client == "new" else 128):
                            raise RuntimeError(f"unexpected TLS connection count {accepted}")
                        result[0][0] = "https_" + roots
                        result[0][-1] = str(accepted)
                        rows.extend(result)
            print(f"HTTPS round {iteration} completed", flush=True)
    return rows


def https_driver(folder, src, original_bot):
    from cryptography import x509
    from cryptography.hazmat.primitives.serialization import Encoding
    from http_fixtures import certificates, tls
    certificates(folder)
    root = x509.load_pem_x509_certificate((folder / "ca.pem").read_bytes())
    (src / "fixture.der").write_bytes(root.public_bytes(Encoding.DER))
    # std.http.Client keys the platform rescan off 'now == null'. Reproduce
    # that initialization explicitly and add our in-memory CA before dialing.
    marker = b"    defer client.deinit();"
    if original_bot.count(marker) != 1:
        raise ValueError("incompatible HTTPS baseline")
    original_bot = original_bot.replace(
        marker, marker + b'\n    client.now = try @import("root").benchmarkTrust(&client.ca_bundle, client.allocator, io);')
    (src / "bot/llm/baseline.zig").write_bytes(original_bot + b"\npub const fixture_ca = true;\n")
    exe = build(folder, "src/bench.zig", native=True)
    context = tls(folder, "http/1.1")
    if sys.platform == "win32":
        # A peer reset can interrupt Proactor's socket shutdown before
        # detaching it from the server. Then wait_closed never returns.
        with asyncio.Runner(loop_factory=asyncio.SelectorEventLoop) as runner:
            return runner.run(compare_https(folder, exe, context))
    return asyncio.run(compare_https(folder, exe, context))


def run(folder, baseline, https):
    src = folder / "src"
    shutil.copytree(ROOT / "daemon/src", src)
    shutil.copyfile(ROOT / "scripts/bench-http.zig", src / "bench.zig")
    # Recreate the previous, already pooled WinHTTP/libcurl implementation.
    # Only the temporary benchmark tree links the native HTTP stacks.
    (src / "net/http.zig").write_bytes(original(baseline, "net/http.zig"))
    (src / "net/socks5.zig").write_bytes(original(baseline, "net/socks5.zig"))
    # Match the LF blobs returned by git show even with core.autocrlf enabled.
    patch = (ROOT / "scripts/bench-http-pooled.patch").read_bytes().replace(b"\r\n", b"\n")
    subprocess.run(["git", "apply", "-p2"], input=patch, cwd=folder, check=True)
    (src / "bot/llm/baseline.zig").write_bytes(original(baseline, "bot/llm/transport.zig"))
    (src / "before.zig").write_bytes(opencode(original(baseline, "runtime/executor.zig")))
    (src / "after.zig").write_bytes(opencode((src / "runtime/executor.zig").read_bytes()))
    if https:
        return https_driver(folder, src, (src / "bot/llm/baseline.zig").read_bytes())
    exe = build(folder, "src/bench.zig", native=True)
    result = subprocess.run([exe], cwd=folder, stderr=subprocess.PIPE, text=True, timeout=150)
    if result.returncode:
        raise RuntimeError(result.stderr[-2500:])
    return [row[1:] for row in csv.reader(result.stderr.splitlines()) if row and row[0] == "sample"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--https", action="store_true", help="Run cold-to-warm Bot HTTPS with a temporary CA")
    parser.add_argument("--baseline", default="ec1090c", help="Git revision before the HTTP migration")
    parser.add_argument("--csv", type=Path, help="save each measurement, including round zero")
    parser.add_argument("--check", action="store_true", help="fail on latency or throughput regression")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="kephal-http-bench-") as temp:
        measurements = run(Path(temp), args.baseline, args.https)
    if args.csv:
        with args.csv.open("w", newline="") as output:
            writer = csv.writer(output, lineterminator="\n")
            writer.writerow(HTTP_FIELDS)
            writer.writerows(measurements)
    report(measurements, args.check, args.https)
