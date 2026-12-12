# Extract daemon RPC method names from Zig daemon/src/core/{actor,rpc/*,router}.zig.
# Domain files register a method as a table row: .{ .method = "x.y", .handle = fn }.
# Emits: method<TAB>file:line ; prefix routes emit "PREFIX:<p>".
# Stops at the first top-level test block so test calls are not counted.
FNR==1 { base=FILENAME; sub(/.*\/daemon\/src\//,"",base); intest=0 }
/^test "/ { intest=1 }
intest { next }
{
  s=$0
  while (match(s, /eql\(u8, (method|req\.value\.method), "[^"]*"\)/)) {
    t=substr(s,RSTART,RLENGTH); sub(/^[^"]*"/,"",t); sub(/"\)$/,"",t)
    print t "\t" base ":" FNR
    s=substr(s,RSTART+RLENGTH)
  }
  s=$0
  while (match(s, /\.method = "[^"]*"/)) {
    t=substr(s,RSTART,RLENGTH); sub(/^[^"]*"/,"",t); sub(/"$/,"",t)
    print t "\t" base ":" FNR
    s=substr(s,RSTART+RLENGTH)
  }
  s=$0
  while (match(s, /startsWith\(u8, method, "[^"]*"\)/)) {
    t=substr(s,RSTART,RLENGTH); sub(/^[^"]*"/,"",t); sub(/"\)$/,"",t)
    print "PREFIX:" t "\t" base ":" FNR
    s=substr(s,RSTART+RLENGTH)
  }
}
