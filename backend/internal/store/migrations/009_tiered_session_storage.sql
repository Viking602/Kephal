-- Tiered session storage (Hot timeline + Warm zstd run chunks + Archived .karc),
-- materialized run_usage telemetry (eliminating full timeline table scans), and
-- content-addressed blob reference tracking.
-- Note: threads columns (storage_tier, last_active_at, archived_at, archive_mode,
-- archive_digest, archive_bytes) are added idempotently by ensureMigrationV9ColumnsTx.

CREATE INDEX IF NOT EXISTS threads_by_tier_active ON threads(storage_tier, last_active_at);

CREATE TABLE IF NOT EXISTS timeline_chunks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  run_id TEXT NOT NULL,
  min_seq INTEGER NOT NULL,
  max_seq INTEGER NOT NULL,
  entry_count INTEGER NOT NULL,
  codec TEXT NOT NULL DEFAULT 'zstd',
  raw_bytes INTEGER NOT NULL,
  payload BLOB NOT NULL
);
CREATE INDEX IF NOT EXISTS timeline_chunks_by_thread ON timeline_chunks(thread_id, max_seq DESC);
CREATE INDEX IF NOT EXISTS timeline_chunks_by_run ON timeline_chunks(thread_id, run_id);

CREATE TABLE IF NOT EXISTS run_usage (
  run_id TEXT PRIMARY KEY REFERENCES runs(id),
  thread_id TEXT NOT NULL,
  runtime TEXT NOT NULL DEFAULT '',
  model TEXT NOT NULL DEFAULT '',
  day_key TEXT NOT NULL DEFAULT '',
  total_tokens INTEGER NOT NULL DEFAULT 0,
  input_tokens INTEGER NOT NULL DEFAULT 0,
  output_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
  duration_ms INTEGER NOT NULL DEFAULT 0,
  tokens_per_sec REAL NOT NULL DEFAULT 0,
  raw_text TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS run_usage_by_thread ON run_usage(thread_id);
CREATE INDEX IF NOT EXISTS run_usage_by_day ON run_usage(day_key);

CREATE TABLE IF NOT EXISTS blobs (
  digest TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  codec TEXT NOT NULL DEFAULT 'raw',
  size_bytes INTEGER NOT NULL DEFAULT 0,
  ref_count INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS thread_blobs (
  thread_id TEXT NOT NULL REFERENCES threads(id),
  digest TEXT NOT NULL REFERENCES blobs(digest),
  pinned INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(thread_id, digest)
);
