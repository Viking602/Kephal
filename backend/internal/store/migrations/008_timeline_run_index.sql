-- Existing payloads need no rewrite. Their run is extracted once when building
-- the index. New and streaming entries supply run_id without parsing stdout.
ALTER TABLE timeline ADD COLUMN run_id TEXT;
CREATE INDEX timeline_by_thread_run ON timeline(
    thread_id, coalesce(run_id, json_extract(data, '$.RunID')), seq DESC
);
CREATE INDEX events_by_run_timing ON events(run_id, seq)
    WHERE kind IN ('RunDispatching', 'RunFinished');
