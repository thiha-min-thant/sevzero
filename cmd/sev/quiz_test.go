package main

import (
	"bytes"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/mock"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func writeTwoQuestionBank(t *testing.T, dir, examID string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	content := fmt.Sprintf(`spec_version: 1
exam: %s
questions:
  - id: %s-q1
    domain: kubernetes-fundamentals
    question: Which component assigns newly created Pods to nodes?
    options:
      - kube-scheduler
      - kube-proxy
      - kubelet
      - etcd
    answer: 1
    explanation: kube-scheduler watches unscheduled Pods and selects a suitable node for them.
    reference: https://kubernetes.io/docs/concepts/architecture/
  - id: %s-q2
    domain: container-orchestration
    question: Which object exposes a set of Pods behind a stable virtual IP?
    options:
      - ConfigMap
      - Service
      - Secret
      - LimitRange
    answer: 2
    explanation: A Service provides a stable virtual IP and DNS name for a set of Pods.
    reference: https://kubernetes.io/docs/concepts/services-networking/service/
`, examID, examID, examID)
	if err := os.WriteFile(filepath.Join(dir, examID+".yaml"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

// correctLetters computes the shuffled option letter ("a".."d") for each
// question in order, mirroring quiz.Ask / quiz.Sit's rng.Perm(len(q.Options)).
func correctLetters(questions []*quiz.Question, rng *rand.Rand) []string {
	letters := make([]string, len(questions))
	for i, q := range questions {
		perm := rng.Perm(len(q.Options))
		for pos, orig := range perm {
			if orig == q.Answer-1 {
				letters[i] = string(rune('a' + pos))
				break
			}
		}
	}
	return letters
}

func wrongLetter(right string) string {
	if right == "a" {
		return "b"
	}
	return "a"
}

func TestQuizCommand(t *testing.T) {
	t.Run("validation errors", func(t *testing.T) {
		quizzesDir := t.TempDir()
		writeTwoQuestionBank(t, quizzesDir, "kcna")

		tests := []struct {
			name    string
			args    []string
			wantErr string
		}{
			{
				name:    "unknown exam",
				args:    []string{"nope"},
				wantErr: "unknown exam",
			},
			{
				name:    "missing bank for valid multiple-choice exam",
				args:    []string{"kcsa"},
				wantErr: "no question bank for kcsa",
			},
			{
				name:    "unknown domain",
				args:    []string{"kcna", "--domain", "not-a-domain"},
				wantErr: "has no domain",
			},
			{
				name:    "valid domain with no questions in bank",
				args:    []string{"kcna", "--domain", "cloud-native-architecture"},
				wantErr: "no questions for kcna in domain",
			},
		}

		for _, tc := range tests {
			t.Run(tc.name, func(t *testing.T) {
				var out bytes.Buffer
				a := &app{
					opts: &options{
						scenariosDir: t.TempDir(),
						quizzesDir:   quizzesDir,
						home:         t.TempDir(),
					},
					out: &out,
					err: &out,
					in:  strings.NewReader(""),
				}
				cmd := newQuizCmd(a)
				cmd.SilenceUsage = true
				cmd.SilenceErrors = true
				cmd.SetArgs(tc.args)
				err := cmd.Execute()
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("quiz %v err = %v, want substring %q", tc.args, err, tc.wantErr)
				}
			})
		}
	})

	t.Run("all right exits zero and records answers", func(t *testing.T) {
		quizzesDir := t.TempDir()
		homeDir := t.TempDir()
		writeTwoQuestionBank(t, quizzesDir, "kcna")

		const seed int64 = 7
		bank, err := quiz.LoadExam(quizzesDir, "kcna")
		if err != nil {
			t.Fatal(err)
		}
		// Compute exact answers with the same seed and rng sequence as newQuizCmd.
		rng := rand.New(rand.NewSource(seed))
		qs := quiz.Pick(bank, "", 0, func(*quiz.Question) int { return 0 }, rng)
		answers := correctLetters(qs, rng)

		var out bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: t.TempDir(), quizzesDir: quizzesDir, home: homeDir},
			out:   &out,
			err:   &out,
			in:    strings.NewReader(strings.Join(answers, "\n") + "\n"),
			clock: func() time.Time { return time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC) },
		}
		cmd := newQuizCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"kcna", "--all", "--seed", "7"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("quiz --all err = %v\nout:\n%s", err, out.String())
		}
		if !strings.Contains(out.String(), "Answered 2 of 2, 2 right (100%).") {
			t.Errorf("unexpected output:\n%s", out.String())
		}
		recs, err := session.NewStore(homeDir).Records()
		if err != nil || len(recs) != 2 {
			t.Fatalf("Records() = %d, %v; want 2", len(recs), err)
		}
	})

	t.Run("wrong answer exits 1, lists revisit, and prior history is read on rerun", func(t *testing.T) {
		quizzesDir := t.TempDir()
		homeDir := t.TempDir()
		writeTwoQuestionBank(t, quizzesDir, "kcna")

		// Seed prior history: q1 was right, q2 was wrong.
		st := session.NewStore(homeDir)
		if err := st.Record(session.Record{
			Event:      "quiz",
			SessionID:  "prev",
			ScenarioID: quiz.RecordID("kcna", "kcna-q1"),
			Passed:     boolPtr(true),
		}); err != nil {
			t.Fatal(err)
		}
		if err := st.Record(session.Record{
			Event:      "quiz",
			SessionID:  "prev",
			ScenarioID: quiz.RecordID("kcna", "kcna-q2"),
			Passed:     boolPtr(false),
		}); err != nil {
			t.Fatal(err)
		}

		// With --count 1 and --seed 0 (clock-driven), q2 (last=1) is picked before q1 (last=2).
		fixedNow := time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC)
		bank, err := quiz.LoadExam(quizzesDir, "kcna")
		if err != nil {
			t.Fatal(err)
		}
		last := map[string]int{"kcna-q1": 2, "kcna-q2": 1}
		rng := rand.New(rand.NewSource(fixedNow.UnixNano()))
		qs := quiz.Pick(bank, "", 1, func(q *quiz.Question) int { return last[q.ID] }, rng)
		right := correctLetters(qs, rng)[0]

		var out bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: t.TempDir(), quizzesDir: quizzesDir, home: homeDir},
			out:   &out,
			err:   &out,
			in:    strings.NewReader(wrongLetter(right) + "\n"),
			clock: func() time.Time { return fixedNow },
		}
		cmd := newQuizCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"kcna", "--count", "1"})
		err = cmd.Execute()
		var ee *exitError
		if !errors.As(err, &ee) || ee.code != exitCodeFail {
			t.Fatalf("quiz wrong err = %v, want exitCodeFail", err)
		}
		if !strings.Contains(out.String(), "To revisit: kcna-q2") {
			t.Errorf("expected revisit line for kcna-q2, got:\n%s", out.String())
		}
	})
}

func TestMockPaper(t *testing.T) {
	t.Run("missing bank", func(t *testing.T) {
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: t.TempDir(), quizzesDir: t.TempDir(), home: t.TempDir()},
			out:  &out,
			err:  &out,
			in:   strings.NewReader(""),
		}
		err := runMockCmd(a, "kcna")
		if err == nil || !strings.Contains(err.Error(), "no question bank for kcna") {
			t.Fatalf("mock kcna err = %v", err)
		}
	})

	t.Run("passing paper records quiz and mock events", func(t *testing.T) {
		quizzesDir := t.TempDir()
		homeDir := t.TempDir()
		writeTwoQuestionBank(t, quizzesDir, "kcna")

		const seed int64 = 11
		e, _ := exam.Lookup("kcna")
		bank, err := quiz.LoadExam(quizzesDir, "kcna")
		if err != nil {
			t.Fatal(err)
		}
		rng := rand.New(rand.NewSource(seed))
		paper := mock.Paper(e, bank, 2, rng)
		answers := correctLetters(paper, rng)

		now := time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC)
		var out bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: t.TempDir(), quizzesDir: quizzesDir, home: homeDir},
			out:   &out,
			err:   &out,
			in:    strings.NewReader(strings.Join(answers, "\n") + "\n"),
			clock: func() time.Time { return now },
		}
		if err := runMockCmd(a, "kcna", "--questions", "2", "--seed", "11"); err != nil {
			t.Fatalf("mock kcna pass err = %v\nout:\n%s", err, out.String())
		}
		if !strings.Contains(out.String(), "Score 100%.") {
			t.Errorf("expected 100%% score:\n%s", out.String())
		}
		recs, err := session.NewStore(homeDir).Records()
		if err != nil || len(recs) != 3 {
			t.Fatalf("Records() = %d, %v; want 3 (2 quiz + 1 mock)", len(recs), err)
		}
		if recs[2].Event != "mock" || recs[2].Passed == nil || !*recs[2].Passed {
			t.Errorf("last record = %+v, want passed mock", recs[2])
		}
	})

	t.Run("failing paper with fewer bank questions than requested shows review", func(t *testing.T) {
		quizzesDir := t.TempDir()
		homeDir := t.TempDir()
		writeTwoQuestionBank(t, quizzesDir, "kcna")

		const seed int64 = 13
		e, _ := exam.Lookup("kcna")
		bank, err := quiz.LoadExam(quizzesDir, "kcna")
		if err != nil {
			t.Fatal(err)
		}
		rng := rand.New(rand.NewSource(seed))
		paper := mock.Paper(e, bank, e.Questions, rng)
		rights := correctLetters(paper, rng)
		answers := make([]string, len(rights))
		for i, r := range rights {
			answers[i] = wrongLetter(r)
		}

		now := time.Date(2026, 10, 4, 12, 0, 0, 0, time.UTC)
		var out bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: t.TempDir(), quizzesDir: quizzesDir, home: homeDir},
			out:   &out,
			err:   &out,
			in:    strings.NewReader(strings.Join(answers, "\n") + "\n"),
			clock: func() time.Time { return now },
		}
		err = runMockCmd(a, "kcna", "--seed", "13")
		var ee *exitError
		if !errors.As(err, &ee) || ee.code != exitCodeFail {
			t.Fatalf("mock kcna fail err = %v, want exitCodeFail", err)
		}
		got := out.String()
		for _, want := range []string{
			"fewer than the",
			"Score 0%.",
			"The answers that were wrong:",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("output missing %q:\n%s", want, got)
			}
		}
	})
}
