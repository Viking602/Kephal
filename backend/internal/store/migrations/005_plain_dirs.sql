CREATE TABLE threads_new (
  id TEXT PRIMARY KEY,
  project_id TEXT NOT NULL REFERENCES projects(id),
  worktree TEXT NOT NULL,
  ordinal INTEGER NOT NULL,
  data BLOB NOT NULL
);
INSERT INTO threads_new(id, project_id, worktree, ordinal, data)
  SELECT id, project_id, worktree, ordinal, data FROM threads;
DROP TABLE threads;
ALTER TABLE threads_new RENAME TO threads;
CREATE INDEX threads_by_worktree ON threads(worktree);
