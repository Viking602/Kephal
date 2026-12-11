# Extract Zig CLI surface from daemon/src/main.zig (fn main only, before the first test block).
# Emits: "<entry><TAB>main.zig:line" for subcommands (eql on cmd) and flags (eql on raw_args[...]).
/^test "/ { exit }
{
  t=$0; while (match(t, /eql\(u8, cmd, "[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\tmain.zig:" FNR; t=substr(t,RSTART+RLENGTH) }
  t=$0; while (match(t, /eql\(u8, raw_args\[[a-z0-9]+\], "-[a-z-]+"\)/)) { m=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",m); sub(/"\)$/,"",m); print m "\tmain.zig:" FNR; t=substr(t,RSTART+RLENGTH) }
}
