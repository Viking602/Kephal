CREATE TABLE leases_new (
  thread_id TEXT PRIMARY KEY REFERENCES threads(id),
  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id)
);
INSERT OR IGNORE INTO leases_new(thread_id, run_id)
  SELECT runs.thread_id, leases.run_id FROM leases
  JOIN runs ON runs.id = leases.run_id;
DROP TABLE leases;
ALTER TABLE leases_new RENAME TO leases;
