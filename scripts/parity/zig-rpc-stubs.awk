# For each Zig RPC handler branch, report body size and constant-return stubs.
# Emits: method<TAB>file:line<TAB>body_lines<TAB>flag   (flag: CONST_RETURN | OK)
function flush(   i, m) {
  if (cur == "") return
  flag = (constret && other == 0) ? "CONST_RETURN" : "OK"
  n = split(cur, ms, " ")
  for (i=1;i<=n;i++) print ms[i] "\t" curloc "\t" nlines "\t" flag
  cur=""
}
FNR==1 { flush(); base=FILENAME; sub(/.*\/daemon\/src\//,"",base); intest=0 }
/^test "/ { flush(); intest=1 }
intest { next }
/^[ ]{8}if \((std\.mem\.(eql|startsWith)\(u8, method|$)/ || /^[ ]{8}if \(std\.mem\.(eql|startsWith)\(u8, method/ {
  flush(); cur=""; s=$0; curloc=base ":" FNR; nlines=0; constret=0; other=0
  while (match(s, /(eql|startsWith)\(u8, method, "[^"]*"\)/)) { t=substr(s,RSTART,RLENGTH); p=(t ~ /^startsWith/)?"PREFIX:":""; sub(/^[^"]*"/,"",t); sub(/"\)$/,"",t); cur=cur " " p t; s=substr(s,RSTART+RLENGTH) }
  next
}
cur != "" && /^[ ]{12}std\.mem\.eql\(u8, method/ {
  s=$0; while (match(s, /eql\(u8, method, "[^"]*"\)/)) { t=substr(s,RSTART,RLENGTH); sub(/^[^"]*"/,"",t); sub(/"\)$/,"",t); cur=cur " " t; s=substr(s,RSTART+RLENGTH) }
  next
}
cur != "" && /^[ ]{8}\}/ { flush(); next }
cur != "" { nlines++; if ($0 ~ /^[ \t]*[{}]?[ \t]*$/) next; if ($0 ~ /return (try )?a\.dupe\(u8, "/ || $0 ~ /\.body = try a\.dupe\(u8, "/ || $0 ~ /return error\./) constret=1; else other++ }
END { flush() }
