# Extract daemon RPC method names from Go internal/app/*.go (non-test).
# Emits: method<TAB>file:line
# Handles: switch req.Method / switch method / switch action blocks (case labels at block level),
# and req.Method|method|action == "lit" comparisons in dispatch code.
function lits(s, pfx, loc,   m) {
  while (match(s, /"[^"]*"/)) {
    m = substr(s, RSTART+1, RLENGTH-2)
    if (m ~ /^[a-zA-Z_][a-zA-Z0-9_.]*$/) print pfx m "\t" loc
    s = substr(s, RSTART+RLENGTH)
  }
}
FNR==1 { depth=0; nsw=0; fn=""; base=FILENAME; sub(/.*\//,"",base) }
/^func / { fn=$0 }
{
  line=$0
  # strip line comments and string contents for brace counting
  code=line; sub(/\/\/.*/,"",code)
  bc=code; gsub(/"[^"]*"/,"",bc); gsub(/'[^']*'/,"",bc)
  # start of a tracked switch
  if (code ~ /switch (req\.Method|method|action) \{/ && base != "installer.go" && fn !~ /rpcAdmitsWork/) {
    pfx=""
    if (code ~ /switch action \{/) pfx="SUBACTION:" base ":"
    if (base=="terminal.go" && code ~ /switch (method|action) \{/) pfx="terminal."
    if (base=="terminal.go" && code ~ /switch method \{/ && fn !~ /control\(/) pfx="SKIP"
    nsw++; swdepth[nsw]=depth+1; swpfx[nsw]=pfx; incase[nsw]=0
  }
  if (nsw>0 && depth==swdepth[nsw] && swpfx[nsw]!="SKIP") {
    if (code ~ /^[ \t]*case /) { incase[nsw]=1 }
    if (incase[nsw]) {
      lits(code, swpfx[nsw], base ":" FNR)
      if (code ~ /:[ \t]*$/ || code ~ /:[ \t]*[a-z]/) incase[nsw]=0
    }
  }
  if (base != "installer.go" && fn !~ /rpcAdmitsWork/ && code ~ /(req\.Method|method|action) == "/) {
    s=code
    while (match(s, /(req\.Method|method|action) == "[^"]*"/)) {
      t=substr(s,RSTART,RLENGTH); p=""
      if (t ~ /^action/) p="SUBACTION:" base ":"
      if (base=="terminal.go" && t ~ /^action/) p="terminal."
      if (t ~ /^method/ && base=="terminal.go") { s=substr(s,RSTART+RLENGTH); continue }
      sub(/^[^"]*"/,"",t); sub(/"$/,"",t)
      if (t != "" && t ~ /^[a-zA-Z_][a-zA-Z0-9_.]*$/) print p t "\t" base ":" FNR
      s=substr(s,RSTART+RLENGTH)
    }
  }
  n=gsub(/\{/,"{",bc); depth+=n; n=gsub(/\}/,"}",bc); depth-=n
  while (nsw>0 && depth<swdepth[nsw]) nsw--
}
