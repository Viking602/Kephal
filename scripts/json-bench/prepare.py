"""Build the two reference programs in a new scratch directory outside the repository."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess

from gate import MANIFEST
from run import check_corpus, digest

HERE = Path(__file__).resolve().parent


def read_adapter(directory=None):
    """Validate frozen inputs before adapting the decoder, including archive overrides."""
    root = directory if directory is not None else HERE / "fixtures" / "adapter"
    suffix = "" if directory is not None else ".in"
    files = {}
    for name, expected in MANIFEST["adapter_sha256"].items():
        data = (root / (name + suffix)).read_bytes().replace(b"\r\n", b"\n")
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError(f"adapter mismatch for {name}")
        files[name] = data
    return files


def adapt_original(source):
    """Keep the pinned decoder intact, adapting only its Zig 0.18 interface in scratch."""
    return source.replace(b"n / 4 % malformed.len", b"(n / 4) % malformed.len").replace(
        b"    pub fn next(self: *Source)",
        b"""    pub fn enableDiagnostics(self: *Source, diagnostics: *json.Diagnostics) void {
        self.scanner.enableDiagnostics(diagnostics);
    }

    pub fn saveDiagnostics(self: *const Source) void {
        self.scanner.saveDiagnostics();
    }

    pub fn next(self: *Source)""",
        1,
    )


def type_of(go):
    if go.startswith("*"):
        # Nullable scalars are optional values. Recursive messages need indirection.
        return "?" + ("*" if go[1:] == "Usage" else "") + type_of(go[1:])[0], "null"
    if go.startswith("[]"):
        return "[]const " + type_of(go[2:])[0], "&.{}"
    return {
        "string": ("[]const u8", '""'), "int": ("i64", "0"), "int64": ("i64", "0"),
        "uint": ("u64", "0"), "float64": ("f64", "0"), "bool": ("bool", "false"),
        "any": ("std.json.Value", ".null"), "json.RawMessage": ("Raw", ".{}"),
    }.get(go, (go, ".{}"))


def write_schema():
    files = ("dto.go", "dto2.go")
    go = "\n".join((Path("codec") / f).read_text(encoding="utf8") for f in files)
    zig = ['const std = @import("std");', 'const Raw = @import("raw.zig").Raw;']
    for name, fields in re.findall(r"type (\w+) struct \{(.*?)\n\}", go, re.S):
        zig.append(f"pub const {name} = struct {{")
        for line in fields.splitlines():
            if not line.strip() or "parsedContent" in line:
                continue
            key = re.search(r'json:"([^,"]+)', line)[1]
            if key == "-":
                continue
            field = line.split(chr(96))[0].split()[-1]
            if name == "ClaudeRequest" and key == "tools":
                field = "json.RawMessage"  # matches ClaudeRequest.UnmarshalJSON
            kind, default = type_of(field)
            zig.append(f'    @"{key}": {kind} = {default},')
        zig.append("};")
    Path("dto.zig").write_text("\n".join(zig) + "\n", encoding="utf8")


def history_generator(repo):
    bench = (repo / "daemon/src/history_bench.zig").read_text(encoding="utf8")
    body = bench[bench.index("    var buf: [24576]"):bench.index("        try out.append(line")]
    widths = next(line for line in bench.splitlines() if line.startswith("const widths = "))
    code = '''const std = @import("std");
const row_count = 128;
''' + widths + '''
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.append(a, '[');
''' + body + '''
        if (i != 0) try data.append(a, ',');
        try data.appendSlice(a, line[0..line.len-1]);
    }
    try data.append(a, ']');
    try std.Io.Dir.cwd().writeFile(init.io, .{.sub_path="K128.json", .data=data.items});
}
'''
    Path("history.zig").write_text(code, encoding="utf8")


def read(*cmd):
    return subprocess.check_output(cmd, text=True).strip()


def build_decoder(zig, name, profile):
    root, objects = "zbench.zig", []
    opt = "ReleaseSafe" if profile.endswith("-safe") else "ReleaseFast"
    flags = ["-O", opt, "-fllvm", "-lc"]
    selected = "native"
    if profile == "native":
        target = ["-mcpu=native"]
    else:
        if platform.machine().lower() not in ("amd64", "x86_64") or platform.system() not in ("Windows", "Linux"):
            raise ValueError("portable profiles require x86-64 Windows or Linux")
        target = ["-target", "x86_64-windows-gnu" if os.name == "nt" else "x86_64-linux-gnu"]
        selected = "baseline"
    variants = {}
    if profile.startswith("portable-"):
        root = "portable.zig"
        shutil.copy(HERE / root, root)
        common = "baseline+avx2+bmi+bmi2+popcnt+lzcnt"
        variants = dict(avx2=common, vbmi=common + "+avx512vbmi+avx512vbmi2+avx512vl+avx512dq")
        for level, cpu in variants.items():
            obj = level + (".obj" if os.name == "nt" else ".o")
            subprocess.run([zig, "build-obj", "timeline_json/kernels.zig", *flags, *target,
                            "-mcpu=" + cpu, "-femit-bin=" + obj], check=True)
            objects.append(obj)
    subprocess.run([zig, "build-exe", root, *objects, *flags, *target, "-femit-bin=" + name], check=True)
    if objects:
        selected = subprocess.check_output([Path(name).resolve(), "--print-isa"], text=True,
                                           stderr=subprocess.STDOUT).strip()
        if selected not in ("baseline", "avx2", "avx512vbmi2"):
            raise ValueError("unexpected runtime feature selection")
    return dict(profile=profile, flags=" ".join(flags + target), kernels=variants, selected=selected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir", type=Path)
    parser.add_argument("--repo", type=Path, default=HERE.parents[1])
    parser.add_argument("--moego", type=Path, required=True, help="clean, pinned MoeGo checkout")
    parser.add_argument("--adapter", type=Path, help="override bundled fixtures with an unpacked replay adapter")
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--profile", default="native",
                        choices=("native", "portable-fast", "portable-safe", "baseline-fast", "baseline-safe"),
                        help="native CPU, portable CPU dispatch or generic code without dispatch")
    parser.add_argument("--goamd64", choices=("v1", "v4"), default="v1",
                        help="keep the v1 reference or build a separate v4 control on compatible CPUs")
    args = parser.parse_args()
    repo, moego, work = (p.resolve() for p in (args.repo, args.moego, args.workdir))
    if work.is_relative_to(repo) or work.is_relative_to(moego):
        raise ValueError("use a new scratch directory outside both repositories")
    zig = shutil.which(args.zig)
    zig_version = (repo / ".zigversion").read_text().strip()
    if not zig or read(zig, "version") != zig_version:
        raise RuntimeError(f"Zig {zig_version} required")
    os.environ.update(GOWORK="off", GOTOOLCHAIN="go1.27.4", GOAMD64=args.goamd64, CGO_ENABLED="0",
                      GOFLAGS="", GOEXPERIMENT="", GOPROXY="off")
    if read("go", "env", "GOVERSION") != "go1.27.4":
        raise RuntimeError("Go 1.27.4 required")
    if (read("git", "-C", moego, "rev-parse", "HEAD") != MANIFEST["moego"] or
            read("git", "-C", moego, "status", "--porcelain")):
        raise RuntimeError(f"expected clean MoeGo checkout at {MANIFEST['moego']}")
    adapter = read_adapter(args.adapter)
    work.mkdir(parents=True, exist_ok=False)
    os.chdir(work)
    for name in ("timeline_json.zig", "protocol.zig", "tailnet.zig"):
        shutil.copy(repo / "shared/src" / name, name)
    shutil.copytree(repo / "shared/src/timeline_json", "timeline_json")
    for name in ("zbench.zig", "meter.zig", "raw.zig"):
        shutil.copy(HERE / name, name)
    Path("original.zig").write_bytes(adapt_original(adapter["original.zig"]))
    Path("run.go").write_bytes(adapter["run.go"])
    for package in ("codec", "race"):
        Path(package).mkdir()
        for source in (moego / "bench/json" / package).glob("*.go"):
            if source.name in {"data.go", "data2.go", "data3.go", "dto.go", "dto2.go"}:
                shutil.copy(source, package)
    Path("codec/engine.go").write_bytes(adapter["engine.go"])
    module = adapter["go.mod"].decode("utf8")
    Path("go.mod").write_text(module.replace("./moego", json.dumps(moego.as_posix(), ensure_ascii=False)),
                              encoding="utf8")
    write_schema()
    history_generator(repo)
    go_exe = "mg.exe" if os.name == "nt" else "mg"
    for cmd in (
        [zig, "fmt", "dto.zig", "history.zig"],
        [zig, "run", "history.zig", "-O", "ReleaseFast", "-fllvm"],
        ["go", "build", "-o", go_exe, "."],
        [work / go_exe, "create"],
    ):
        subprocess.run(cmd, check=True)
    check_corpus()
    binaries = (go_exe, "zbench.exe" if os.name == "nt" else "zbench")
    configuration = build_decoder(zig, binaries[1], args.profile)
    info = dict(moego=MANIFEST["moego"], baseline=MANIFEST["baseline"], go=read("go", "version"),
                goamd64=args.goamd64, executables={name: digest(Path(name)) for name in binaries},
                zig=read(zig, "version"), **configuration,
                sources={path.as_posix(): digest(path) for path in sorted(Path(".").rglob("*.zig"))})
    Path("build.json").write_text(json.dumps(info, indent=2) + "\n", encoding="utf8")


if __name__ == "__main__":
    main()
