-- 1. Workflow / single-node DAG run master table.
CREATE TABLE IF NOT EXISTS dag_runs (
    id                  TEXT PRIMARY KEY,
    kind                TEXT NOT NULL DEFAULT 'flow', -- 'flow' | 'node'
    workflow_id         TEXT NOT NULL,
    workflow_name       TEXT NOT NULL,
    project_id          TEXT NOT NULL DEFAULT '',
    cwd                 TEXT NOT NULL DEFAULT '',
    goal                TEXT NOT NULL DEFAULT '',
    props_json          TEXT NOT NULL DEFAULT '{}',
    snapshot_json       TEXT NOT NULL,                -- Frozen ResolvedWorkflow JSON at start
    state               TEXT NOT NULL,                -- 'running' | 'waiting_human' | 'completed' | 'failed' | 'cancelled' | 'interrupted'
    terminal_ports_json TEXT NOT NULL DEFAULT '[]',
    summary             TEXT NOT NULL DEFAULT '',
    run_dir             TEXT NOT NULL DEFAULT '',
    caller_kind         TEXT NOT NULL DEFAULT 'cli',  -- 'cli' | 'mcp' | 'gui'
    caller_pane_id      TEXT NOT NULL DEFAULT '',     -- Built-in terminal pane ID for OSC 7501 mirroring
    human_timeout_sec   INTEGER NOT NULL DEFAULT 300,
    error               TEXT NOT NULL DEFAULT '',
    created_at          INTEGER NOT NULL,
    updated_at          INTEGER NOT NULL,
    ended_at            INTEGER
);
CREATE INDEX IF NOT EXISTS idx_dag_runs_state_updated ON dag_runs(state, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_dag_runs_project ON dag_runs(project_id, created_at DESC);

-- 2. Node current state projection table for O(1) scheduler & UI canvas reads.
CREATE TABLE IF NOT EXISTS dag_node_states (
    dag_run_id      TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    node_id         TEXT NOT NULL,
    state           TEXT NOT NULL,                -- 'pending' | 'ready' | 'running' | 'waiting_human' | 'done' | 'skipped' | 'failed' | 'interrupted'
    attempts        INTEGER NOT NULL DEFAULT 0,
    iterations      INTEGER NOT NULL DEFAULT 0,   -- Loop execution iterations counted against MaxLoops
    last_ports_json TEXT NOT NULL DEFAULT '[]',
    last_summary    TEXT NOT NULL DEFAULT '',
    last_run_id     TEXT NOT NULL DEFAULT '',
    last_output_rel TEXT NOT NULL DEFAULT '',
    blocked_since   INTEGER,
    notified_at     INTEGER,
    updated_at      INTEGER NOT NULL,
    PRIMARY KEY (dag_run_id, node_id)
);

-- 3. Historical per-attempt records for every node execution.
CREATE TABLE IF NOT EXISTS dag_node_attempts (
    dag_run_id          TEXT NOT NULL REFERENCES dag_runs(id) ON DELETE CASCADE,
    node_id             TEXT NOT NULL,
    attempt             INTEGER NOT NULL,
    iteration           INTEGER NOT NULL DEFAULT 1,
    thread_id           TEXT NOT NULL DEFAULT '',
    run_id              TEXT NOT NULL DEFAULT '',
    state               TEXT NOT NULL,
    selected_ports_json TEXT NOT NULL DEFAULT '[]',
    summary             TEXT NOT NULL DEFAULT '',
    output_rel          TEXT NOT NULL DEFAULT '',
    artifacts_json      TEXT NOT NULL DEFAULT '[]',
    error               TEXT NOT NULL DEFAULT '',
    started_at          INTEGER NOT NULL,
    ended_at            INTEGER,
    duration_ms         INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (dag_run_id, node_id, attempt)
);
CREATE INDEX IF NOT EXISTS idx_dag_node_attempts_run_id ON dag_node_attempts(run_id);
