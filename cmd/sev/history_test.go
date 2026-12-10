package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/history"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newHistoryTestApp(t *testing.T, scenariosDir, quizzesDir, homeDir string, now time.Time) (*app, *bytes.Buffer) {
	t.Helper()
	var out bytes.Buffer
	a := &app{
		opts: &options{
			scenariosDir: scenariosDir,
			quizzesDir:   quizzesDir,
			home:         homeDir,
		},
		out:   &out,
		err:   &out,
		in:    strings.NewReader(""),
		clock: func() time.Time { return now },
	}
	return a, &out
}

func TestHistoryCommand(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	homeDir := t.TempDir()
	now := time.Date(2026, 5, 1, 12, 0, 0, 0, time.UTC)

	writeTestScenario(t, scenariosDir, "k8s/troubleshooting/crash-pod", "15m", []string{"cka/troubleshooting"}, false)
	writeTestScenario(t, scenariosDir, "k8s/storage/broken-pvc", "20m", []string{"cka/storage"}, false)

	store := session.NewStore(homeDir)
	s1, err := store.Create("k8s/troubleshooting/crash-pod", scenario.TrackK8s, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	s2, err := store.Create("k8s/storage/broken-pvc", scenario.TrackK8s, 20*time.Minute)
	if err != nil {
		t.Fatal(err)
	}

	records := []session.Record{
		{At: now.Add(-30 * time.Minute), Event: "check", SessionID: s1.ID, ScenarioID: s1.ScenarioID, Passed: boolPtr(true), Elapsed: session.Duration(5 * time.Minute), WithinLimit: boolPtr(true)},
		{At: now.Add(-20 * time.Minute), Event: "check", SessionID: s2.ID, ScenarioID: s2.ScenarioID, Passed: boolPtr(false), Elapsed: session.Duration(7 * time.Minute), WithinLimit: boolPtr(true)},
		{At: now.Add(-10 * time.Minute), Event: "quiz", SessionID: "quiz-kcna-1", ScenarioID: quiz.RecordID("kcna", "q1"), Passed: boolPtr(true)},
	}
	for _, r := range records {
		if err := store.Record(r); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("default text output", func(t *testing.T) {
		a, out := newHistoryTestApp(t, scenariosDir, quizzesDir, homeDir, now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err != nil {
			t.Fatalf("history failed: %v", err)
		}
		got := out.String()
		for _, want := range []string{"WHEN", "CLEAN", "FAIL", "k8s/troubleshooting/crash-pod", "Summary:", "Clean pass:", "Avg solve time:", "Weakest exam domains:", "cka/storage"} {
			if !strings.Contains(got, want) {
				t.Errorf("history output missing %q\ngot:\n%s", want, got)
			}
		}
	})

	t.Run("exam and failed filters", func(t *testing.T) {
		a, out := newHistoryTestApp(t, scenariosDir, quizzesDir, homeDir, now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--exam", "cka", "--failed"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("history --exam cka --failed failed: %v", err)
		}
		got := out.String()
		if !strings.Contains(got, "k8s/storage/broken-pvc") {
			t.Errorf("expected broken-pvc in output:\n%s", got)
		}
		if strings.Contains(got, "k8s/troubleshooting/crash-pod") || strings.Contains(got, "quiz/kcna/q1") {
			t.Errorf("unexpected non-matching entries in output:\n%s", got)
		}
	})

	t.Run("json output and limit", func(t *testing.T) {
		a, out := newHistoryTestApp(t, scenariosDir, quizzesDir, homeDir, now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--limit", "1", "--json"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("history --json failed: %v", err)
		}
		var report history.Report
		if err := json.Unmarshal(out.Bytes(), &report); err != nil {
			t.Fatalf("invalid json: %v\n%s", err, out.String())
		}
		if len(report.Entries) != 1 || report.Summary.TotalRuns != 3 {
			t.Fatalf("json report = %+v, want 1 entry and TotalRuns=3", report)
		}
	})

	t.Run("unknown exam errors", func(t *testing.T) {
		a, _ := newHistoryTestApp(t, scenariosDir, quizzesDir, homeDir, now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--exam", "bogus"})
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "unknown exam") {
			t.Fatalf("expected unknown exam error, got %v", err)
		}
	})

	t.Run("negative limit errors", func(t *testing.T) {
		a, _ := newHistoryTestApp(t, scenariosDir, quizzesDir, homeDir, now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--limit", "-1"})
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "--limit") {
			t.Fatalf("expected --limit error, got %v", err)
		}
	})

	t.Run("empty history outside checkout succeeds", func(t *testing.T) {
		missing := filepath.Join(t.TempDir(), "missing")
		a, out := newHistoryTestApp(t, missing, missing, t.TempDir(), now)
		cmd := newHistoryCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err != nil {
			t.Fatalf("empty history failed: %v", err)
		}
		if !strings.Contains(out.String(), "No runs recorded yet") {
			t.Errorf("unexpected output: %s", out.String())
		}
	})
}

func TestReviewCommand(t *testing.T) {
	homeDir := t.TempDir()
	now := time.Date(2026, 5, 1, 12, 10, 0, 0, time.UTC)

	t.Run("no sessions returns friendly error", func(t *testing.T) {
		a, _ := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "no sessions found") {
			t.Fatalf("expected no sessions error, got %v", err)
		}
	})

	store := session.NewStore(homeDir)
	sess, err := store.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	sess.StartedAt = now.Add(-6 * time.Minute)
	sess.HintsUsed = 1
	if err := store.Save(sess); err != nil {
		t.Fatal(err)
	}

	t.Run("missing transcript returns friendly error", func(t *testing.T) {
		a, _ := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "no transcript found") {
			t.Fatalf("expected no transcript error, got %v", err)
		}
	})

	rawTranscript := "\x1b[1;32mroot@box:~#\x1b[0m ps aux\r\nPID 42 runaway\r\n\x1b[1;32mroot@box:~#\x1b[0m kill 42\r\n"
	if err := os.WriteFile(sess.TranscriptPath(), []byte(rawTranscript), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Run("default cleaned review with post-mortem summary", func(t *testing.T) {
		a, out := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err != nil {
			t.Fatalf("review failed: %v", err)
		}
		got := out.String()
		for _, want := range []string{
			"Post-mortem summary",
			"Session:  " + sess.ID,
			"Scenario: linux/process/runaway-logger",
			"Outcome:  IN PROGRESS",
			"State:    active",
			"Elapsed:  6m00s (limit 15m00s)",
			"Hints:    1",
			"Commands: ~2 (top: kill (1), ps (1))",
			"root@box:~# ps aux",
			"root@box:~# kill 42",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("review output missing %q\ngot:\n%s", want, got)
			}
		}
		if strings.Contains(got, "\x1b[") {
			t.Errorf("cleaned review output still contains ANSI escapes:\n%q", got)
		}
	})

	t.Run("cleaned review with tail keeps full post-mortem command stats", func(t *testing.T) {
		if err := store.Record(session.Record{
			At: now.Add(-1 * time.Minute), Event: "check", SessionID: sess.ID,
			ScenarioID: sess.ScenarioID, Passed: boolPtr(true),
		}); err != nil {
			t.Fatal(err)
		}
		a, out := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--tail", "1"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("review --tail 1 failed: %v", err)
		}
		got := out.String()
		for _, want := range []string{
			"Outcome:  PASSED",
			"Commands: ~2 (top: kill (1), ps (1))",
			"root@box:~# kill 42",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("review --tail output missing %q\ngot:\n%s", want, got)
			}
		}
		if strings.Contains(got, "ps aux") {
			t.Errorf("expected --tail 1 to omit earlier transcript lines:\n%s", got)
		}
	})

	t.Run("raw and tail flags omit post-mortem header", func(t *testing.T) {
		a, out := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"runaway-logger", "--raw", "--tail", "1"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("review --raw --tail failed: %v", err)
		}
		got := out.String()
		if !strings.Contains(got, "\x1b[1;32mroot@box:~#\x1b[0m kill 42") {
			t.Errorf("expected raw last line in output:\n%q", got)
		}
		if strings.Contains(got, "ps aux") {
			t.Errorf("expected --tail 1 to omit earlier lines:\n%s", got)
		}
		if strings.Contains(got, "Post-mortem summary") {
			t.Errorf("expected --raw to omit post-mortem summary header:\n%s", got)
		}
	})

	t.Run("negative tail errors", func(t *testing.T) {
		a, _ := newHistoryTestApp(t, t.TempDir(), t.TempDir(), homeDir, now)
		cmd := newReviewCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--tail", "-2"})
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "--tail") {
			t.Fatalf("expected --tail error, got %v", err)
		}
	})
}

func TestRootRegistersHistoryAndReview(t *testing.T) {
	root := newRootCmd()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs([]string{"--help"})
	if err := root.Execute(); err != nil {
		t.Fatalf("root --help failed: %v", err)
	}
	got := out.String()
	for _, want := range []string{"history", "review"} {
		if !strings.Contains(got, want) {
			t.Errorf("root --help missing %q\ngot:\n%s", want, got)
		}
	}
}
