# Extract Go CLI surface from internal/cli/{cli,commands,relay,flow,flow_subcommands,history}.go.
# Emits: "<entry><TAB>file:line" where entry is "mode", "mode sub" or "mode --flag".
# Function -> mode map is fixed below; edit it when Go adds a new CLI entry function.
# A map value can hold several prefixes joined by "|" (a parser shared by flow and node).
# An unmapped function emits its prefix as "?<fn>", so a new Go parser shows up in the output.
BEGIN {
  own["Run"]=""; own["runHookShim"]="hook-shim"; own["runGuardDesktopInput"]="guard-desktop-input"
  own["runRelay"]="relay"; own["runRelayStandaloneHost"]="relay host"; own["runRelayPair"]="relay pair"; own["runRelayConnect"]="relay connect"
  own["runFlow"]="flow"; own["runNode"]="node"; own["runFlowOrNodeRun"]="flow run|node run"; own["runFlowWait"]="flow wait"; own["runHistory"]="history"; own["parseFlowRunArgs"]="flow run|node run"; own["parseFlowWaitArgs"]="flow wait"; own["parseHistoryArgs"]="history"; own["extractDataDirArg"]=""
  own["runCatalogList"]="flow ls|node ls"; own["runCatalogInspect"]="flow inspect|node inspect"; own["runFlowStatus"]="flow status"
  own["runFlowLogs"]="flow logs|flow tail"; own["runFlowResolve"]="flow resolve"; own["runFlowResume"]="flow resume"; own["runFlowCancel"]="flow cancel"
  own["runFlowShim"]="flow shim"; own["runFlowTrust"]="flow trust"
  skip["attachConsoleIfNeeded"]=1
}
FNR==1 { base=FILENAME; sub(/.*\//,"",base); fn=""; insub=0 }
/^func / { s=$0; sub(/^func (\([^)]*\) )?/,"",s); sub(/\(.*/,"",s); fn=s; insub=0; curcase="" }
function emit(e) { gsub(/  +/," ",e); sub(/^ /,"",e); print e "\t" base ":" FNR }
# emitp: emit suffix under every "|"-separated prefix of p.
function emitp(p, suf,   n, ps, i) { n=split(p, ps, "|"); if (n == 0) { emit(suf); return }; for (i=1; i<=n; i++) emit(ps[i] " " suf) }
{
  if (fn in skip) next
  pfx = (fn in own) ? own[fn] : "?" fn
  if (curcase != "") pfx = pfx " " curcase
  line=$0
  # modes
  if (base=="cli.go") {
    t=line; while (match(t, /mode == "[a-z-]+"/)) { m=substr(t,RSTART+9,RLENGTH-10); emit(m); t=substr(t,RSTART+RLENGTH) }
    if (line ~ /^\tswitch mode/) inmode=1
    if (inmode && line ~ /^\tcase "/) { t=line; while (match(t, /"[a-z-]+"/)) { emit(substr(t,RSTART+1,RLENGTH-2)); t=substr(t,RSTART+RLENGTH) } }
    if (inmode && line ~ /^\t\}/) inmode=0
  }
  # first-level subcommand switch: "switch sub {" one tab deeper than func body
  if (line ~ /^\tswitch sub \{/) insub=1
  else if (insub && line ~ /^\tcase "/) { curcase=""; pfx = own[fn]; t=line; if (match(t, /"[a-z-]+"/)) nextcase=substr(t,RSTART+1,RLENGTH-2); while (match(t, /"[a-z-]+"/)) { emit(pfx " " substr(t,RSTART+1,RLENGTH-2)); t=substr(t,RSTART+RLENGTH) }; curcase=nextcase }
  else if (insub && line ~ /^\t\}/) { insub=0; curcase="" }
  # flag package flags
  t=line; while (match(t, /(fs|flags)\.(String|Bool|Int|Duration|Float64)(Var)?\((&[A-Za-z]+, )?"[a-z-]+"/)) { f=substr(t,RSTART,RLENGTH); sub(/^[^"]*"/,"",f); sub(/"$/,"",f); emitp(pfx, "--" f); t=substr(t,RSTART+RLENGTH) }
  # hand-parsed flags
  t=line; while (match(t, /a == "--[a-z-]+"/)) { f=substr(t,RSTART+6,RLENGTH-7); emitp(pfx, f); t=substr(t,RSTART+RLENGTH) }
}

END {
  print "sandbox-landlock\tcli.go:58 (sandbox.LandlockHelperMode, internal/sandbox/argv.go:25)"
  print "ctl restart\tcommands.go:57"
  print "ctl restart --force\tcommands.go:58"
  print "ctl <METHOD> [JSON|-]\tcommands.go:55"
}
