package history

import (
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestSessionOutcome(t *testing.T) {
	pass := true
	fail := false

	active := &session.Session{ID: "s1", State: session.StateActive}
	stopped := &session.Session{ID: "s1", State: session.StateStopped}

	if got := SessionOutcome(active, nil); got != OutcomeInProgress {
		t.Errorf("active without checks = %q, want %q", got, OutcomeInProgress)
	}
	if got := SessionOutcome(stopped, nil); got != OutcomeFailed {
		t.Errorf("stopped without checks = %q, want %q", got, OutcomeFailed)
	}
	if got := SessionOutcome(active, []session.Record{
		{Event: "check", SessionID: "other", Passed: &pass},
	}); got != OutcomeInProgress {
		t.Errorf("other session check should be ignored: got %q, want %q", got, OutcomeInProgress)
	}
	if got := SessionOutcome(active, []session.Record{
		{Event: "check", SessionID: "s1", Passed: &fail},
	}); got != OutcomeFailed {
		t.Errorf("failed check = %q, want %q", got, OutcomeFailed)
	}
	if got := SessionOutcome(stopped, []session.Record{
		{Event: "check", SessionID: "s1", Passed: &fail},
		{Event: "check", SessionID: "s1", Passed: &pass},
	}); got != OutcomePassed {
		t.Errorf("fail then pass = %q, want %q", got, OutcomePassed)
	}
}

func TestAnalyzeTranscript(t *testing.T) {
	transcript := `=== sev shell attached 2026-05-01T12:00:00Z
Script started on 2026-05-01 12:00:00+00:00
sev@runaway-logger:~$ ps aux | grep wren
sev       42  99.0  0.5  1234  567 ?  R  12:00  1:00 /usr/local/bin/wren-agent
sev@runaway-logger:~$ sudo -u root lsof /var/log/wren/agent.log
# this is a comment in output, not a command
  indented $ line should be ignored
sev@runaway-logger:~$ KUBECONFIG=/tmp/k kubectl get pods -n ledger && kubectl describe pod phoenix-api -n ledger | grep -i "a | b"
sev@runaway-logger:~$ timeout 5s curl -sf http://127.0.0.1:8080/healthz; ss -tulpn
bash-5.2$ /usr/bin/pkill -f wren-agent
user@mac ~ % kubectl logs deploy/phoenix-api -n ledger
$ exit
=== sev shell detached 2026-05-01T12:05:00Z
Script done on 2026-05-01 12:05:00+00:00
`

	count, top := AnalyzeTranscript(transcript)
	if count != 7 {
		t.Fatalf("AnalyzeTranscript command count = %d, want 7", count)
	}
	wantTop := []CommandCount{
		{Name: "kubectl", Count: 3},
		{Name: "grep", Count: 2},
		{Name: "curl", Count: 1},
		{Name: "lsof", Count: 1},
		{Name: "pkill", Count: 1},
	}
	if len(top) != len(wantTop) {
		t.Fatalf("len(top) = %d (%+v), want %d (%+v)", len(top), top, len(wantTop), wantTop)
	}
	for i := range wantTop {
		if top[i] != wantTop[i] {
			t.Errorf("top[%d] = %+v, want %+v", i, top[i], wantTop[i])
		}
	}
}

func TestFormatCommandSummary(t *testing.T) {
	if got := FormatCommandSummary(0, nil); got != "0" {
		t.Errorf("zero = %q, want %q", got, "0")
	}
	if got := FormatCommandSummary(3, nil); got != "~3" {
		t.Errorf("no top = %q, want %q", got, "~3")
	}
	got := FormatCommandSummary(5, []CommandCount{{Name: "kubectl", Count: 3}, {Name: "grep", Count: 2}})
	want := "~5 (top: kubectl (3), grep (2))"
	if got != want {
		t.Errorf("with top = %q, want %q", got, want)
	}
}

func TestBuildPostMortem(t *testing.T) {
	started := time.Date(2026, 5, 1, 12, 0, 0, 0, time.UTC)
	stopped := started.Add(4 * time.Minute)
	sess := &session.Session{
		ID:         "missing-key-abcd",
		ScenarioID: "k8s/config/missing-key",
		Track:      scenario.TrackK8s,
		StartedAt:  started,
		StoppedAt:  &stopped,
		TimeLimit:  session.Duration(15 * time.Minute),
		State:      session.StateStopped,
		HintsUsed:  0,
	}
	passed := true
	records := []session.Record{
		{Event: "check", SessionID: sess.ID, ScenarioID: sess.ScenarioID, Passed: &passed},
	}
	cleaned := "sev@missing-key:~$ kubectl get pods -n ledger\nsev@missing-key:~$ kubectl describe pod api -n ledger\n"

	pm := BuildPostMortem(sess, records, cleaned, started.Add(10*time.Minute))
	if pm.Outcome != OutcomePassed {
		t.Errorf("Outcome = %q, want %q", pm.Outcome, OutcomePassed)
	}
	if pm.Elapsed != 4*time.Minute {
		t.Errorf("Elapsed = %s, want 4m", pm.Elapsed)
	}
	if pm.CommandCount != 2 {
		t.Errorf("CommandCount = %d, want 2", pm.CommandCount)
	}
	if len(pm.TopCommands) != 1 || pm.TopCommands[0] != (CommandCount{Name: "kubectl", Count: 2}) {
		t.Errorf("TopCommands = %+v, want [kubectl:2]", pm.TopCommands)
	}
}
