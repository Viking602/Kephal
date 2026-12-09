CREATE TABLE tasks (
  id TEXT PRIMARY KEY,
  source_thread_id TEXT NOT NULL REFERENCES threads(id),
  target_thread_id TEXT NOT NULL REFERENCES threads(id),
  worker_thread_id TEXT NOT NULL UNIQUE REFERENCES threads(id),
  ordinal INTEGER NOT NULL,
  data BLOB NOT NULL
);
CREATE INDEX tasks_source ON tasks(source_thread_id, ordinal);
CREATE INDEX tasks_target ON tasks(target_thread_id, ordinal);
CREATE TABLE messages (
  id TEXT PRIMARY KEY,
  task_id TEXT NOT NULL REFERENCES tasks(id),
  sender_thread_id TEXT NOT NULL REFERENCES threads(id),
  target_thread_id TEXT NOT NULL REFERENCES threads(id),
  kind TEXT NOT NULL,
  UNIQUE(task_id, kind)
);
