// Package session tracks a running scenario: its identity, timer, runtime
// handles, hint usage and the append-only record of what happened.
//
// Sessions live under a sevzero home directory (default ~/.sevzero):
//
//	<home>/sessions/<id>/session.json   the Session
//	<home>/sessions/<id>/transcript.log shell transcript
//	<home>/sessions/<id>/kubeconfig     k8s track only
//	<home>/runs.jsonl                   one Record per event
package session

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// State is the lifecycle state of a session.
type State string

const (
	StateActive  State = "active"
	StateStopped State = "stopped"
)

// Duration is a time.Duration that marshals to JSON as a string such as
// "20m0s" so run records stay readable.
type Duration time.Duration

// MarshalJSON implements json.Marshaler.
func (d Duration) MarshalJSON() ([]byte, error) {
	return json.Marshal(time.Duration(d).String())
}

// UnmarshalJSON implements json.Unmarshaler.
func (d *Duration) UnmarshalJSON(b []byte) error {
	var s string
	if err := json.Unmarshal(b, &s); err != nil {
		return err
	}
	parsed, err := time.ParseDuration(s)
	if err != nil {
		return fmt.Errorf("duration %q: %w", s, err)
	}
	*d = Duration(parsed)
	return nil
}

// Session is one run of a scenario.
type Session struct {
	ID         string            `json:"id"`
	ScenarioID string            `json:"scenario_id"`
	Track      string            `json:"track"`
	StartedAt  time.Time         `json:"started_at"`
	StoppedAt  *time.Time        `json:"stopped_at,omitempty"`
	TimeLimit  Duration          `json:"time_limit"`
	State      State             `json:"state"`
	HintsUsed  int               `json:"hints_used"`
	Nonce      string            `json:"nonce"`
	Runtime    map[string]string `json:"runtime,omitempty"`

	// Dir is the session directory. Set by the Store, not persisted.
	Dir string `json:"-"`
}

// Elapsed returns how long the session has been running at now.
func (s *Session) Elapsed(now time.Time) time.Duration {
	end := now
	if s.StoppedAt != nil {
		end = *s.StoppedAt
	}
	return end.Sub(s.StartedAt)
}

// Remaining returns the time left before the limit, or zero once it is used up.
func (s *Session) Remaining(now time.Time) time.Duration {
	left := time.Duration(s.TimeLimit) - s.Elapsed(now)
	if left < 0 {
		return 0
	}
	return left
}

// Expired reports whether the session has run past its time limit.
func (s *Session) Expired(now time.Time) bool {
	return s.Elapsed(now) > time.Duration(s.TimeLimit)
}

// KubeconfigPath is where the k8s runtime stores this session's kubeconfig.
func (s *Session) KubeconfigPath() string { return filepath.Join(s.Dir, "kubeconfig") }

// TranscriptPath is where shell output is appended.
func (s *Session) TranscriptPath() string { return filepath.Join(s.Dir, "transcript.log") }

// Name is the last path element of the scenario id.
func (s *Session) Name() string {
	if i := strings.LastIndexByte(s.ScenarioID, '/'); i >= 0 {
		return s.ScenarioID[i+1:]
	}
	return s.ScenarioID
}

// SetRuntime stores a runtime handle such as a container id.
func (s *Session) SetRuntime(key, value string) {
	if s.Runtime == nil {
		s.Runtime = map[string]string{}
	}
	s.Runtime[key] = value
}

func (s *Session) matchesScenario(ref string) bool {
	return s.ID == ref || s.ScenarioID == ref || strings.HasSuffix(s.ScenarioID, "/"+ref)
}

// Record is one line in runs.jsonl.
type Record struct {
	At          time.Time `json:"at"`
	Event       string    `json:"event"` // start, check, hint, stop, validate, quiz, mock
	SessionID   string    `json:"session_id"`
	ScenarioID  string    `json:"scenario_id"` // for a quiz event: quiz/<exam>/<question id>
	Passed      *bool     `json:"passed,omitempty"`
	Elapsed     Duration  `json:"elapsed,omitempty"`
	WithinLimit *bool     `json:"within_limit,omitempty"`
	Detail      string    `json:"detail,omitempty"`
}

// Store persists sessions and records under a root directory.
type Store struct {
	Root string
}

// NewStore returns a Store rooted at root. Directories are created lazily.
func NewStore(root string) *Store {
	return &Store{Root: root}
}

func (st *Store) sessionsDir() string { return filepath.Join(st.Root, "sessions") }

func (st *Store) runsPath() string { return filepath.Join(st.Root, "runs.jsonl") }

// Create allocates a new active session for a scenario and saves it.
func (st *Store) Create(scenarioID, track string, limit time.Duration) (*Session, error) {
	suffix, err := randomHex(4)
	if err != nil {
		return nil, err
	}
	nonce, err := randomHex(16)
	if err != nil {
		return nil, err
	}
	name := scenarioID
	if i := strings.LastIndexByte(scenarioID, '/'); i >= 0 {
		name = scenarioID[i+1:]
	}
	s := &Session{
		ID:         name + "-" + suffix,
		ScenarioID: scenarioID,
		Track:      track,
		StartedAt:  time.Now().UTC().Truncate(time.Second),
		TimeLimit:  Duration(limit),
		State:      StateActive,
		Nonce:      nonce,
	}
	s.Dir = filepath.Join(st.sessionsDir(), s.ID)
	if err := os.MkdirAll(s.Dir, 0o700); err != nil {
		return nil, fmt.Errorf("create session directory: %w", err)
	}
	if err := st.Save(s); err != nil {
		return nil, err
	}
	return s, nil
}

// Save writes the session atomically.
func (st *Store) Save(s *Session) error {
	if s.Dir == "" {
		s.Dir = filepath.Join(st.sessionsDir(), s.ID)
	}
	if err := os.MkdirAll(s.Dir, 0o700); err != nil {
		return fmt.Errorf("create session directory: %w", err)
	}
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	final := filepath.Join(s.Dir, "session.json")
	tmp, err := os.CreateTemp(s.Dir, ".session-*.json")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Chmod(tmpName, 0o600); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, final); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

// Load reads one session by id.
func (st *Store) Load(id string) (*Session, error) {
	if id == "" || strings.ContainsAny(id, `/\`) || id == "." || id == ".." {
		return nil, fmt.Errorf("invalid session id %q", id)
	}
	dir := filepath.Join(st.sessionsDir(), id)
	data, err := os.ReadFile(filepath.Join(dir, "session.json"))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("session %q not found", id)
		}
		return nil, err
	}
	var s Session
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, fmt.Errorf("session %q: %w", id, err)
	}
	s.Dir = dir
	return &s, nil
}

// List returns every session, newest first.
func (st *Store) List() ([]*Session, error) {
	entries, err := os.ReadDir(st.sessionsDir())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	var out []*Session
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		s, err := st.Load(e.Name())
		if err != nil {
			continue // a half-written or foreign directory is not a session
		}
		out = append(out, s)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].StartedAt.After(out[j].StartedAt) })
	return out, nil
}

// Active returns the sessions that have not been stopped, newest first.
func (st *Store) Active() ([]*Session, error) {
	all, err := st.List()
	if err != nil {
		return nil, err
	}
	var out []*Session
	for _, s := range all {
		if s.State == StateActive {
			out = append(out, s)
		}
	}
	return out, nil
}

// Resolve picks the session a command should act on. An explicit session id
// wins; otherwise the scenario reference (full id, name, or session id) must
// match exactly one active session; with no reference there must be exactly
// one active session.
func (st *Store) Resolve(sessionID, scenarioRef string) (*Session, error) {
	if sessionID != "" {
		s, err := st.Load(sessionID)
		if err != nil {
			return nil, err
		}
		if s.State != StateActive {
			return nil, fmt.Errorf("session %s is not active", s.ID)
		}
		return s, nil
	}
	active, err := st.Active()
	if err != nil {
		return nil, err
	}
	var matches []*Session
	for _, s := range active {
		if scenarioRef == "" || s.matchesScenario(scenarioRef) {
			matches = append(matches, s)
		}
	}
	switch len(matches) {
	case 0:
		if scenarioRef == "" {
			return nil, errors.New("no active session; run sev start <scenario> first")
		}
		return nil, fmt.Errorf("no active session for %q", scenarioRef)
	case 1:
		return matches[0], nil
	default:
		ids := make([]string, len(matches))
		for i, s := range matches {
			ids[i] = s.ID + " (" + s.ScenarioID + ")"
		}
		return nil, fmt.Errorf("several active sessions match; pass --session <id>: %s", strings.Join(ids, ", "))
	}
}

// Stop marks the session stopped and saves it.
func (st *Store) Stop(s *Session) error {
	now := time.Now().UTC().Truncate(time.Second)
	s.StoppedAt = &now
	s.State = StateStopped
	return st.Save(s)
}

// Record appends one event to runs.jsonl.
func (st *Store) Record(rec Record) error {
	if rec.At.IsZero() {
		rec.At = time.Now().UTC()
	}
	if err := os.MkdirAll(st.Root, 0o700); err != nil {
		return err
	}
	line, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	f, err := os.OpenFile(st.runsPath(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(append(line, '\n')); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}

// Records reads every record in runs.jsonl.
func (st *Store) Records() ([]Record, error) {
	data, err := os.ReadFile(st.runsPath())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	var out []Record
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if line == "" {
			continue
		}
		var r Record
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			return nil, fmt.Errorf("runs.jsonl: %w", err)
		}
		out = append(out, r)
	}
	return out, nil
}

func randomHex(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("generate random id: %w", err)
	}
	return hex.EncodeToString(b), nil
}
