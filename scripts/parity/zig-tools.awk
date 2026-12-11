# Extract MCP tool names from Zig daemon/src/mcp/bridge.zig ToolSpec arrays.
# Emits: "<server>:<tool><TAB>bridge.zig:line<TAB>ipc_method". Array name maps to server.
/^const [a-z]+_tools = \[_\]ToolSpec\{/ { arr=$2; sub(/_tools$/,"",arr); srv=(arr=="workspace")?"session":arr; next }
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
function emit() { print srv ":" name "\tbridge.zig:" nline "\t" meth; name="" }
arr == "" && name != "" { emit() }
