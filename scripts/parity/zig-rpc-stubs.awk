# For each Zig RPC handler branch, report body size and constant-return stubs.
# Emits: method<TAB>file:line<TAB>body_lines<TAB>flag   (flag: CONST_RETURN | OK)
function flush(   i, m) {
  if (cur == "") return
  flag = (constret && other == 0) ? "CONST_RETURN" : "OK"
  n = split(cur, ms, " ")
  for (i=1;i<=n;i++) print ms[i] "\t" curloc "\t" nlines "\t" flag
  cur=""
}
function classify() {
  nlines++; if ($0 ~ /^[ \t]*[{}]?[ \t]*$/) return
  if ($0 ~ /return (try )?(ctx\.)?a\.dupe\(u8, "/ || $0 ~ /\.body = try a\.dupe\(u8, "/ || $0 ~ /return error\./) constret=1; else other++
}
FNR==1 { flush(); base=FILENAME; sub(/.*\/daemon\/src\//,"",base); intest=0; infn=0; split("", reg) }
/^test "/ { flush(); intest=1 }
intest { next }
# Domain files (core/rpc/*.zig): a table row maps methods to a handler fn; that fn body is the handler.
/\.method = "[^"]*", \.handle = [A-Za-z0-9_]+/ {
  s=$0; match(s, /\.method = "[^"]*"/); m=substr(s,RSTART+11,RLENGTH-12)
  match(s, /\.handle = [A-Za-z0-9_]+/); h=substr(s,RSTART+10,RLENGTH-10)
  reg[h]=reg[h] " " m; next
}
/^(pub )?fn [A-Za-z0-9_]+\(/ {
  s=$0; sub(/^(pub )?fn /,"",s); sub(/\(.*/,"",s)
  if (s in reg) { flush(); cur=reg[s]; curloc=base ":" FNR; nlines=0; constret=0; other=0; infn=1; next }
}
infn && /^\}/ { flush(); infn=0; next }
infn { classify(); next }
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
cur != "" { classify() }
END { flush() }
