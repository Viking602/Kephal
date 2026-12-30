# Vendored SQLite

Kephal uses the SQLite 3.49.1 amalgamation and its matching header. The local
`walCheckpoint` backport comes from the [SQLite 3.51.3 release](https://www.sqlite.org/releaselog/3_51_3.html).
The [upstream WAL notes](https://sqlite.org/wal.html#the_wal_reset_bug) explain
the concurrent checkpoint and reset race.

* Base source ID ends in `cc0227c03d0f10e70`. The header and version macros retain the base version.
* Fix source ID is `737ae4a34738ffa0c3ff7f9bb18df914dd1cad163f28fd6b6e114a344fe6d618`.
* Download [the original 3.51.3 amalgamation](https://sqlite.org/2026/sqlite-amalgamation-3510300.zip).
  Its `sqlite3.c` SHA3-256 is `32d5424f97e0a7fc5ed2f6335afbb58be4e0298bd7117a34e39d345ff13d859e`.

After acquiring reader lock zero, the checkpoint compares the current WAL
salt with the header it read. It skips backfill if they differ and releases the
reader lock on both paths. The guarded block from the declaration of
`nBackfill` through the end of the backfill matches the upstream 3.51.3 code
after removing comments and whitespace. The separate upstream test hook
`sqlite3FaultSim(660)` is omitted.

When replacing the amalgamation, use a version containing the upstream fix,
drop the local hunk, and run the store and agenticFS suites. Database-specific
synchronization settings remain in their respective Zig modules.
