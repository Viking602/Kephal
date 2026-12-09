CREATE TABLE published_artifacts (
  thread_id TEXT NOT NULL REFERENCES threads(id),
  name TEXT NOT NULL,
  revision INTEGER NOT NULL,
  artifact_id TEXT NOT NULL UNIQUE REFERENCES artifacts(id),
  data BLOB NOT NULL,
  PRIMARY KEY(thread_id, name, revision)
);
CREATE TABLE mailbox_notes (
  id TEXT PRIMARY KEY,
  task_id TEXT NOT NULL REFERENCES tasks(id),
  sender_thread_id TEXT NOT NULL REFERENCES threads(id),
  target_thread_id TEXT NOT NULL REFERENCES threads(id)
);
