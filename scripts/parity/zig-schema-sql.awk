# Emit an executable SQL script equal to Zig daemon/src/store/migrations.zig migrate() on an empty DB.
# Order: sql_001..sql_008, v9 addColumnIfMissing (threads), sql_009, sql_010, post-v10 columns, sql_011.
# Usage: awk -f zig-schema-sql.awk migrations.zig
/^pub const sql_[0-9]+: \[:0\]const u8 =/ { cur=$3; sub(/:$/,"",cur); next }
cur != "" && /^[ \t]*\\\\/ { l=$0; sub(/^[ \t]*\\\\/,"",l); sql[cur]=sql[cur] l "\n"; next }
cur != "" && /;[ \t]*$/ { cur="" }
/addColumnIfMissing\(db, a, "/ {
  l=$0; n=split(l, q, "\"")
  # q[2]=table q[4]=col q[6]=decl (decl may contain escaped quotes '' handled as plain text)
  decl=l; sub(/^[^"]*"[^"]*"[^"]*"[^"]*"[^"]*"/,"",decl); sub(/"\);.*$/,"",decl)
  stmt="ALTER TABLE " q[2] " ADD COLUMN " q[4] " " decl ";"
  if (l ~ /next_ver == 9/ || inv9) v9 = v9 stmt "\n"; else post = post stmt "\n"
}
/if \(next_ver == 9\)/ { inv9=1 }
inv9 && /^[ \t]*\}[ \t]*$/ { inv9=0 }
END {
  for (i=1;i<=8;i++) printf "%s", sql[sprintf("sql_%03d",i)]
  printf "%s", v9
  printf "%s%s", sql["sql_009"], sql["sql_010"]
  printf "%s", post
  printf "%s", sql["sql_011"]
}
