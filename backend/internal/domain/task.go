package domain

import "time"

type TaskState string

const (
	TaskQueued       TaskState = "queued"
	TaskImplementing TaskState = "implementing"
	TaskVerifying    TaskState = "verifying"
	TaskReviewing    TaskState = "reviewing"
	TaskReady        TaskState = "ready"
	TaskAccepted     TaskState = "accepted"
	TaskBlocked      TaskState = "blocked"
	TaskCancelled    TaskState = "cancelled"
	TaskReconcile    TaskState = "needs_reconcile"
)

type Task struct {
	ID, Title, Request, Contract, ContractDigest, Check string
	SourceThreadID, TargetThreadID, WorkerThreadID      string
	WorkerRunID, CheckRunID, SnapshotID, EvidenceID     string
	ReviewerThreadID, ReviewRunID, ReviewID             string
	ReviewSignature                                     string
	Attempt                                             int
	Detail                                              string
	State                                               TaskState
	WakeSource                                          bool
	CreatedAt                                           time.Time
}

type Finding struct {
	File  string `json:"file"`
	Line  int    `json:"line"`
	Issue string `json:"issue"`
}

type Verdict struct {
	Decision string    `json:"decision"`
	Findings []Finding `json:"findings"`
}

type Review struct {
	ID, TaskID, SnapshotID, EvidenceID, ArtifactID string
	Attempt                                        int
	Verdict                                        Verdict
	CreatedAt                                      time.Time
	Stale                                          bool
}

type PublishedArtifact struct {
	ID, ThreadID, Name, Digest string
	Revision                   int
}
