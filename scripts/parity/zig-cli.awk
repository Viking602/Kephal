# Extract Zig CLI surface from daemon/src/main.zig and daemon/src/cli/*.zig (each file before its first test block).
# A command file registers a subcommand as a table row: .{ .command = "name", .run = fn }.
# Emits: "<entry><TAB><file>:line" for subcommands (eql on cmd) and flags (eql on raw_args[...]).
FNR==1 { base=FILENAME; sub(/.*\//,"",base); intest=0; intable="" }
/^test "/ { intest=1 }
intest { next }
{
  t=$0; while (match(t, /eql\(u8, cmd, "[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /eql\(u8, raw_args\[[a-z0-9]+\], "-[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  # A command group (cli/args.zig) declares subcommands as Sub rows and their
  # flags in named Flag tables: .{ .path = "flow run", .flags = &run_flags, ... }
  # and pub const run_flags = [_]Flag{ .{ .flag = "--goal", ... }, };
  # Every Sub also accepts --help (args.zig parse). A path can hold the Go usage words,
  # for example "ctl <METHOD> [JSON|-]". Flag table names are global over all files.
  if (match($0, /\.path = "[^"]+", \.flags = &[a-z.]*[a-z_]+/)) {
    m=substr($0,RSTART,RLENGTH); p=m; sub(/^[^"]*"/,"",p); sub(/".*/,"",p)
    tb=m; sub(/.*&/,"",tb); sub(/.*\./,"",tb)
    nsub++; subp[nsub]=p; subt[nsub]=tb; subw[nsub]=base ":" FNR
    print p "\t" base ":" FNR; print p " --help\t" base ":" FNR
  }
  if (match($0, /const [a-z_]+ = \[_\]Flag\{/)) { tb=substr($0,RSTART+6,RLENGTH-6); sub(/ .*/,"",tb); intable=tb; flagn[tb]+=0 }
  if (intable != "") {
    t=$0; while (match(t, /\.flag = "-[a-z-]+"/)) { f=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",f); sub(/"$/,"",f); flagn[intable]++; flagv[intable, flagn[intable]]=f; flagw[intable, flagn[intable]]=base ":" FNR; t=substr(t,RSTART+RLENGTH) }
    if ($0 ~ /^\};/) intable=""
  }
  t=$0; while (match(t, /\.command = "[a-z-]+"/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
}

END { for (i=1; i<=nsub; i++) { tb=subt[i]; for (j=1; j<=flagn[tb]; j++) print subp[i] " " flagv[tb, j] "\t" flagw[tb, j] } }
