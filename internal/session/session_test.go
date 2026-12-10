package session

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCreateAndLoad(t *testing.T) {
	st := NewStore(t.TempDir())
	s, err := st.Create("linux/process/runaway-logger", "linux", 20*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(s.ID, "runaway-logger-") || len(s.ID) != len("runaway-logger-")+8 {
		t.Errorf("ID = %q, want runaway-logger-<8 hex>", s.ID)
	}
	if len(s.Nonce) != 32 {
		t.Errorf("Nonce length = %d, want 32", len(s.Nonce))
	}
	if s.State != StateActive {
		t.Errorf("State = %q, want active", s.State)
	}
	if s.Name() != "runaway-logger" {
		t.Errorf("Name = %q", s.Name())
	}
	info, err := os.Stat(filepath.Join(s.Dir, "session.json"))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Errorf("session.json mode = %o, want 600", info.Mode().Perm())
	}

	loaded, err := st.Load(s.ID)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.ID != s.ID || loaded.Nonce != s.Nonce || loaded.ScenarioID != s.ScenarioID || time.Duration(loaded.TimeLimit) != 20*time.Minute {
		t.Errorf("Load = %+v, want %+v", loaded, s)
	}
	if loaded.Dir != s.Dir {
		t.Errorf("Dir = %q, want %q", loaded.Dir, s.Dir)
	}
	if loaded.KubeconfigPath() != filepath.Join(s.Dir, "kubeconfig") {
		t.Errorf("KubeconfigPath = %q", loaded.KubeconfigPath())
	}

	s.SetRuntime("container_id", "abc")
	if err := st.Save(s); err != nil {
		t.Fatal(err)
	}
	loaded, _ = st.Load(s.ID)
	if loaded.Runtime["container_id"] != "abc" {
		t.Errorf("runtime data not persisted: %v", loaded.Runtime)
	}

	for _, bad := range []string{"", "../x", "a/b", "."} {
		if _, err := st.Load(bad); err == nil {
			t.Errorf("Load(%q) succeeded", bad)
		}
	}
	if _, err := st.Load("missing-00000000"); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Errorf("Load(missing) = %v", err)
	}
}

func TestActiveAndResolve(t *testing.T) {
	st := NewStore(t.TempDir())
	if _, err := st.Resolve("", ""); err == nil {
		t.Error("Resolve with no sessions succeeded")
	}

	a, _ := st.Create("linux/process/runaway-logger", "linux", time.Minute)
	b, _ := st.Create("k8s/rbac/forbidden-settings", "k8s", time.Minute)

	got, err := st.Resolve("", "runaway-logger")
	if err != nil || got.ID != a.ID {
		t.Errorf("Resolve(name) = %v, %v", got, err)
	}
	got, err = st.Resolve("", "k8s/rbac/forbidden-settings")
	if err != nil || got.ID != b.ID {
		t.Errorf("Resolve(id) = %v, %v", got, err)
	}
	got, err = st.Resolve(b.ID, "")
	if err != nil || got.ID != b.ID {
		t.Errorf("Resolve(session) = %v, %v", got, err)
	}
	if _, err := st.Resolve("", ""); err == nil || !strings.Contains(err.Error(), "--session") {
		t.Errorf("ambiguous Resolve = %v", err)
	}
	if _, err := st.Resolve("", "nope"); err == nil {
		t.Error("Resolve(unknown) succeeded")
	}

	if err := st.Stop(b); err != nil {
		t.Fatal(err)
	}
	active, err := st.Active()
	if err != nil || len(active) != 1 || active[0].ID != a.ID {
		t.Errorf("Active = %v, %v", active, err)
	}
	got, err = st.Resolve("", "")
	if err != nil || got.ID != a.ID {
		t.Errorf("Resolve after stop = %v, %v", got, err)
	}
	if _, err := st.Resolve(b.ID, ""); err == nil {
		t.Error("Resolve of a stopped session succeeded")
	}
	all, _ := st.List()
	if len(all) != 2 {
		t.Errorf("List = %d sessions, want 2", len(all))
	}
}

func TestTimer(t *testing.T) {
	start := time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC)
	s := &Session{StartedAt: start, TimeLimit: Duration(20 * time.Minute)}
	now := start.Add(5 * time.Minute)
	if s.Elapsed(now) != 5*time.Minute || s.Remaining(now) != 15*time.Minute || s.Expired(now) {
		t.Errorf("at +5m: elapsed=%v remaining=%v expired=%v", s.Elapsed(now), s.Remaining(now), s.Expired(now))
	}
	now = start.Add(25 * time.Minute)
	if s.Remaining(now) != 0 || !s.Expired(now) {
		t.Errorf("at +25m: remaining=%v expired=%v", s.Remaining(now), s.Expired(now))
	}
	stopped := start.Add(10 * time.Minute)
	s.StoppedAt = &stopped
	if s.Elapsed(now) != 10*time.Minute {
		t.Errorf("stopped elapsed = %v, want 10m", s.Elapsed(now))
	}
}

func TestDurationJSON(t *testing.T) {
	b, err := json.Marshal(struct{ D Duration }{Duration(90 * time.Second)})
	if err != nil || string(b) != `{"D":"1m30s"}` {
		t.Errorf("Marshal = %s, %v", b, err)
	}
	var v struct{ D Duration }
	if err := json.Unmarshal([]byte(`{"D":"2h"}`), &v); err != nil || time.Duration(v.D) != 2*time.Hour {
		t.Errorf("Unmarshal = %v, %v", v.D, err)
	}
	if err := json.Unmarshal([]byte(`{"D":"soon"}`), &v); err == nil {
		t.Error("Unmarshal accepted garbage")
	}
}

func TestRecords(t *testing.T) {
	st := NewStore(t.TempDir())
	passed := true
	if err := st.Record(Record{Event: "start", SessionID: "s1", ScenarioID: "linux/x/y"}); err != nil {
		t.Fatal(err)
	}
	if err := st.Record(Record{Event: "check", SessionID: "s1", ScenarioID: "linux/x/y", Passed: &passed, Elapsed: Duration(time.Minute)}); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(st.Root, "runs.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	if len(lines) != 2 {
		t.Fatalf("runs.jsonl has %d lines, want 2: %s", len(lines), data)
	}
	var second map[string]any
	if err := json.Unmarshal([]byte(lines[1]), &second); err != nil {
		t.Fatal(err)
	}
	if second["event"] != "check" || second["passed"] != true || second["elapsed"] != "1m0s" || second["at"] == nil {
		t.Errorf("second record = %v", second)
	}
	if _, ok := second["detail"]; ok {
		t.Error("empty detail was not omitted")
	}
	recs, err := st.Records()
	if err != nil || len(recs) != 2 || recs[0].Event != "start" {
		t.Errorf("Records = %v, %v", recs, err)
	}
}

func TestTranscript(t *testing.T) {
	path := filepath.Join(t.TempDir(), "transcript.log")
	tr, err := OpenTranscript(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tr.Write([]byte("hello\n")); err != nil {
		t.Fatal(err)
	}
	if err := tr.Close(); err != nil {
		t.Fatal(err)
	}
	tr, _ = OpenTranscript(path)
	tr.Close()
	data, _ := os.ReadFile(path)
	if c := strings.Count(string(data), "=== sev shell attached"); c != 2 {
		t.Errorf("expected 2 headers, got %d:\n%s", c, data)
	}
	if !strings.Contains(string(data), "hello\n") {
		t.Errorf("output missing:\n%s", data)
	}
}

func TestScriptCommand(t *testing.T) {
	cmd, ok := ScriptCommand("darwin", []string{"/bin/zsh", "-l"}, "/tmp/t.log")
	if !ok || strings.Join(cmd, " ") != "script -q -a /tmp/t.log /bin/zsh -l" {
		t.Errorf("darwin = %v, %v", cmd, ok)
	}
	cmd, ok = ScriptCommand("linux", []string{"/bin/bash", "-c", "echo 'hi'"}, "/tmp/t.log")
	if !ok || cmd[len(cmd)-1] != "/tmp/t.log" || cmd[4] != `'/bin/bash' '-c' 'echo '"'"'hi'"'"''` {
		t.Errorf("linux = %q, %v", cmd, ok)
	}
	if _, ok := ScriptCommand("windows", []string{"cmd"}, "x"); ok {
		t.Error("windows should be unsupported")
	}
	if _, ok := ScriptCommand("linux", nil, "x"); ok {
		t.Error("empty argv should be unsupported")
	}
}

func TestSessionHelpersAndDurationErrors(t *testing.T) {
	s := &Session{ScenarioID: "plain-scenario", Dir: "/tmp/s1"}
	if got := s.Name(); got != "plain-scenario" {
		t.Errorf("Name() = %q, want plain-scenario", got)
	}
	if got := s.TranscriptPath(); got != filepath.Join("/tmp/s1", "transcript.log") {
		t.Errorf("TranscriptPath() = %q", got)
	}

	var v struct{ D Duration }
	if err := json.Unmarshal([]byte(`{"D":123}`), &v); err == nil {
		t.Error("Unmarshal accepted non-string duration")
	}
}

func TestStoreEdgeCases(t *testing.T) {
	t.Run("List and Records on empty store", func(t *testing.T) {
		st := NewStore(t.TempDir())
		list, err := st.List()
		if err != nil || len(list) != 0 {
			t.Errorf("List() = %v, %v; want empty, nil", list, err)
		}
		recs, err := st.Records()
		if err != nil || len(recs) != 0 {
			t.Errorf("Records() = %v, %v; want empty, nil", recs, err)
		}
	})

	t.Run("Save without Dir set and Load errors", func(t *testing.T) {
		st := NewStore(t.TempDir())
		s := &Session{
			ID:         "manual-0001",
			ScenarioID: "linux/net/dns",
			Track:      "linux",
			StartedAt:  time.Now().UTC().Truncate(time.Second),
			State:      StateActive,
		}
		if err := st.Save(s); err != nil {
			t.Fatalf("Save() error = %v", err)
		}
		if s.Dir == "" {
			t.Fatal("Save() did not populate s.Dir")
		}

		// Corrupt JSON in session.json.
		corruptDir := filepath.Join(st.sessionsDir(), "corrupt-0001")
		if err := os.MkdirAll(corruptDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(corruptDir, "session.json"), []byte("{bad"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := st.Load("corrupt-0001"); err == nil || !strings.Contains(err.Error(), "corrupt-0001") {
			t.Errorf("Load(corrupt) = %v, want parse error", err)
		}

		// session.json is a directory (non-ErrNotExist read error).
		dirSession := filepath.Join(st.sessionsDir(), "dir-0001", "session.json")
		if err := os.MkdirAll(dirSession, 0o700); err != nil {
			t.Fatal(err)
		}
		if _, err := st.Load("dir-0001"); err == nil || strings.Contains(err.Error(), "not found") {
			t.Errorf("Load(dir) = %v, want non-not-found error", err)
		}

		// Save fails when session.json is an existing directory (rename error).
		if err := st.Save(&Session{ID: "dir-0001"}); err == nil {
			t.Error("Save() succeeded when session.json is a directory")
		}

		// Stray file and corrupt/foreign dirs are ignored by List().
		if err := os.WriteFile(filepath.Join(st.sessionsDir(), "stray.txt"), []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
		all, err := st.List()
		if err != nil {
			t.Fatalf("List() error = %v", err)
		}
		if len(all) != 1 || all[0].ID != "manual-0001" {
			t.Errorf("List() = %v, want only manual-0001", all)
		}
	})

	t.Run("Create, Save, List, Active, Resolve errors on blocked paths", func(t *testing.T) {
		rootFile := filepath.Join(t.TempDir(), "not-a-dir")
		if err := os.WriteFile(rootFile, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
		st := NewStore(rootFile)
		if _, err := st.Create("plain", "linux", time.Minute); err == nil {
			t.Error("Create() succeeded when root is a file")
		}
		if err := st.Save(&Session{ID: "x"}); err == nil {
			t.Error("Save() succeeded when root is a file")
		}
		if _, err := st.List(); err == nil {
			t.Error("List() succeeded when sessions path is under a file")
		}
		if _, err := st.Active(); err == nil {
			t.Error("Active() succeeded when List() fails")
		}
		if _, err := st.Resolve("", ""); err == nil {
			t.Error("Resolve() succeeded when Active() fails")
		}
		if _, err := st.Resolve("missing-1234", ""); err == nil {
			t.Error("Resolve(missing) succeeded")
		}
		if err := st.Record(Record{Event: "start"}); err == nil {
			t.Error("Record() succeeded when root is a file")
		}
	})

	t.Run("Records blank lines, corrupt JSON, and unreadable runs.jsonl", func(t *testing.T) {
		st := NewStore(t.TempDir())
		fixedAt := time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC)
		if err := st.Record(Record{At: fixedAt, Event: "start", SessionID: "s1", ScenarioID: "linux/a/b"}); err != nil {
			t.Fatal(err)
		}
		// Append a blank line between records and verify Records skips it.
		f, err := os.OpenFile(st.runsPath(), os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = f.WriteString("\n")
		_ = f.Close()
		if err := st.Record(Record{At: fixedAt.Add(time.Second), Event: "stop", SessionID: "s1", ScenarioID: "linux/a/b"}); err != nil {
			t.Fatal(err)
		}
		recs, err := st.Records()
		if err != nil || len(recs) != 2 || !recs[0].At.Equal(fixedAt) {
			t.Fatalf("Records() = %v, %v", recs, err)
		}

		// Corrupt JSON line.
		if err := os.WriteFile(st.runsPath(), []byte("{not-json}\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := st.Records(); err == nil || !strings.Contains(err.Error(), "runs.jsonl") {
			t.Errorf("Records(corrupt) = %v, want runs.jsonl error", err)
		}

		// runs.jsonl is a directory: both Record and Records fail.
		st2 := NewStore(t.TempDir())
		if err := os.MkdirAll(st2.runsPath(), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := st2.Record(Record{Event: "start"}); err == nil {
			t.Error("Record() succeeded when runs.jsonl is a directory")
		}
		if _, err := st2.Records(); err == nil {
			t.Error("Records() succeeded when runs.jsonl is a directory")
		}
	})

	t.Run("OpenTranscript error on missing parent", func(t *testing.T) {
		badPath := filepath.Join(t.TempDir(), "no-such-dir", "transcript.log")
		if _, err := OpenTranscript(badPath); err == nil || !strings.Contains(err.Error(), "open transcript") {
			t.Errorf("OpenTranscript(badPath) = %v", err)
		}
	})
}
