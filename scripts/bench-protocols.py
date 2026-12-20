"""Compare one warm connection with libcurl or, for direct QUIC only, OpenSSL."""
import argparse
import asyncio
from contextlib import asynccontextmanager
import csv
import os
import secrets
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from aioquic.asyncio import QuicConnectionProtocol, serve
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import HandshakeCompleted, StreamDataReceived
from http_results import PROTOCOL_FIELDS, add_checks, report_protocol
from http_build import ROOT, build
from http_fixtures import certificates, HOST, DNS, tls, ws_serve, ws_peer


@asynccontextmanager
async def http_server(folder, caddy):
    # TCP and UDP ephemeral ranges can have different exclusions on Windows.
    for attempt in range(64):
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
            try:
                # A preceding cold-connection benchmark may fill most of
                # the ephemeral TCP range with TIME_WAIT sockets.
                udp.bind((HOST, 0 if attempt < 8 else 20000 + secrets.randbelow(26000)))
                port = udp.getsockname()[1]
                tcp.bind((HOST, port))
            except OSError:
                continue
            break
    else:
        raise RuntimeError("No available loopback port for both TCP and UDP")
    # Serve literal response bodies from memory, including the larger case.
    config = """{
    admin off
    persist_config off
    auto_https off
    servers {
        protocols h1 h2 h3
    }
}
https://%s:%d {
    bind 127.0.0.1
    tls server.pem key.pem
    @echo {
        method POST
        path /post
    }
    respond @echo "{http.request.body}" 200
    respond /small "ok" 200
    respond /4k "%s" 200
    respond /64k "%s" 200
}
""" % (DNS, port, "x" * 4096, "x" * 65536)
    (folder / "Caddyfile").write_text(config, encoding="utf-8")
    env = dict(os.environ, APPDATA=str(folder), HOME=str(folder), USERPROFILE=str(folder),
               LOCALAPPDATA=str(folder), XDG_CONFIG_HOME=str(folder), XDG_DATA_HOME=str(folder))
    with (folder / "server.log").open("wb") as log:
        server = await asyncio.create_subprocess_exec(
            caddy, "run", "--config", "Caddyfile", "--adapter", "caddyfile",
            cwd=folder, env=env, stderr=log, stdout=log,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        try:
            start = time.monotonic()
            while time.monotonic() - start < 8 and server.returncode is None:
                try:
                    _, writer = await asyncio.open_connection(HOST, port)
                    writer.close()
                    await writer.wait_closed()
                    break
                except OSError:
                    await asyncio.sleep(.03)
            else:
                raise RuntimeError((folder / "server.log").read_text()[-1800:])
            yield port
        finally:
            if server.returncode is None:
                server.terminate()
            await server.wait()


@asynccontextmanager
async def backend(folder, caddy, protocol):
    if protocol == "quic":
        connections = 0

        class Echo(QuicConnectionProtocol):
            def quic_event_received(self, event):
                nonlocal connections
                if isinstance(event, HandshakeCompleted):
                    if event.alpn_protocol != "kephal-echo":
                        raise ValueError("wrong ALPN")
                    connections += 1
                elif isinstance(event, StreamDataReceived):
                    self._quic.send_stream_data(event.stream_id, event.data,
                                                end_stream=event.end_stream)

        config = QuicConfiguration(is_client=False, alpn_protocols=["kephal-echo"], idle_timeout=180)
        config.load_cert_chain(folder / "server.pem", folder / "key.pem")
        server = await serve(HOST, 0, configuration=config, create_protocol=Echo)
        try:
            udp = server._transport.get_extra_info("socket")
            for option in (socket.SO_RCVBUF, socket.SO_SNDBUF):
                udp.setsockopt(socket.SOL_SOCKET, option, 1 << 20)
            yield udp.getsockname()[1]
            if connections != 2:
                raise RuntimeError(f"expected two QUIC handshakes, saw {connections}")
        finally:
            server.close()
    elif protocol in ("ws", "wss"):
        ssl = tls(folder, "http/1.1") if protocol == "wss" else None
        # Keep enough room to echo a complete 32 x 64 KiB burst while
        # both clients are still submitting that burst.
        async with ws_serve(ws_peer, HOST, 0, ssl=ssl, compression=None,
                            write_limit=4 << 20, close_timeout=.2, ping_interval=None) as server:
            yield server.sockets[0].getsockname()[1]
    else:
        async with http_server(folder, caddy) as port:
            yield port


def ssl_libraries(directory):
    if os.name == "nt":
        names = ("libcrypto-3-x64.dll", "libssl-3-x64.dll")
    elif sys.platform == "darwin":
        names = ("libcrypto.3.dylib", "libssl.3.dylib")
    else:
        names = ("libcrypto.so.3", "libssl.so.3")
    return [str(directory.resolve() / n) if directory else n for n in names]


@asynccontextmanager
async def native_echo(folder, exe, libs, env, expected):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind((HOST, 0))
        port = s.getsockname()[1]
    server = await asyncio.create_subprocess_exec(
        exe, "serve", str(port), *libs, cwd=folder, env=env, stderr=subprocess.PIPE)
    try:
        line = await asyncio.wait_for(server.stderr.readline(), timeout=10)
        if line.strip() != b"ready":
            raise RuntimeError(f"OpenSSL QUIC server startup failed {line.decode(errors='replace')}")
        yield port
        _, raw = await asyncio.wait_for(server.communicate(), timeout=15)
        if server.returncode or raw.strip() != f"served,{expected}".encode():
            raise RuntimeError(f"Expected {expected} echoes. OpenSSL server reported {raw[-1200:]!r}")
    finally:
        if server.returncode is None:
            server.kill()
            await server.wait()


async def run(folder, exe, args):
    rows = []
    regressions = []
    env = dict(os.environ)
    if args.curl_bin:
        env["PATH"] = str(args.curl_bin.resolve()) + os.pathsep + env["PATH"]
    libs = ssl_libraries(args.openssl_dir)
    for protocol in args.protocols:
        peer = args.quic_peer if protocol == "quic" else "websockets" if protocol in ("ws", "wss") else "caddy"
        # One physical connection, without HTTP/1.1 pipelining.
        cases = [(n, size) for size in args.payload for n in args.width if protocol != "http1" or n == 1]
        if not cases:
            continue
        # Give each raw QUIC pair a fresh UDP socket. Late resets from
        # clients of the previous run must not disturb a new handshake.
        groups = [[case] for case in cases] if protocol == "quic" else [cases]
        for group in groups:
            if peer == "openssl":
                service = native_echo(folder, exe, libs, env, args.samples * (args.rounds + 1) * 2)
            else:
                service = backend(folder, args.caddy, protocol)
            async with service as port:
                for width, size in group:
                    print(f"Testing {protocol} against {peer} with {width} in flight, {size}", flush=True)
                    cmd = [exe, protocol, str(port), str(width), size, str(args.samples),
                           str(args.rounds), args.dispatch, str(args.timeout_ms)]
                    if protocol == "quic":
                        cmd.extend(libs)
                    process = await asyncio.create_subprocess_exec(*cmd, cwd=folder, env=env,
                                                                   stderr=subprocess.PIPE)
                    try:
                        _, raw = await asyncio.wait_for(process.communicate(), 180)
                    finally:
                        if process.returncode is None:
                            process.kill()
                            await process.wait()
                    result = raw.decode(errors="replace")
                    if process.returncode:
                        raise RuntimeError(f"driver exited with {process.returncode} {result[-1800:]}")
                    samples = [row[1:] for row in csv.reader(result.splitlines()) if row and row[0] == "sample"]
                    reference = "openssl" if protocol == "quic" else "curl"
                    expected = {(client, str(i)) for i in range(args.rounds + 1) for client in (reference, "zig")}
                    if len(samples) != len(expected) or {(r[4], r[5]) for r in samples} != expected or any(
                            len(r) != 17 or r[:3] != [protocol, size, str(width)] or
                            r[11] != "1" or r[14] != str(args.samples) for r in samples):
                        raise RuntimeError(result[-1800:])
                    group_rows = [csv_sample(row, args.timeout_ms, peer) for row in samples]
                    if args.dispatch in ("post", "window") and any(row[3] != args.dispatch for row in group_rows):
                        raise RuntimeError(f"{args.dispatch} driver mismatch")
                    rows.extend(group_rows)
                    if not report_protocol(group_rows, args.rounds, strict=args.strict):
                        regressions.append(f"{protocol}/{size}/{width}")
    return rows, regressions


def csv_sample(row, timeout_ms, peer):
    # The driver measures one arrival per operation. Keep HTTP headers
    # and echo completion in separate columns so they cannot be pooled.
    result = row + [str(timeout_ms), peer]
    arrival = [9, 10, 13]
    if row[0] not in ("ws", "wss", "quic"):
        return result + ["0"] * len(arrival)
    result.extend(row[i] for i in arrival)
    for i in arrival:
        result[i] = "0"
    return result


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--caddy", default="caddy")
    cli.add_argument("--curl-lib", type=Path, help="Path to libcurl import library")
    cli.add_argument("--curl-bin", type=Path, help="Directory with libcurl DLL")
    cli.add_argument("--driver", type=Path)
    cli.add_argument("--quic-peer", choices=["openssl", "aioquic"], default="openssl",
                     help="QUIC echo peer. The OpenSSL peer dedicates one process to polling during the test.")
    cli.add_argument("--openssl-dir", type=Path, help="OpenSSL 3.5+ libssl and libcrypto directory for direct QUIC")
    cli.add_argument("--csv", type=Path)
    cli.add_argument("--samples", type=int, default=2048)
    cli.add_argument("--rounds", type=int, default=7)
    cli.add_argument("--timeout-ms", type=int, default=0, help="Total HTTP transfer deadline for both clients")
    cli.add_argument("--dispatch", choices=["async", "batch", "post", "window"], default="async",
                     help="GET via start, fetchBatch or a continuous completion window, or POST with full upload echo and local header callback")
    cli.add_argument("--width", type=int, nargs="+", default=[1, 8, 32])
    cli.add_argument("--payload", choices=["small", "4k", "64k", "256k", "1m"],
                     nargs="+", default=["small", "4k"], help="256k and 1m require --dispatch post")
    cli.add_argument("--protocols", choices=["http1", "http2", "http3", "ws", "wss", "quic"], nargs="+", default=["http1", "http2", "http3", "ws", "wss"])
    add_checks(cli)
    args = cli.parse_args()
    if args.dispatch == "window" and not set(args.protocols) <= {"http2", "http3"}:
        cli.error("For --dispatch window specify --protocols http2 http3")
    if args.dispatch != "post" and set(args.payload) & {"256k", "1m"}:
        cli.error("large transfers require --dispatch post")
    if os.name == "nt" and not args.driver and not args.curl_lib:
        cli.error("Windows builds require --curl-lib pointing to the libcurl import library")
    if args.rounds < 1 or args.samples < 1 or any(n < 1 or n > 32 or args.samples % n for n in args.width):
        cli.error("Use 1..32 simultaneous streams and a multiple of each width as the sample count")
    if args.dispatch == "post" and any(p in ("ws", "wss", "quic") for p in args.protocols):
        cli.error("For POST choose HTTP protocols, e.g. --protocols http1 http2 http3")
    if not 0 <= args.timeout_ms <= 2**31 - 1 or (args.timeout_ms and any(p in ("ws", "wss", "quic") for p in args.protocols)):
        cli.error("Use --timeout-ms only for HTTP, between 0 and 2147483647")
    if args.protocols == ["http1"] and 1 not in args.width:
        cli.error("HTTP/1.1 uses width 1 on a single connection")
    if "quic" in args.protocols and os.name == "nt" and not args.openssl_dir:
        cli.error("For direct QUIC on Windows specify --openssl-dir containing the x64 DLLs")
    if args.caddy != "caddy":
        args.caddy = str(Path(args.caddy).resolve())
    with tempfile.TemporaryDirectory(prefix="kephal-protocol-perf-") as tmp:
        folder = Path(tmp)
        certificates(folder)
        shutil.copyfile(ROOT / "scripts/bench-protocols.zig", folder / "test.zig")
        shutil.copyfile(ROOT / "scripts/bench-quic.zig", folder / "bench-quic.zig")
        exe = args.driver.resolve() if args.driver else build(
            folder, "test.zig", curl_lib=args.curl_lib, native=not args.curl_lib)
        rows, regressions = asyncio.run(run(folder, exe, args))
    if args.csv:
        with args.csv.open("w", newline="") as output:
            writer = csv.writer(output, lineterminator="\n")
            writer.writerow(PROTOCOL_FIELDS)
            writer.writerows(rows)
    if (args.check or args.strict) and regressions:
        raise SystemExit("Regressions in " + ", ".join(regressions))


if __name__ == "__main__":
    main()
