package quizadd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestScalar(t *testing.T) {
	t.Parallel()

	cases := []struct {
		in   string
		want string
	}{
		{"plain text", "plain text"},
		{"  trimmed  ", "trimmed"},
		{"key: value", `"key: value"`},
		{"has # comment", `"has # comment"`},
		{"trailing:", `"trailing:"`},
		{"-dash-start", `"-dash-start"`},
		{"[bracket]", `"[bracket]"`},
		{`key: "quotes" and \slash`, `"key: \"quotes\" and \\slash"`},
		{"true", `"true"`},
		{"NO", `"NO"`},
		{"null", `"null"`},
		{"~", `"~"`},
		{"42", `"42"`},
		{"-3.14", `"-3.14"`},
		{"", `""`},
	}

	for _, tc := range cases {
		if got := Scalar(tc.in); got != tc.want {
			t.Errorf("Scalar(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestRender(t *testing.T) {
	t.Parallel()

	q := Question{
		ID:          "demo-q1",
		Domain:      "fundamentals",
		Question:    "What does kube-scheduler do: pick a node?",
		Options:     []string{"Yes", "No", "Maybe", "Never"},
		Answer:      1,
		Explanation: "It binds Pods to Nodes.",
		Reference:   "https://kubernetes.io/docs/concepts/architecture/",
	}

	got, err := Render(q)
	if err != nil {
		t.Fatalf("Render() error = %v", err)
	}
	want := strings.Join([]string{
		"  - id: demo-q1",
		"    domain: fundamentals",
		`    question: "What does kube-scheduler do: pick a node?"`,
		"    options:",
		`      - "Yes"`,
		`      - "No"`,
		"      - Maybe",
		"      - Never",
		"    answer: 1",
		"    explanation: It binds Pods to Nodes.",
		"    reference: https://kubernetes.io/docs/concepts/architecture/",
	}, "\n") + "\n"

	if got != want {
		t.Errorf("Render() mismatch:\ngot:\n%s\nwant:\n%s", got, want)
	}

	bad := q
	bad.Answer = 5
	if _, err := Render(bad); err == nil {
		t.Error("Render() with answer=5 expected error, got nil")
	}

	badOpts := q
	badOpts.Options = []string{"only", "two"}
	if _, err := Render(badOpts); err == nil {
		t.Error("Render() with 2 options expected error, got nil")
	}
}

func TestBalance(t *testing.T) {
	t.Parallel()

	qs := []Question{
		{ID: "q0", Options: []string{"right0", "b", "c", "d"}, Answer: 1},
		{ID: "q1", Options: []string{"right1", "b", "c", "d"}, Answer: 1},
		{ID: "q2", Options: []string{"right2", "b", "c", "d"}, Answer: 1},
		{ID: "q3", Options: []string{"right3", "b", "c", "d"}, Answer: 1},
		{ID: "q4", Options: []string{"right4", "b", "c", "d"}, Answer: 1},
	}

	Balance(qs, 0)

	for i, q := range qs {
		wantAns := (i % 4) + 1
		if q.Answer != wantAns {
			t.Errorf("q[%d].Answer = %d, want %d", i, q.Answer, wantAns)
		}
		wantRight := "right" + string(rune('0'+i))
		if q.Options[q.Answer-1] != wantRight {
			t.Errorf("q[%d].Options[%d] = %q, want %q", i, q.Answer-1, q.Options[q.Answer-1], wantRight)
		}
	}
}

func TestInsert(t *testing.T) {
	t.Parallel()

	initial := `spec_version: 1
exam: demo
questions:
  # ---- Domain A ----
  - id: existing-a1
    domain: domain-a
    question: Existing A?
    options:
      - A1
      - A2
      - A3
      - A4
    answer: 1
    explanation: Because A1.
    reference: https://example.com/a
  # ---- Domain B ----
  - id: existing-b1
    domain: domain-b
    question: Existing B?
    options:
      - B1
      - B2
      - B3
      - B4
    answer: 2
    explanation: Because B2.
    reference: https://example.com/b
`
	path := filepath.Join(t.TempDir(), "demo.yaml")
	if err := os.WriteFile(path, []byte(initial), 0o644); err != nil {
		t.Fatalf("write initial bank: %v", err)
	}

	sections := []Section{
		{Domain: "domain-a", Following: "  # ---- Domain B ----"},
		{Domain: "domain-b", Following: ""},
	}
	batch := []Question{
		{
			ID:          "existing-a1", // duplicate of existing, must be skipped
			Domain:      "domain-a",
			Question:    "Should be skipped",
			Options:     []string{"1", "2", "3", "4"},
			Answer:      1,
			Explanation: "Skip.",
			Reference:   "https://example.com/skip",
		},
		{
			ID:          "new-a2",
			Domain:      "domain-a",
			Question:    "New A: with colon?",
			Options:     []string{"correct-a2", "w1", "w2", "w3"},
			Answer:      1,
			Explanation: "New A explanation.",
			Reference:   "https://example.com/a2",
		},
		{
			ID:          "new-b2",
			Domain:      "domain-b",
			Question:    "New B?",
			Options:     []string{"correct-b2", "w1", "w2", "w3"},
			Answer:      1,
			Explanation: "New B explanation.",
			Reference:   "https://example.com/b2",
		},
	}

	sum, err := Insert(path, sections, batch)
	if err != nil {
		t.Fatalf("Insert() error = %v", err)
	}
	if sum.Total != 4 {
		t.Errorf("sum.Total = %d, want 4", sum.Total)
	}
	if sum.PerDomain["domain-a"] != 2 || sum.PerDomain["domain-b"] != 2 {
		t.Errorf("sum.PerDomain = %v, want domain-a:2 domain-b:2", sum.PerDomain)
	}
	// new-a2 is balanced to answer 1, new-b2 to answer 2
	if sum.AnswerPositions[1] != 2 || sum.AnswerPositions[2] != 2 {
		t.Errorf("sum.AnswerPositions = %v, want 1:2 2:2", sum.AnswerPositions)
	}

	outBytes, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read updated bank: %v", err)
	}
	out := string(outBytes)
	idxA2 := strings.Index(out, "id: new-a2")
	idxSecB := strings.Index(out, "# ---- Domain B ----")
	idxB2 := strings.Index(out, "id: new-b2")
	if !(idxA2 > 0 && idxA2 < idxSecB && idxSecB < idxB2) {
		t.Errorf("questions placed in wrong sections: idxA2=%d idxSecB=%d idxB2=%d\n%s", idxA2, idxSecB, idxB2, out)
	}
}
