package terminal

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"
)

const (
	// OSC7577TokenEnv carries the per-PTY authentication token for OSC 7577.
	OSC7577TokenEnv = "OSC7577_TOKEN"

	osc7577TokenLen         = 32
	osc7577TokenAlphabet    = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
	osc7577MaxSequenceBytes = 2048
	osc7577MaxArgv          = 64
	osc7577MaxTimeSkewSec   = 60
)

// ResumeRecord stores one validated OSC 7577 program resume command for a pane.
type ResumeRecord struct {
	PID       int      `json:"pid"`
	Time      int64    `json:"time"`
	Argv      []string `json:"argv"`
	Cwd       string   `json:"cwd,omitempty"`
	UserID    string   `json:"user_id"`
	UpdatedAt int64    `json:"updated_at"`
}

// GenerateOSC7577Token creates a 32-character cryptographically random token
// from [A-Za-z0-9_-]. Callers MUST NOT log this token.
func GenerateOSC7577Token() (string, error) {
	var raw [osc7577TokenLen]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	var out [osc7577TokenLen]byte
	for i, b := range raw {
		// 64 divides 256 evenly, so b&63 is uniform across the 64-char alphabet.
		out[i] = osc7577TokenAlphabet[b&63]
	}
	return string(out[:]), nil
}

// ValidOSC7577Token reports whether token conforms to the protocol constraints
// (22..64 chars of [A-Za-z0-9_-]).
func ValidOSC7577Token(token string) bool {
	if len(token) < 22 || len(token) > 64 {
		return false
	}
	for i := 0; i < len(token); i++ {
		c := token[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// ComputeOSC7577MAC computes the SHA-256 hex digest of bodyBeforeMac + ":" + token.
func ComputeOSC7577MAC(bodyBeforeMac, token string) string {
	sum := computeOSC7577MACBytes(bodyBeforeMac, token)
	return hex.EncodeToString(sum[:])
}

func computeOSC7577MACBytes(bodyBeforeMac, token string) [sha256.Size]byte {
	h := sha256.New()
	h.Write([]byte(bodyBeforeMac))
	h.Write([]byte{':'})
	h.Write([]byte(token))
	var sum [sha256.Size]byte
	h.Sum(sum[:0])
	return sum
}

func validResumeText(s string) bool {
	if !utf8.ValidString(s) {
		return false
	}
	for _, r := range s {
		if r <= 0x1F || r == 0x7F || (r >= 0x80 && r <= 0x9F) {
			return false
		}
	}
	return true
}

func isResumeAbsolutePath(p string) bool {
	if p == "" {
		return false
	}
	if strings.HasPrefix(p, "/") {
		return true
	}
	// Windows drive letter path (e.g. C:\... or C:/...) or UNC path (\\server\share).
	if len(p) >= 3 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')) && p[1] == ':' && (p[2] == '\\' || p[2] == '/') {
		return true
	}
	if strings.HasPrefix(p, `\\`) {
		return true
	}
	return filepath.IsAbs(p)
}

func validResumeExecutable(exe string) bool {
	if exe == "" || !validResumeText(exe) {
		return false
	}
	if isResumeAbsolutePath(exe) {
		return true
	}
	// Bare command name: must not start with '-' or contain path separators.
	if strings.HasPrefix(exe, "-") || strings.ContainsAny(exe, "/\\") {
		return false
	}
	return true
}

// FormatOSC7577Report constructs a signed OSC 7577 resume command sequence.
func FormatOSC7577Report(pid int, unixTime int64, argv []string, cwd string, token string) (string, error) {
	if pid <= 0 || unixTime <= 0 {
		return "", errors.New("pid and time must be positive")
	}
	if token == "" {
		return "", errors.New("OSC7577 token is required")
	}
	if len(argv) == 0 || len(argv) > osc7577MaxArgv {
		return "", errors.New("argv must contain 1..64 elements")
	}
	if !validResumeExecutable(argv[0]) {
		return "", errors.New("invalid executable in argv[0]")
	}
	encoded := make([]string, len(argv))
	for i, arg := range argv {
		if !validResumeText(arg) {
			return "", fmt.Errorf("argv[%d] contains forbidden control characters", i)
		}
		encoded[i] = base64.StdEncoding.EncodeToString([]byte(arg))
	}
	var body strings.Builder
	fmt.Fprintf(&body, "pid=%d:time=%d:argv=%s", pid, unixTime, strings.Join(encoded, ","))
	if cwd != "" {
		if !isResumeAbsolutePath(cwd) || !validResumeText(cwd) {
			return "", errors.New("cwd must be a valid absolute path")
		}
		body.WriteString(":cwd=")
		body.WriteString(base64.StdEncoding.EncodeToString([]byte(cwd)))
	}
	bStr := body.String()
	mac := ComputeOSC7577MAC(bStr, token)
	seq := "\x1b]7577;" + bStr + ":mac=" + mac + "\x1b\\"
	if len(seq) > osc7577MaxSequenceBytes {
		return "", errors.New("OSC 7577 report exceeds 2048-byte protocol limit")
	}
	return seq, nil
}

// FormatOSC7577Clear constructs a signed OSC 7577 clear=1 sequence.
func FormatOSC7577Clear(pid int, unixTime int64, token string) (string, error) {
	if pid <= 0 || unixTime <= 0 || token == "" {
		return "", errors.New("pid, time, and token are required")
	}
	body := fmt.Sprintf("pid=%d:time=%d:clear=1", pid, unixTime)
	mac := ComputeOSC7577MAC(body, token)
	seq := "\x1b]7577;" + body + ":mac=" + mac + "\x1b\\"
	if len(seq) > osc7577MaxSequenceBytes {
		return "", errors.New("OSC 7577 clear exceeds 2048-byte limit")
	}
	return seq, nil
}

type osc7577State struct {
	token    string
	ptyDev   uint64
	nowFn    func() time.Time
	pidCheck func(pid int, ptyDev uint64) bool
	onChange func(rec *ResumeRecord)

	records  map[int]ResumeRecord
	lastTime map[int]int64
}

func (st *osc7577State) now() time.Time {
	if st.nowFn != nil {
		return st.nowFn()
	}
	return time.Now()
}

func (st *osc7577State) checkPID(pid int) bool {
	if st.pidCheck != nil {
		return st.pidCheck(pid, st.ptyDev)
	}
	return validateOSC7577PID(pid, st.ptyDev)
}

func (st *osc7577State) latestRecord() *ResumeRecord {
	var best *ResumeRecord
	for _, r := range st.records {
		cp := r
		if best == nil || cp.UpdatedAt > best.UpdatedAt || (cp.UpdatedAt == best.UpdatedAt && cp.Time > best.Time) || (cp.UpdatedAt == best.UpdatedAt && cp.Time == best.Time && cp.PID > best.PID) {
			best = &cp
		}
	}
	return best
}

func (st *osc7577State) emitChange() {
	if st.onChange != nil {
		st.onChange(st.latestRecord())
	}
}

func (st *osc7577State) purgePID(pid int) {
	if st.records != nil {
		if _, existed := st.records[pid]; existed {
			delete(st.records, pid)
			st.emitChange()
		}
	}
}

func (st *osc7577State) pruneExitedPIDs() {
	if len(st.records) == 0 {
		return
	}
	removed := false
	for pid := range st.records {
		if !st.checkPID(pid) {
			delete(st.records, pid)
			removed = true
		}
	}
	if removed {
		st.emitChange()
	}
}

// handle processes one OSC 7577 payload strictly following Design 8.4 Role 1:
//  1. Verify mac (constant-time SHA-256 of bodyBeforeMac + ":" + token; mac must be last).
//     Invalid mac -> silently ignore without modifying any record.
//  2. Verify time (within ±60s of host clock and monotonic per pid) and pid ownership.
//     Invalid time / ownership -> silently ignore without modifying any record.
//  3. Decode & validate remaining keys (size limit <= 2048, need keys, argv XOR clear,
//     absolute paths, <= 64 argv, valid base64/UTF-8). Any failure here rejects AND
//     deletes all stored records for that pid.
func (st *osc7577State) handle(value string, rawLen int) {
	if st == nil || st.token == "" {
		return
	}

	// Step 1: MAC MUST be the last key and match constant-time SHA-256.
	macIdx := strings.LastIndex(value, ":mac=")
	if macIdx <= 0 {
		return
	}
	bodyBeforeMac := value[:macIdx]
	macHex := value[macIdx+5:]
	if len(macHex) != sha256.Size*2 || strings.ContainsRune(macHex, ':') {
		return
	}
	gotMAC, err := hex.DecodeString(macHex)
	if err != nil || len(gotMAC) != sha256.Size {
		return
	}
	expectedMAC := computeOSC7577MACBytes(bodyBeforeMac, st.token)
	if subtle.ConstantTimeCompare(gotMAC, expectedMAC[:]) != 1 {
		return
	}

	// Step 2: Parse pid & time (without decoding other payloads yet) and validate time + pid ownership.
	var (
		rawPID   string
		hasPID   bool
		rawTime  string
		hasTime  bool
		rawArgv  string
		hasArgv  bool
		rawClear string
		hasClear bool
		rawCwd   string
		hasCwd   bool
		rawNeed  string
		hasNeed  bool
		badKV    bool
		dupMac   bool
	)

	if strings.HasSuffix(bodyBeforeMac, ":") {
		badKV = true
	}
	for _, seg := range strings.Split(bodyBeforeMac, ":") {
		k, v, ok := strings.Cut(seg, "=")
		if !ok || k == "" {
			badKV = true
			continue
		}
		switch k {
		case "pid":
			rawPID, hasPID = v, true
		case "time":
			rawTime, hasTime = v, true
		case "argv":
			rawArgv, hasArgv = v, true
		case "clear":
			rawClear, hasClear = v, true
		case "cwd":
			rawCwd, hasCwd = v, true
		case "need":
			rawNeed, hasNeed = v, true
		case "mac":
			dupMac = true
		}
	}

	if dupMac || !hasPID || !hasTime {
		return
	}
	pid, err := strconv.Atoi(rawPID)
	if err != nil || pid <= 0 {
		return
	}
	ts, err := strconv.ParseInt(rawTime, 10, 64)
	if err != nil || ts <= 0 {
		return
	}
	nowUnix := st.now().Unix()
	skew := nowUnix - ts
	if skew < 0 {
		skew = -skew
	}
	if skew > osc7577MaxTimeSkewSec {
		return
	}
	if st.lastTime != nil {
		if prev, ok := st.lastTime[pid]; ok && ts < prev {
			return
		}
	}
	if !st.checkPID(pid) {
		return
	}

	// Step 3: Authenticated and time-valid! Any validation failure from here on
	// rejects the report AND deletes all stored records for this pid.
	if st.lastTime == nil {
		st.lastTime = make(map[int]int64)
	}
	st.lastTime[pid] = ts

	if badKV || rawLen > osc7577MaxSequenceBytes {
		st.purgePID(pid)
		return
	}
	if hasNeed {
		if rawNeed == "" {
			st.purgePID(pid)
			return
		}
		for _, reqKey := range strings.Split(rawNeed, ",") {
			switch reqKey {
			case "pid", "time", "mac", "argv", "clear", "cwd", "need":
			default:
				st.purgePID(pid)
				return
			}
		}
	}
	if hasArgv == hasClear {
		// Must specify exactly one of argv or clear=1.
		st.purgePID(pid)
		return
	}
	if hasClear {
		if rawClear != "1" {
			st.purgePID(pid)
			return
		}
		st.purgePID(pid)
		return
	}

	// Decode and validate argv.
	parts := strings.Split(rawArgv, ",")
	if len(parts) == 0 || len(parts) > osc7577MaxArgv {
		st.purgePID(pid)
		return
	}
	argv := make([]string, len(parts))
	for i, enc := range parts {
		dec, derr := decodeOSC7577Base64(enc)
		if derr != nil || !validResumeText(dec) {
			st.purgePID(pid)
			return
		}
		argv[i] = dec
	}
	if !validResumeExecutable(argv[0]) {
		st.purgePID(pid)
		return
	}

	var cwd string
	if hasCwd {
		dec, derr := decodeOSC7577Base64(rawCwd)
		if derr != nil || !validResumeText(dec) || !isResumeAbsolutePath(dec) {
			st.purgePID(pid)
			return
		}
		cwd = dec
	}

	if st.records == nil {
		st.records = make(map[int]ResumeRecord)
	}
	st.records[pid] = ResumeRecord{
		PID:       pid,
		Time:      ts,
		Argv:      argv,
		Cwd:       cwd,
		UserID:    currentUserID(),
		UpdatedAt: nowUnix,
	}
	st.emitChange()
}

func decodeOSC7577Base64(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	b, err := base64.StdEncoding.DecodeString(raw)
	if err != nil {
		return "", err
	}
	if !utf8.Valid(b) {
		return "", errors.New("invalid utf-8")
	}
	return string(b), nil
}

// VerifyOSC7577Stream feeds raw terminal bytes through the real OSC 7577 host
// parser using token, pid, and unixTime, returning the final active ResumeRecord (if any).
func VerifyOSC7577Stream(token string, pid int, unixTime int64, raw []byte) (*ResumeRecord, int) {
	s := newScreen(Size{Cols: 80, Rows: 24})
	s.osc7577.token = token
	s.osc7577.nowFn = func() time.Time { return time.Unix(unixTime, 0) }
	s.osc7577.pidCheck = func(p int, _ uint64) bool { return p == pid }
	changes := 0
	s.osc7577.onChange = func(_ *ResumeRecord) {
		changes++
	}
	s.parser.feed(s, raw)
	return s.osc7577.latestRecord(), changes
}

// BuildResumeShellCommand wraps rec.Argv inside the user's default login shell
// so shell startup files initialize the environment before exec-ing rec.Argv
// verbatim as positional parameters (zero shell source concatenation).
func BuildResumeShellCommand(shellCmd []string, rec ResumeRecord) []string {
	if len(rec.Argv) == 0 {
		return shellCmd
	}
	if len(shellCmd) == 0 || strings.TrimSpace(shellCmd[0]) == "" {
		return append([]string(nil), rec.Argv...)
	}
	exe := shellCmd[0]
	base := strings.ToLower(strings.TrimSuffix(filepath.Base(exe), ".exe"))
	if runtime.GOOS == "windows" {
		if base == "pwsh" || base == "powershell" {
			args := []string{exe, "-NoLogo", "-Command", `& $args[0] @($args[1..($args.Length-1)])`, "--"}
			return append(args, rec.Argv...)
		}
		return append([]string(nil), rec.Argv...)
	}
	switch base {
	case "fish":
		args := []string{exe, "-l", "-c", "exec $argv", "--"}
		return append(args, rec.Argv...)
	case "sh", "dash", "bash", "zsh", "ksh", "ash":
		args := []string{exe, "-l", "-c", `exec "$@"`, "--"}
		return append(args, rec.Argv...)
	default:
		args := []string{exe, "-c", `exec "$@"`, "--"}
		return append(args, rec.Argv...)
	}
}

// ResumeStore persists validated OSC 7577 pane resume records under <dataDir>
// with 0600 file permissions.
type ResumeStore struct {
	mu      sync.Mutex
	path    string
	records map[string]ResumeRecord
}

type resumeStoreFile struct {
	Records map[string]ResumeRecord `json:"records"`
}

// OpenResumeStore loads persisted pane resume records from path (creating none until Save).
func OpenResumeStore(path string) *ResumeStore {
	rs := &ResumeStore{
		path:    path,
		records: make(map[string]ResumeRecord),
	}
	if strings.TrimSpace(path) != "" {
		if raw, err := os.ReadFile(path); err == nil {
			var doc resumeStoreFile
			if json.Unmarshal(raw, &doc) == nil && doc.Records != nil {
				rs.records = doc.Records
			}
		}
	}
	return rs
}

// Save stores or clears a pane's resume record and flushes atomically with mode 0600.
func (rs *ResumeStore) Save(paneKey string, rec *ResumeRecord) error {
	if rs == nil || strings.TrimSpace(paneKey) == "" {
		return nil
	}
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if rec == nil {
		if _, ok := rs.records[paneKey]; !ok {
			return nil
		}
		delete(rs.records, paneKey)
	} else {
		rs.records[paneKey] = *rec
	}
	return rs.flushLocked()
}

// Load retrieves a saved resume record for paneKey, discarding it if it belongs
// to a different OS user than the current process.
func (rs *ResumeStore) Load(paneKey string) (ResumeRecord, bool) {
	if rs == nil || strings.TrimSpace(paneKey) == "" {
		return ResumeRecord{}, false
	}
	rs.mu.Lock()
	defer rs.mu.Unlock()
	rec, ok := rs.records[paneKey]
	if !ok || len(rec.Argv) == 0 {
		return ResumeRecord{}, false
	}
	if cur := currentUserID(); cur != "" && rec.UserID != "" && rec.UserID != cur {
		delete(rs.records, paneKey)
		_ = rs.flushLocked()
		return ResumeRecord{}, false
	}
	return rec, true
}

// Delete removes one pane's persisted resume record.
func (rs *ResumeStore) Delete(paneKey string) error {
	return rs.Save(paneKey, nil)
}

// DeleteSession removes all persisted resume records belonging to sessionID ("<sessionID>:<pane>").
func (rs *ResumeStore) DeleteSession(sessionID string) error {
	if rs == nil || strings.TrimSpace(sessionID) == "" {
		return nil
	}
	rs.mu.Lock()
	defer rs.mu.Unlock()
	prefix := sessionID + ":"
	changed := false
	for k := range rs.records {
		if k == sessionID || strings.HasPrefix(k, prefix) {
			delete(rs.records, k)
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return rs.flushLocked()
}

func (rs *ResumeStore) flushLocked() error {
	if strings.TrimSpace(rs.path) == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(rs.path), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(resumeStoreFile{Records: rs.records}, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	tmp := rs.path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, rs.path); err != nil {
		_ = os.Remove(tmp)
		return os.WriteFile(rs.path, raw, 0o600)
	}
	_ = os.Chmod(rs.path, 0o600)
	return nil
}
