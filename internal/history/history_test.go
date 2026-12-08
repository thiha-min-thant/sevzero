package history

import (
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func bptr(b bool) *bool { return &b }

func TestBuildAndSummary(t *testing.T) {
	base := time.Date(2026, 5, 1, 10, 0, 0, 0, time.UTC)

	specs := []*scenario.Spec{
		{ID: "k8s/troubleshooting/crash-pod", Exams: []string{"cka/troubleshooting"}},
		{ID: "k8s/storage/broken-pvc", Exams: []string{"cka/storage"}},
		{ID: "linux/process/runaway-logger"},
	}
	banks := []*quiz.Bank{
		{
			Exam: "kcna",
			Questions: []quiz.Question{
				{ID: "q-control-plane", Domain: "kubernetes-fundamentals"},
				{ID: "q-etcd", Domain: "kubernetes-fundamentals"},
			},
		},
	}
	sessions := []*session.Session{
		{ID: "crash-pod-1111", ScenarioID: "k8s/troubleshooting/crash-pod", TimeLimit: session.Duration(15 * time.Minute)},
		{ID: "broken-pvc-2222", ScenarioID: "k8s/storage/broken-pvc", TimeLimit: session.Duration(20 * time.Minute)},
		{ID: "runaway-3333", ScenarioID: "linux/process/runaway-logger", TimeLimit: session.Duration(10 * time.Minute), HintsUsed: 2},
	}

	records := []session.Record{
		// Clean pass on crash-pod (4m)
		{At: base, Event: "start", SessionID: "crash-pod-1111", ScenarioID: "k8s/troubleshooting/crash-pod"},
		{At: base.Add(4 * time.Minute), Event: "check", SessionID: "crash-pod-1111", ScenarioID: "k8s/troubleshooting/crash-pod", Passed: bptr(true), Elapsed: session.Duration(4 * time.Minute), WithinLimit: bptr(true)},
		// Hint taken AFTER clean pass should not retroactively taint earlier check
		{At: base.Add(5 * time.Minute), Event: "hint", SessionID: "crash-pod-1111", ScenarioID: "k8s/troubleshooting/crash-pod"},

		// Failed check, then hint, then non-clean pass on broken-pvc (8m)
		{At: base.Add(10 * time.Minute), Event: "check", SessionID: "broken-pvc-2222", ScenarioID: "k8s/storage/broken-pvc", Passed: bptr(false), Elapsed: session.Duration(3 * time.Minute), WithinLimit: bptr(true)},
		{At: base.Add(12 * time.Minute), Event: "hint", SessionID: "broken-pvc-2222", ScenarioID: "k8s/storage/broken-pvc"},
		{At: base.Add(18 * time.Minute), Event: "check", SessionID: "broken-pvc-2222", ScenarioID: "k8s/storage/broken-pvc", Passed: bptr(true), Elapsed: session.Duration(8 * time.Minute), WithinLimit: bptr(true)},

		// Over-limit pass on runaway-logger (12m > 10m), with fallback HintsUsed=2 from session
		{At: base.Add(25 * time.Minute), Event: "check", SessionID: "runaway-3333", ScenarioID: "linux/process/runaway-logger", Passed: bptr(true), Elapsed: session.Duration(12 * time.Minute), WithinLimit: bptr(false)},

		// Quiz answers for kcna
		{At: base.Add(30 * time.Minute), Event: "quiz", SessionID: "quiz-kcna-1", ScenarioID: quiz.RecordID("kcna", "q-control-plane"), Passed: bptr(true)},
		{At: base.Add(31 * time.Minute), Event: "quiz", SessionID: "quiz-kcna-1", ScenarioID: quiz.RecordID("kcna", "q-etcd"), Passed: bptr(false)},

		// Mock sitting for cka
		{At: base.Add(40 * time.Minute), Event: "mock", SessionID: "mock-cka-1", ScenarioID: "mock/cka", Passed: bptr(false), Elapsed: session.Duration(45 * time.Minute), Detail: "1/3 scenarios, 33%"},
	}

	report := Build(records, sessions, specs, banks, Filter{})

	// 4 scenario checks + 2 quiz + 1 mock = 7 entries
	if report.Summary.TotalRuns != 7 {
		t.Fatalf("TotalRuns = %d, want 7", report.Summary.TotalRuns)
	}
	if report.Summary.PassedRuns != 4 || report.Summary.FailedRuns != 3 {
		t.Fatalf("Passed/Failed = %d/%d, want 4/3", report.Summary.PassedRuns, report.Summary.FailedRuns)
	}
	// Clean runs: crash-pod check + q-control-plane quiz = 2
	if report.Summary.CleanRuns != 2 {
		t.Fatalf("CleanRuns = %d, want 2", report.Summary.CleanRuns)
	}
	// Avg solve time over passed runs with Elapsed > 0: (4m + 8m + 12m) / 3 = 8m
	if report.Summary.SolvedCount != 3 || time.Duration(report.Summary.AvgSolveTime) != 8*time.Minute {
		t.Fatalf("SolvedCount=%d AvgSolveTime=%v, want 3 and 8m", report.Summary.SolvedCount, time.Duration(report.Summary.AvgSolveTime))
	}

	// Newest-first ordering
	if len(report.Entries) != 7 {
		t.Fatalf("len(Entries) = %d, want 7", len(report.Entries))
	}
	if report.Entries[0].Kind != KindMock || report.Entries[0].ID != "mock/cka" {
		t.Errorf("Entries[0] = %+v, want mock/cka", report.Entries[0])
	}
	// Earliest entry (index 6) is crash-pod clean pass with 0 hints and 15m limit
	earliest := report.Entries[6]
	if !earliest.Clean || earliest.HintsUsed != 0 || time.Duration(earliest.TimeLimit) != 15*time.Minute {
		t.Errorf("earliest entry = %+v, want clean=true hints=0 limit=15m", earliest)
	}
	// Runaway-logger entry (index 3) falls back to session.HintsUsed == 2
	runaway := report.Entries[3]
	if runaway.ID != "linux/process/runaway-logger" || runaway.HintsUsed != 2 || runaway.Clean {
		t.Errorf("runaway entry = %+v, want hints=2 clean=false", runaway)
	}

	// Weakest domains: cka/storage (0/1 clean = 0%, weight 10%) before kcna/kubernetes-fundamentals (1/2 = 50%, weight 46%).
	// cka/troubleshooting is 1/1 clean so it is excluded.
	if len(report.Summary.WeakestDomains) != 2 {
		t.Fatalf("WeakestDomains = %+v, want 2 domains", report.Summary.WeakestDomains)
	}
	if report.Summary.WeakestDomains[0].ExamID != "cka" || report.Summary.WeakestDomains[0].Slug != "storage" {
		t.Errorf("WeakestDomains[0] = %+v, want cka/storage", report.Summary.WeakestDomains[0])
	}
	if report.Summary.WeakestDomains[1].ExamID != "kcna" || report.Summary.WeakestDomains[1].Slug != "kubernetes-fundamentals" {
		t.Errorf("WeakestDomains[1] = %+v, want kcna/kubernetes-fundamentals", report.Summary.WeakestDomains[1])
	}
}

func TestBuildFiltersAndLimit(t *testing.T) {
	base := time.Date(2026, 5, 1, 10, 0, 0, 0, time.UTC)
	specs := []*scenario.Spec{
		{ID: "k8s/troubleshooting/crash-pod", Exams: []string{"cka/troubleshooting"}},
		{ID: "k8s/storage/broken-pvc", Exams: []string{"cka/storage"}},
	}
	records := []session.Record{
		{At: base, Event: "check", SessionID: "s1", ScenarioID: "k8s/troubleshooting/crash-pod", Passed: bptr(false), Elapsed: session.Duration(2 * time.Minute), WithinLimit: bptr(true)},
		{At: base.Add(time.Minute), Event: "check", SessionID: "s2", ScenarioID: "k8s/storage/broken-pvc", Passed: bptr(true), Elapsed: session.Duration(5 * time.Minute), WithinLimit: bptr(true)},
		{At: base.Add(2 * time.Minute), Event: "quiz", SessionID: "q1", ScenarioID: quiz.RecordID("kcna", "q1"), Passed: bptr(false)},
		{At: base.Add(3 * time.Minute), Event: "mock", SessionID: "m1", ScenarioID: "mock/cka", Passed: bptr(false), Elapsed: session.Duration(30 * time.Minute)},
	}

	t.Run("exam filter", func(t *testing.T) {
		r := Build(records, nil, specs, nil, Filter{ExamID: "CKA"})
		if r.Summary.TotalRuns != 3 {
			t.Fatalf("TotalRuns = %d, want 3", r.Summary.TotalRuns)
		}
		for _, e := range r.Entries {
			if e.Kind == KindQuiz {
				t.Errorf("unexpected kcna quiz entry in cka filter: %+v", e)
			}
		}
	})

	t.Run("failed only filter", func(t *testing.T) {
		r := Build(records, nil, specs, nil, Filter{FailedOnly: true})
		if r.Summary.TotalRuns != 3 || r.Summary.PassedRuns != 0 || r.Summary.FailedRuns != 3 {
			t.Fatalf("summary = %+v, want 3 failed runs", r.Summary)
		}
		for _, e := range r.Entries {
			if e.Passed {
				t.Errorf("unexpected passed entry with FailedOnly: %+v", e)
			}
		}
	})

	t.Run("limit truncates entries but preserves summary totals", func(t *testing.T) {
		r := Build(records, nil, specs, nil, Filter{Limit: 2})
		if len(r.Entries) != 2 {
			t.Fatalf("len(Entries) = %d, want 2", len(r.Entries))
		}
		if r.Summary.TotalRuns != 4 {
			t.Fatalf("TotalRuns = %d, want 4", r.Summary.TotalRuns)
		}
		if r.Entries[0].ID != "mock/cka" || r.Entries[1].ID != "quiz/kcna/q1" {
			t.Errorf("entries = %+v, want newest 2", r.Entries)
		}
	})
}

func TestLoadFromStore(t *testing.T) {
	store := session.NewStore(t.TempDir())
	sess, err := store.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Record(session.Record{
		Event:       "check",
		SessionID:   sess.ID,
		ScenarioID:  sess.ScenarioID,
		Passed:      bptr(true),
		Elapsed:     session.Duration(3 * time.Minute),
		WithinLimit: bptr(true),
	}); err != nil {
		t.Fatal(err)
	}

	r, err := Load(store, nil, nil, Filter{Limit: 20})
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if r.Summary.TotalRuns != 1 || r.Summary.CleanRuns != 1 || len(r.Entries) != 1 {
		t.Fatalf("unexpected report: %+v", r)
	}
	if time.Duration(r.Entries[0].TimeLimit) != 15*time.Minute {
		t.Errorf("TimeLimit = %v, want 15m", time.Duration(r.Entries[0].TimeLimit))
	}
}
