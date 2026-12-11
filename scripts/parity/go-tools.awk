# Extract MCP tool names from Go internal/tools/*.go (non-test).
# Emits: "<server>:<tool><TAB>file:line". server = file group (session, external, browser, computer).
# Handles: add(server, client, token, "name", ...) on the same or next line, and mcp.Tool{Name: "name"}.
FNR==1 { base=FILENAME; sub(/.*\//,"",base); srv="session"; if (base ~ /external/) srv="external"; else if (base ~ /browser/) srv="browser"; else if (base ~ /computer/) srv="computer"; pend=0 }
function out(n) { print srv ":" n "\t" base ":" FNR }
{
  if (pend) { if (match($0, /^[ \t]*"[a-z_]+"/)) { n=substr($0,RSTART,RLENGTH); gsub(/[ \t"]/,"",n); out(n) } pend=0 }
  if (match($0, /(^|[ \t])add(\[[A-Za-z]+\])?\(server, client, token, "[a-z_]+"/)) { n=substr($0,RSTART,RLENGTH); sub(/^.*token, "/,"",n); sub(/"$/,"",n); out(n) }
  else if ($0 ~ /(^|[ \t])add(\[[A-Za-z]+\])?\(server, client, token,[ \t]*$/) pend=1
  if (match($0, /Name:[ \t]*"[a-z_]+"/)) { n=substr($0,RSTART,RLENGTH); sub(/^Name:[ \t]*"/,"",n); sub(/"$/,"",n); out(n) }
}
