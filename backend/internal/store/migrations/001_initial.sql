CREATE TABLE projects (
  id TEXT PRIMARY KEY,
  path TEXT NOT NULL UNIQUE,
  data BLOB NOT NULL
);
CREATE TABLE threads (
  id TEXT PRIMARY KEY,
  project_id TEXT NOT NULL REFERENCES projects(id),
  worktree TEXT NOT NULL UNIQUE,
  ordinal INTEGER NOT NULL,
  data BLOB NOT NULL
);
CREATE TABLE runs (
  id TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  state TEXT NOT NULL,
  ordinal INTEGER NOT NULL,
  data BLOB NOT NULL
);
CREATE INDEX runs_by_thread ON runs(thread_id, ordinal);
CREATE UNIQUE INDEX one_active_run ON runs(thread_id)
  WHERE state IN ('dispatching', 'running', 'cancelling', 'needs_reconcile');
CREATE TABLE leases (
  worktree TEXT PRIMARY KEY,
  run_id TEXT NOT NULL UNIQUE REFERENCES runs(id)
);
CREATE TABLE events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  event_id TEXT NOT NULL UNIQUE,
  kind TEXT NOT NULL,
  source TEXT NOT NULL,
  thread_id TEXT NOT NULL,
  run_id TEXT NOT NULL,
  epoch INTEGER NOT NULL,
  at TEXT NOT NULL,
  schema_version INTEGER NOT NULL
);
CREATE TABLE timeline (
  id TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  seq INTEGER NOT NULL,
  data BLOB NOT NULL
);
CREATE INDEX timeline_by_thread ON timeline(thread_id, seq DESC);
CREATE TABLE outbox (
  run_id TEXT PRIMARY KEY REFERENCES runs(id),
  state TEXT NOT NULL,
  ordinal INTEGER NOT NULL
);
CREATE INDEX outbox_pending ON outbox(state, ordinal);
CREATE TABLE approvals (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL REFERENCES runs(id),
  state TEXT NOT NULL,
  data BLOB NOT NULL
);
CREATE INDEX approvals_by_run ON approvals(run_id, state);
CREATE TABLE artifacts (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL REFERENCES runs(id),
  data BLOB NOT NULL
);
CREATE TABLE commands (
  id TEXT PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  result BLOB NOT NULL
);
