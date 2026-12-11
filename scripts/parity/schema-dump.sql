-- Normalized schema dump. Run with: sqlite3 DB < schema-dump.sql
.mode tabs
.headers off
SELECT 'TABLE', m.name, '', '' FROM sqlite_master m WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%' ORDER BY m.name;
SELECT 'COLUMN', m.name, p.name, p.type || '|notnull=' || p."notnull" || '|default=' || IFNULL(p.dflt_value,'NULL') || '|pk=' || p.pk
  FROM sqlite_master m, pragma_table_info(m.name) p WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%' ORDER BY m.name, p.name;
SELECT 'INDEX', m.tbl_name, m.name, replace(replace(replace(lower(IFNULL(m.sql,'')),' if not exists',''),char(10),' '),'  ',' ')
  FROM sqlite_master m WHERE m.type='index' AND m.name NOT LIKE 'sqlite_%' ORDER BY m.name;
SELECT 'FK', m.name, f."from", f."table" || '(' || f."to" || ') on_delete=' || f.on_delete
  FROM sqlite_master m, pragma_foreign_key_list(m.name) f WHERE m.type='table' ORDER BY m.name, f."from";
SELECT 'TRIGGER', m.tbl_name, m.name, '' FROM sqlite_master m WHERE m.type='trigger' ORDER BY m.name;
