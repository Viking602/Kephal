# Extract Zig CLI surface from daemon/src/main.zig and daemon/src/cli/*.zig (each file before its first test block).
# A command file registers a subcommand as a table row: .{ .command = "name", .run = fn }.
# Emits: "<entry><TAB><file>:line" for subcommands (eql on cmd) and flags (eql on raw_args[...]).
FNR==1 { base=FILENAME; sub(/.*\//,"",base); intest=0 }
/^test "/ { intest=1 }
intest { next }
{
  t=$0; while (match(t, /eql\(u8, cmd, "[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /eql\(u8, raw_args\[[a-z0-9]+\], "-[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /\.command = "[a-z-]+"/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"$/,"",m); print m "\t" base ":" FNR; t=substr(t,RSTART+RLENGTH) }
}
