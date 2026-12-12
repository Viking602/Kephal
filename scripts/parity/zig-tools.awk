# Extract MCP tool names from ToolSpec arrays in Zig daemon/src/mcp/bridge.zig and daemon/src/mcp/tools/*.zig.
# Emits: "<server>:<tool><TAB><file>:line<TAB>ipc_method". Array name maps to server.
FNR==1 { if (name != "") emit(); arr=""; base=FILENAME; sub(/.*\//,"",base) }
/^(pub )?const [a-z]+_tools = \[_\]ToolSpec\{/ { arr=($1=="pub")?$3:$2; sub(/_tools$/,"",arr); srv=(arr=="workspace")?"session":arr; next }
arr != "" && /^\};/ { if (name != "") emit(); arr=""; next }
arr != "" {
  t=$0
  while (1) {
    pn=match(t, /\.name = "[a-z_]+"/); ps=RSTART; pl=RLENGTH
    pm=match(t, /\.ipc_method = "[a-z_.]+"/); ms=RSTART; ml=RLENGTH
    if (!pn && !pm) break
    if (pn && (!pm || ps < ms)) { if (name != "") emit(); name=substr(t,ps+9,pl-10); nline=FNR; meth=""; t=substr(t,ps+pl) }
    else { meth=substr(t,ms+15,ml-16); t=substr(t,ms+ml) }
  }
}
function emit() { print srv ":" name "\t" base ":" nline "\t" meth; name="" }
arr == "" && name != "" { emit() }
