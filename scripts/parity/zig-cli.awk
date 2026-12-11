# Extract Zig CLI surface from daemon/src/main.zig and daemon/src/cli/*.zig (each file before its first test block).
# A command file registers a subcommand as a table row: .{ .command = "name", .run = fn }.
# A command file declares each command path and its flags as an args.Spec value (daemon/src/cli/args.zig):
#   .path = "relay pair", and one .flag = "--out" per flag, each on one line after its .path.
# Emits: "<entry><TAB><file>:line" for subcommands (eql on cmd), flags (eql on raw_args[...]),
# Spec paths, "<path> --help" (args.parse answers -h and --help for every Spec) and "<path> <flag>".
FNR==1 { base=FILENAME; sub(/.*\//,"",base); intest=0; path="" }
/^test "/ { intest=1 }
intest { next }
{
  t=$0; while (match(t, /eql\(u8, cmd, "[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /eql\(u8, raw_args\[[a-z0-9]+\], "-[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /\.command = "[a-z-]+"/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; if (match(t, /\.path = "[^"]+"/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"$/,"",m); path=m; print path "\t" base ":" FNR; print path " --help\t" base ":" FNR }
  t=$0; while (path != "" && match(t, /\.flag = "-[a-z-]+"/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"$/,"",m); print path " " m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
}
