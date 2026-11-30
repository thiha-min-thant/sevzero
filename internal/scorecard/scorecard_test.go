package scorecard

import (
	"math"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func yes() *bool { b := true; return &b }
func no() *bool  { b := false; return &b }

func check(sess, id string, passed, within *bool) session.Record {
	return session.Record{Event: "check", SessionID: sess, ScenarioID: id, Passed: passed, WithinLimit: within}
}

func TestScenarioStates(t *testing.T) {
	e, _ := exam.Lookup("ckne")
	specs := []*scenario.Spec{
		{ID: "k8s/dns/a", Exams: []string{"ckne/service-networking-and-dns"}},
		{ID: "k8s/dns/b", Exams: []string{"ckne/service-networking-and-dns"}},
		{ID: "k8s/dns/c", Exams: []string{"ckne/service-networking-and-dns"}},
		{ID: "k8s/dns/d", Exams: []string{"ckne/service-networking-and-dns", "cka/troubleshooting"}},
		{ID: "k8s/policy/e", Exams: []string{"ckne/network-security-and-policy"}},
		{ID: "k8s/other/f", Exams: []string{"cka/storage"}},
	}
	records := []session.Record{
		// a: failed, then passed in time without hints: clean.
		check("a-1", "k8s/dns/a", no(), yes()),
		check("a-1", "k8s/dns/a", yes(), yes()),
		// b: passed, but after a hint: tried.
		{Event: "hint", SessionID: "b-1", ScenarioID: "k8s/dns/b"},
		check("b-1", "k8s/dns/b", yes(), yes()),
		// c: passed over the limit: tried.
		check("c-1", "k8s/dns/c", yes(), no()),
		// d: hinted once, clean in a later session; a later failure does not undo it.
		{Event: "hint", SessionID: "d-1", ScenarioID: "k8s/dns/d"},
		check("d-1", "k8s/dns/d", yes(), yes()),
		check("d-2", "k8s/dns/d", yes(), yes()),
		check("d-3", "k8s/dns/d", no(), yes()),
	}
	card := Build(e, specs, nil, records)

	want := map[string]State{"k8s/dns/a": Clean, "k8s/dns/b": Tried, "k8s/dns/c": Tried, "k8s/dns/d": Clean, "k8s/policy/e": Untried}
	got := map[string]State{}
	for _, d := range card.Domains {
		for _, it := range d.Items {
			got[it.ID] = it.State
		}
	}
	if len(got) != len(want) {
		t.Fatalf("items = %v", got)
	}
	for id, st := range want {
		if got[id] != st {
			t.Errorf("%s = %s, want %s", id, got[id], st)
		}
	}
	// Two domains have material: 25 + 25. Half of the first is clean, none
	// of the second: 12.5.
	if card.DomainsWithMaterial() != 2 {
		t.Errorf("DomainsWithMaterial = %d, want 2", card.DomainsWithMaterial())
	}
	if card.Coverage() != 50 {
		t.Errorf("Coverage = %d, want 50", card.Coverage())
	}
	if r := card.Readiness(); math.Abs(r-12.5) > 1e-9 {
		t.Errorf("Readiness = %v, want 12.5", r)
	}
}

func TestLatestAnswerDecides(t *testing.T) {
	e, _ := exam.Lookup("kcna")
	bank := &quiz.Bank{Exam: "kcna"}
	for _, d := range e.Domains {
		bank.Questions = append(bank.Questions, quiz.Question{ID: "kcna-" + d.Slug, Domain: d.Slug})
	}
	var records []session.Record
	for _, d := range e.Domains {
		id := quiz.RecordID("kcna", "kcna-"+d.Slug)
		records = append(records,
			session.Record{Event: "quiz", ScenarioID: id, Passed: no()},
			session.Record{Event: "quiz", ScenarioID: id, Passed: yes()})
	}
	// An answer for another exam with the same suffix must not count.
	records = append(records, session.Record{Event: "quiz", ScenarioID: quiz.RecordID("kcsa", "kcna-kubernetes-fundamentals"), Passed: no()})
	card := Build(e, nil, bank, records)
	if card.Coverage() != 100 || math.Abs(card.Readiness()-100) > 1e-9 {
		t.Fatalf("coverage %d readiness %v, want 100 and 100", card.Coverage(), card.Readiness())
	}
	// Getting one wrong afterwards takes it away again.
	records = append(records, session.Record{Event: "quiz", ScenarioID: quiz.RecordID("kcna", "kcna-kubernetes-fundamentals"), Passed: no()})
	card = Build(e, nil, bank, records)
	if r := card.Readiness(); math.Abs(r-56) > 1e-9 {
		t.Errorf("Readiness = %v, want 56 (100 minus the 44%% domain)", r)
	}
}

func TestEmptyCard(t *testing.T) {
	e, _ := exam.Lookup("cks")
	card := Build(e, nil, nil, nil)
	if card.Coverage() != 0 || card.Readiness() != 0 || len(card.Domains) != len(e.Domains) {
		t.Errorf("card = %+v", card)
	}
}
