"""Loopback interoperability tests. See docs/http-client.md for test dependencies."""
import argparse
import asyncio
from pathlib import Path
import shutil
import tempfile

from http_build import ROOT, build
from http_fixtures import PROXIES, TLS12, certificates, peer


MODES = ["h2c", "http2", *TLS12, "http3", "quic", "loss", "mtu", "delayed", "http1", "ws", "wss", "ws-h2c", "ws-h2", "ws-h3", "ws-fallback", *PROXIES]


async def run(folder, exe, modes):
    for mode in modes:
        if mode not in MODES:
            raise SystemExit(f"Unknown mode {mode}. Choose from {', '.join(MODES)}")
        work = folder
        if mode == "http2-tls12-rsa":
            work = folder / "rsa"
            work.mkdir(exist_ok=True)
            certificates(work, rsa_leaf=True)
        async with peer(work, mode) as port:
            print("Testing", mode, flush=True)
            process = await asyncio.create_subprocess_exec(exe, mode, str(port), cwd=work)
            try:
                await asyncio.wait_for(process.wait(), timeout=50)
            finally:
                if process.returncode is None:
                    process.kill()
                    await process.wait()
            if process.returncode != 0:
                raise SystemExit(f"{mode} failed with exit code {process.returncode}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--driver", type=Path, help="Reuse an existing Zig test executable")
    cli.add_argument("--optimize", default="Debug")
    cli.add_argument("modes", nargs="*", default=MODES)
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="kephal-protocols-") as tmp:
        folder = Path(tmp)
        certificates(folder)
        shutil.copyfile(ROOT / "scripts/http-test.zig", folder / "test.zig")
        binary = args.driver.resolve() if args.driver else build(folder, "test.zig", optimize=args.optimize)
        asyncio.run(run(folder, binary, args.modes))
