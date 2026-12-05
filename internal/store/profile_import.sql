-- Keep cursors in the current database valid. Rebase imported event and timeline
-- sequences together, and keep the imported threads behind newer threads.
CREATE TEMP TABLE profile_offsets AS SELECT
  coalesce((SELECT seq FROM sqlite_sequence WHERE name='events'),0) AS event_seq,
  coalesce((SELECT min(ordinal) FROM threads) - 1 - (SELECT max(ordinal) FROM legacy.threads),0) AS thread_ordinal;

INSERT INTO projects(id,path,data)
SELECT id,path,data FROM legacy.projects WHERE true ON CONFLICT DO NOTHING;

CREATE TEMP TABLE profile_projects AS
SELECT old.id AS old_id, coalesce(by_id.id,by_path.id) AS id
FROM legacy.projects old
LEFT JOIN projects by_id ON by_id.id=old.id
LEFT JOIN projects by_path ON by_path.path=old.path;

-- Projects added again after the rename get a new ID. Keep the current ID and
-- fill in preferences that were only configured in the original project.
UPDATE projects AS current
SET data=(SELECT json_patch(CAST(old.data AS TEXT),CAST(current.data AS TEXT))
          FROM legacy.projects old JOIN profile_projects map ON map.old_id=old.id
          WHERE map.id=current.id AND old.id<>current.id)
WHERE EXISTS(SELECT 1 FROM profile_projects map WHERE map.id=current.id AND map.old_id<>current.id);

INSERT INTO threads(id,project_id,worktree,ordinal,data)
SELECT t.id, map.id, t.worktree, t.ordinal+off.thread_ordinal,
  json_patch(json_set(CAST(t.data AS TEXT),'$.ProjectID',map.id),
    json_patch(
      CASE WHEN json_extract(t.data,'$.ContextWindowSeq')>0 THEN
        json_object('ContextWindowSeq',json_extract(t.data,'$.ContextWindowSeq')+off.event_seq)
      ELSE '{}' END,
      CASE WHEN json_type(t.data,'$.RuntimeSessionSeqs')='object' THEN
        json_object('RuntimeSessionSeqs', (SELECT json_group_object(key,
          CASE WHEN value>0 THEN value+off.event_seq ELSE value END)
          FROM json_each(t.data,'$.RuntimeSessionSeqs')))
      ELSE '{}' END))
FROM legacy.threads t JOIN profile_projects map ON map.old_id=t.project_id CROSS JOIN profile_offsets off
WHERE true ON CONFLICT(id) DO NOTHING;

INSERT INTO runs(id,thread_id,state,ordinal,data)
SELECT r.id,r.thread_id,r.state,r.ordinal+off.event_seq,r.data
FROM legacy.runs r CROSS JOIN profile_offsets off WHERE true ON CONFLICT(id) DO NOTHING;

INSERT INTO leases(thread_id,run_id)
SELECT thread_id,run_id FROM legacy.leases WHERE true ON CONFLICT DO NOTHING;

INSERT INTO outbox(run_id,state,ordinal)
SELECT o.run_id,o.state,o.ordinal+off.event_seq
FROM legacy.outbox o CROSS JOIN profile_offsets off WHERE true ON CONFLICT(run_id) DO NOTHING;

INSERT INTO timeline(id,thread_id,seq,run_id,data)
SELECT t.id,t.thread_id,t.seq+off.event_seq,t.run_id,json_set(CAST(t.data AS TEXT),'$.Seq',t.seq+off.event_seq)
FROM legacy.timeline t CROSS JOIN profile_offsets off WHERE true ON CONFLICT(id) DO NOTHING;

INSERT INTO events(seq,event_id,kind,source,thread_id,run_id,epoch,at,schema_version,entry_seq)
SELECT e.seq+off.event_seq,e.event_id,e.kind,e.source,e.thread_id,e.run_id,e.epoch,e.at,e.schema_version,
  CASE WHEN e.entry_seq>0 THEN e.entry_seq+off.event_seq ELSE e.entry_seq END
FROM legacy.events e CROSS JOIN profile_offsets off WHERE true ON CONFLICT(event_id) DO NOTHING;

INSERT INTO approvals(id,run_id,state,data)
SELECT id,run_id,state,data FROM legacy.approvals WHERE true ON CONFLICT(id) DO NOTHING;
INSERT INTO artifacts(id,run_id,data)
SELECT id,run_id,data FROM legacy.artifacts WHERE true ON CONFLICT(id) DO NOTHING;
INSERT INTO commands(id,fingerprint,result)
SELECT id,fingerprint,result FROM legacy.commands WHERE true ON CONFLICT(id) DO NOTHING;

INSERT INTO tasks(id,source_thread_id,target_thread_id,worker_thread_id,ordinal,data)
SELECT t.id,t.source_thread_id,t.target_thread_id,t.worker_thread_id,t.ordinal+off.event_seq,t.data
FROM legacy.tasks t CROSS JOIN profile_offsets off WHERE true ON CONFLICT DO NOTHING;
INSERT INTO messages(id,task_id,sender_thread_id,target_thread_id,kind)
SELECT id,task_id,sender_thread_id,target_thread_id,kind FROM legacy.messages
WHERE task_id IN (SELECT id FROM tasks) ON CONFLICT DO NOTHING;
INSERT INTO reviews(id,task_id,run_id,attempt,data)
SELECT id,task_id,run_id,attempt,data FROM legacy.reviews
WHERE task_id IN (SELECT id FROM tasks) ON CONFLICT DO NOTHING;
INSERT INTO published_artifacts(thread_id,name,revision,artifact_id,data)
SELECT thread_id,name,revision,artifact_id,data FROM legacy.published_artifacts WHERE true ON CONFLICT DO NOTHING;
INSERT INTO mailbox_notes(id,task_id,sender_thread_id,target_thread_id)
SELECT id,task_id,sender_thread_id,target_thread_id FROM legacy.mailbox_notes
WHERE task_id IN (SELECT id FROM tasks) ON CONFLICT(id) DO NOTHING;

DROP TABLE profile_projects;
DROP TABLE profile_offsets;
