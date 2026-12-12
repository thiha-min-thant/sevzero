package scorecard

import (
	"strings"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func makeSpec(t *testing.T, id, typ, level, limit string, exams ...string) *scenario.Spec {
	t.Helper()
	// Use Build's spec shape via YAML-like fields; Duration() reads unexported limit,
	// so load via temp dir only when duration matters or use a small helper.
	return &scenario.Spec{
		ID:        id,
		Title:     "Title for " + id,
		Type:      typ,
		Level:     level,
		TimeLimit: limit,
		Exams:     exams,
	}
}

func TestRecommendHandsOnProgressAndFilters(t *testing.T) {
	t.Parallel()
	cka, ok := exam.Lookup("cka")
	if !ok {
		t.Fatal("cka exam not found")
	}

	s1 := makeSpec(t, "k8s/control-plane/a", scenario.TypeFix, "beginner", "15m", "cka/troubleshooting")
	s2 := makeSpec(t, "k8s/control-plane/b", scenario.TypeTask, "intermediate", "20m", "cka/troubleshooting")
	s3 := makeSpec(t, "k8s/networking/c", scenario.TypeGuided, "beginner", "15m", "cka/servicing-and-networking")
	specs := []*scenario.Spec{s1, s2, s3}

	// Initially Troubleshooting (30% weight, 0/2 clean) beats Servicing (20% weight, 0/1 clean).
	// Within Troubleshooting, beginner s1 precedes intermediate s2.
	card := Build(cka, specs, nil, nil)
	rec, ok := Recommend(card, specs, NextOptions{})
	if !ok {
		t.Fatal("Recommend returned false")
	}
	if rec.ScenarioID != s1.ID || rec.DomainSlug != "troubleshooting" || rec.State != "untried" {
		t.Fatalf("first rec = %+v, want %s in troubleshooting (untried)", rec, s1.ID)
	}

	// Mark s1 clean -> Troubleshooting gap drops to 30 * 0.5 = 15, Servicing gap is 20 * 1.0 = 20 -> Servicing wins!
	passed, inLimit := true, true
	recs := []session.Record{
		{Event: "check", SessionID: "s1", ScenarioID: s1.ID, Passed: &passed, WithinLimit: &inLimit},
	}
	card2 := Build(cka, specs, nil, recs)
	rec2, ok := Recommend(card2, specs, NextOptions{})
	if !ok || rec2.ScenarioID != s3.ID {
		t.Fatalf("second rec = %+v, want %s", rec2, s3.ID)
	}

	// Level filter intermediate picks s2 even when Servicing has a beginner scenario.
	rec3, ok := Recommend(card2, specs, NextOptions{Level: "intermediate"})
	if !ok || rec3.ScenarioID != s2.ID {
		t.Fatalf("level=intermediate rec = %+v, want %s", rec3, s2.ID)
	}

	// Filter with no matches returns false.
	if _, ok := Recommend(card2, specs, NextOptions{Level: "advanced"}); ok {
		t.Error("expected false when no scenarios match level=advanced")
	}

	// All clean falls back to review message in highest-weight domain.
	allClean := []session.Record{
		{Event: "check", SessionID: "s1", ScenarioID: s1.ID, Passed: &passed, WithinLimit: &inLimit},
		{Event: "check", SessionID: "s2", ScenarioID: s2.ID, Passed: &passed, WithinLimit: &inLimit},
		{Event: "check", SessionID: "s3", ScenarioID: s3.ID, Passed: &passed, WithinLimit: &inLimit},
	}
	cardAll := Build(cka, specs, nil, allClean)
	recAll, ok := Recommend(cardAll, specs, NextOptions{})
	if !ok || !strings.Contains(recAll.Reason, "all domains clean") || recAll.State != "clean" {
		t.Fatalf("all-clean rec = %+v", recAll)
	}
}

func TestRecommendMultipleChoice(t *testing.T) {
	t.Parallel()
	kcna, ok := exam.Lookup("kcna")
	if !ok {
		t.Fatal("kcna exam not found")
	}
	bank := &quiz.Bank{
		Exam: "kcna",
		Questions: []quiz.Question{
			{ID: "q1", Domain: "kubernetes-fundamentals"},
			{ID: "q2", Domain: "container-orchestration"},
		},
	}
	passed := true
	// q1 clean -> kubernetes-fundamentals 1/1 clean (gap 0); container-orchestration 0/1 clean (gap 28).
	recs := []session.Record{
		{Event: "quiz", ScenarioID: "quiz/kcna/q1", Passed: &passed},
	}
	card := Build(kcna, nil, bank, recs)
	rec, ok := Recommend(card, nil, NextOptions{})
	if !ok {
		t.Fatal("Recommend(kcna) returned false")
	}
	if rec.DomainSlug != "container-orchestration" || rec.Command != "sev quiz kcna --domain container-orchestration" {
		t.Fatalf("kcna rec = %+v", rec)
	}

	if _, ok := Recommend(nil, nil, NextOptions{}); ok {
		t.Error("Recommend(nil) should return false")
	}
}
