package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestExamCommand(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	homeDir := t.TempDir()

	writeTestScenario(t, scenariosDir, "k8s/rbac/forbidden-settings", "15m", []string{"cka/troubleshooting"}, false)
	writeTestScenario(t, scenariosDir, "k8s/workloads/stuck-rollout", "15m", []string{"cka/workloads-and-scheduling"}, false)
	writeTwoQuestionBank(t, quizzesDir, "kcna")

	st := session.NewStore(homeDir)
	// Clean pass for forbidden-settings, tried-but-failed for stuck-rollout.
	if err := st.Record(session.Record{
		Event:       "check",
		SessionID:   "s-clean",
		ScenarioID:  "k8s/rbac/forbidden-settings",
		Passed:      boolPtr(true),
		WithinLimit: boolPtr(true),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.Record(session.Record{
		Event:       "check",
		SessionID:   "s-fail",
		ScenarioID:  "k8s/workloads/stuck-rollout",
		Passed:      boolPtr(false),
		WithinLimit: boolPtr(true),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.Record(session.Record{
		Event:      "quiz",
		SessionID:  "q-1",
		ScenarioID: quiz.RecordID("kcna", "kcna-q1"),
		Passed:     boolPtr(true),
	}); err != nil {
		t.Fatal(err)
	}

	runExam := func(t *testing.T, sDir, qDir string, args ...string) (string, error) {
		t.Helper()
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: sDir, quizzesDir: qDir, home: homeDir},
			out:  &out,
			err:  &out,
			in:   strings.NewReader(""),
		}
		cmd := newExamCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs(args)
		err := cmd.Execute()
		return out.String(), err
	}

	t.Run("overview table lists all exams", func(t *testing.T) {
		got, err := runExam(t, scenariosDir, quizzesDir)
		if err != nil {
			t.Fatalf("exam err = %v", err)
		}
		for _, want := range []string{"EXAM", "kcna", "cka", "lfcs", "READINESS"} {
			if !strings.Contains(got, want) {
				t.Errorf("exam output missing %q:\n%s", want, got)
			}
		}
	})

	t.Run("hands-on exam scorecard shows clean, tried, and empty domains", func(t *testing.T) {
		got, err := runExam(t, scenariosDir, quizzesDir, "cka")
		if err != nil {
			t.Fatalf("exam cka err = %v", err)
		}
		for _, want := range []string{
			"[x] scenario k8s/rbac/forbidden-settings",
			"[~] scenario k8s/workloads/stuck-rollout",
			"no practice material yet",
			"Next: `sev list --exam cka`",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("exam cka output missing %q:\n%s", want, got)
			}
		}
	})

	t.Run("multiple-choice exam scorecard shows quiz next hint", func(t *testing.T) {
		got, err := runExam(t, scenariosDir, quizzesDir, "kcna")
		if err != nil {
			t.Fatalf("exam kcna err = %v", err)
		}
		for _, want := range []string{
			"[x] question kcna-q1",
			"[ ] question kcna-q2",
			"Next: `sev quiz kcna`",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("exam kcna output missing %q:\n%s", want, got)
			}
		}
	})

	t.Run("unknown exam returns error", func(t *testing.T) {
		_, err := runExam(t, scenariosDir, quizzesDir, "unknown-exam")
		if err == nil || !strings.Contains(err.Error(), "unknown exam") {
			t.Fatalf("exam unknown err = %v", err)
		}
	})

	t.Run("overview fails if quizzes dir missing", func(t *testing.T) {
		_, err := runExam(t, scenariosDir, t.TempDir()+"/missing")
		if err == nil || !strings.Contains(err.Error(), "SEV_QUIZZES") {
			t.Fatalf("exam missing quizzes err = %v", err)
		}
	})
}

func TestListCommand(t *testing.T) {
	t.Run("empty scenarios directory", func(t *testing.T) {
		emptyDir := t.TempDir()
		homeDir := t.TempDir()
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: emptyDir, quizzesDir: t.TempDir(), home: homeDir},
			out:  &out,
			err:  &out,
		}
		cmd := newListCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err != nil {
			t.Fatalf("list empty err = %v", err)
		}
		if !strings.Contains(out.String(), "No scenarios found") {
			t.Errorf("unexpected output: %s", out.String())
		}

		out.Reset()
		cmd = newListCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--exam", "cka"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("list empty --exam cka err = %v", err)
		}
		if !strings.Contains(out.String(), "tagged as practice for cka") {
			t.Errorf("unexpected output: %s", out.String())
		}
	})

	t.Run("table, exam filter, active sessions, json, and unknown exam", func(t *testing.T) {
		scenariosDir := t.TempDir()
		homeDir := t.TempDir()
		writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
		writeTestScenario(t, scenariosDir, "k8s/rbac/forbidden-settings", "20m", []string{"cka/troubleshooting"}, false)

		st := session.NewStore(homeDir)
		sess, err := st.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
		if err != nil {
			t.Fatal(err)
		}

		runList := func(args ...string) (string, error) {
			var out bytes.Buffer
			a := &app{
				opts:  &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: homeDir},
				out:   &out,
				err:   &out,
				clock: func() time.Time { return sess.StartedAt.Add(3 * time.Minute) },
			}
			cmd := newListCmd(a)
			cmd.SilenceUsage = true
			cmd.SilenceErrors = true
			cmd.SetArgs(args)
			err := cmd.Execute()
			return out.String(), err
		}

		got, err := runList()
		if err != nil {
			t.Fatalf("list err = %v", err)
		}
		for _, want := range []string{"linux/process/runaway-logger", "k8s/rbac/forbidden-settings", "Active sessions:", sess.ID} {
			if !strings.Contains(got, want) {
				t.Errorf("list output missing %q:\n%s", want, got)
			}
		}

		got, err = runList("--exam", "cka")
		if err != nil {
			t.Fatalf("list --exam cka err = %v", err)
		}
		if !strings.Contains(got, "k8s/rbac/forbidden-settings") || strings.Contains(got, "linux/process/runaway-logger\t") {
			t.Errorf("list --exam cka did not filter properly:\n%s", got)
		}

		got, err = runList("--json")
		if err != nil {
			t.Fatalf("list --json err = %v", err)
		}
		var parsed []scenarioJSON
		if err := json.Unmarshal([]byte(got), &parsed); err != nil {
			t.Fatalf("list --json invalid JSON: %v\n%s", err, got)
		}
		if len(parsed) != 2 {
			t.Errorf("list --json len = %d, want 2", len(parsed))
		}

		if _, err := runList("--exam", "bogus"); err == nil || !strings.Contains(err.Error(), "unknown exam") {
			t.Errorf("list --exam bogus err = %v", err)
		}
	})
}

func TestHintCommand(t *testing.T) {
	scenariosDir := t.TempDir()
	homeDir := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)

	runHint := func(args ...string) (string, error) {
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: homeDir},
			out:  &out,
			err:  &out,
		}
		cmd := newHintCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs(args)
		err := cmd.Execute()
		return out.String(), err
	}

	if _, err := runHint(); err == nil {
		t.Fatal("hint with no active session succeeded")
	}

	st := session.NewStore(homeDir)
	sess, err := st.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}

	// First hint.
	got, err := runHint()
	if err != nil {
		t.Fatalf("hint #1 err = %v", err)
	}
	if !strings.Contains(got, "Hint 1/1:") {
		t.Errorf("hint #1 output = %q", got)
	}

	// Exhausted hints.
	got, err = runHint()
	if err != nil {
		t.Fatalf("hint #2 err = %v", err)
	}
	if !strings.Contains(got, "No more hints") {
		t.Errorf("hint #2 output = %q", got)
	}

	// --all repeats all hints.
	got, err = runHint("--all", "--session", sess.ID)
	if err != nil {
		t.Fatalf("hint --all err = %v", err)
	}
	if !strings.Contains(got, "Hint 1/1:") {
		t.Errorf("hint --all output = %q", got)
	}
}
