CREATE TABLE reviews (
  id TEXT PRIMARY KEY,
  task_id TEXT NOT NULL REFERENCES tasks(id),
  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id),
  attempt INTEGER NOT NULL,
  data BLOB NOT NULL,
  UNIQUE(task_id, attempt)
);
