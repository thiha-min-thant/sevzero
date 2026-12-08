package mock

import (
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func threeDomains() *exam.Exam {
	return &exam.Exam{ID: "x", Minutes: 100, Domains: []exam.Domain{
		{Slug: "a", Weight: 50}, {Slug: "b", Weight: 30}, {Slug: "c", Weight: 20},
	}}
}

func many(domain string, n int, limit time.Duration) []Candidate {
	var out []Candidate
	for i := 0; i < n; i++ {
		out = append(out, Candidate{ID: fmt.Sprintf("%s/%d", domain, i), Domains: []string{domain}, Limit: limit})
	}
	return out
}

func perDomain(items []Item) (map[string]int, time.Duration) {
	counts := map[string]int{}
	var sum time.Duration
	for _, it := range items {
		counts[it.Domain]++
		sum += time.Duration(it.Limit)
	}
	return counts, sum
}

func TestDrawSharesTheWorkingTimeByWeight(t *testing.T) {
	e := threeDomains()
	var candidates []Candidate
	for _, d := range []string{"a", "b", "c"} {
		candidates = append(candidates, many(d, 20, 10*time.Minute)...)
	}
	items, without := Draw(e, candidates, 100*time.Minute, rand.New(rand.NewSource(1)))
	counts, sum := perDomain(items)
	// Nine tenths of 100 minutes are for work: 45, 27 and 18 minutes.
	if sum != 90*time.Minute || counts["a"] != 4 || counts["b"] != 3 || counts["c"] != 2 {
		t.Fatalf("drew %v for %s, want a:4 b:3 c:2 for 1h30m", counts, sum)
	}
	if len(without) != 0 {
		t.Fatalf("without = %v, want none", without)
	}
	seen := map[string]bool{}
	for _, it := range items {
		if seen[it.Scenario] {
			t.Fatalf("%s drawn twice", it.Scenario)
		}
		seen[it.Scenario] = true
	}
}

func TestDrawGivesAnEmptyDomainsTimeToTheOthers(t *testing.T) {
	e := threeDomains()
	candidates := append(many("b", 20, 10*time.Minute), many("c", 20, 10*time.Minute)...)
	items, without := Draw(e, candidates, 100*time.Minute, rand.New(rand.NewSource(1)))
	counts, sum := perDomain(items)
	if len(without) != 1 || without[0] != "a" {
		t.Fatalf("without = %v, want [a]", without)
	}
	// b and c share 90 minutes three to two: 54 and 36.
	if sum != 90*time.Minute || counts["b"] < 5 || counts["c"] < 3 {
		t.Fatalf("drew %v for %s, want the sitting filled by b and c", counts, sum)
	}
}

func TestDrawTakesAScenarioOnceAndOnlyWhatFits(t *testing.T) {
	e := threeDomains()
	candidates := []Candidate{
		{ID: "shared", Domains: []string{"a", "b", "c"}, Limit: 20 * time.Minute},
		{ID: "long", Domains: []string{"a"}, Limit: 4 * time.Hour},
		{ID: "short", Domains: []string{"c"}, Limit: 10 * time.Minute},
		{ID: "broken", Domains: []string{"b"}},
	}
	items, _ := Draw(e, candidates, 60*time.Minute, rand.New(rand.NewSource(1)))
	if len(items) != 2 {
		t.Fatalf("drew %v, want shared and short only", items)
	}
	for _, it := range items {
		if it.Scenario != "shared" && it.Scenario != "short" {
			t.Fatalf("drew %s, which does not fit or has no limit", it.Scenario)
		}
	}
}

func TestDrawIsFixedByTheSeed(t *testing.T) {
	e := threeDomains()
	var candidates []Candidate
	for _, d := range []string{"a", "b", "c"} {
		candidates = append(candidates, many(d, 20, 10*time.Minute)...)
	}
	first, _ := Draw(e, candidates, 100*time.Minute, rand.New(rand.NewSource(42)))
	second, _ := Draw(e, candidates, 100*time.Minute, rand.New(rand.NewSource(42)))
	if fmt.Sprint(first) != fmt.Sprint(second) {
		t.Fatalf("the same seed drew two playlists:\n%v\n%v", first, second)
	}
}

func bankOf(e *exam.Exam, perDomain map[string]int) *quiz.Bank {
	b := &quiz.Bank{Exam: e.ID}
	for _, d := range e.Domains {
		for i := 0; i < perDomain[d.Slug]; i++ {
			b.Questions = append(b.Questions, quiz.Question{ID: fmt.Sprintf("%s-%d", d.Slug, i), Domain: d.Slug})
		}
	}
	return b
}

func seats(paper []*quiz.Question) map[string]int {
	out := map[string]int{}
	for _, q := range paper {
		out[q.Domain]++
	}
	return out
}

func TestPaperSeatsQuestionsByWeight(t *testing.T) {
	e, _ := exam.Lookup("kcna") // 44, 28, 16, 12
	all := map[string]int{}
	for _, d := range e.Domains {
		all[d.Slug] = 100
	}
	paper := Paper(e, bankOf(e, all), 60, rand.New(rand.NewSource(1)))
	got := seats(paper)
	// 26.4, 16.8, 9.6 and 7.2: the two seats lost to rounding go to .8 and .6.
	want := []int{26, 17, 10, 7}
	for i, d := range e.Domains {
		if got[d.Slug] != want[i] {
			t.Errorf("%s: %d seats, want %d", d.Slug, got[d.Slug], want[i])
		}
	}
	if len(paper) != 60 {
		t.Fatalf("paper has %d questions, want 60", len(paper))
	}
	ids := map[string]bool{}
	for _, q := range paper {
		if ids[q.ID] {
			t.Fatalf("%s is on the paper twice", q.ID)
		}
		ids[q.ID] = true
	}
}

func TestPaperHandsASmallDomainsSeatsToTheOthers(t *testing.T) {
	e, _ := exam.Lookup("kcna")
	sizes := map[string]int{}
	for i, d := range e.Domains {
		sizes[d.Slug] = 100
		if i == 1 {
			sizes[d.Slug] = 2 // the 28% domain holds two questions
		}
	}
	paper := Paper(e, bankOf(e, sizes), 60, rand.New(rand.NewSource(1)))
	got := seats(paper)
	if len(paper) != 60 || got[e.Domains[1].Slug] != 2 {
		t.Fatalf("paper has %d questions with %d from the small domain, want 60 and 2", len(paper), got[e.Domains[1].Slug])
	}

	small := map[string]int{}
	for _, d := range e.Domains {
		small[d.Slug] = 3
	}
	if paper := Paper(e, bankOf(e, small), 60, rand.New(rand.NewSource(1))); len(paper) != 12 {
		t.Fatalf("a bank of 12 gave a paper of %d", len(paper))
	}
}

func yes() *bool { b := true; return &b }
func no() *bool  { b := false; return &b }

func TestGradeCountsOnlyCleanWorkInsideTheSitting(t *testing.T) {
	start := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	at := func(m int) time.Time { return start.Add(time.Duration(m) * time.Minute) }
	s := &Sitting{Exam: "cka", Started: start, Deadline: at(120), Items: []Item{
		{Scenario: "k8s/a", Domain: "storage", Limit: session.Duration(20 * time.Minute)},
		{Scenario: "k8s/b", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		{Scenario: "k8s/c", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		{Scenario: "k8s/d", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		{Scenario: "k8s/e", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
	}}
	records := []session.Record{
		// a: started inside, failed, then passed.
		{At: at(1), Event: "start", SessionID: "a-1", ScenarioID: "k8s/a"},
		{At: at(5), Event: "check", SessionID: "a-1", ScenarioID: "k8s/a", Passed: no()},
		{At: at(9), Event: "check", SessionID: "a-1", ScenarioID: "k8s/a", Passed: yes()},
		// b: the session is from before the sitting; its pass does not count.
		{At: at(-30), Event: "start", SessionID: "b-1", ScenarioID: "k8s/b"},
		{At: at(12), Event: "check", SessionID: "b-1", ScenarioID: "k8s/b", Passed: yes()},
		// c: a hint, then a pass.
		{At: at(20), Event: "start", SessionID: "c-1", ScenarioID: "k8s/c"},
		{At: at(22), Event: "hint", SessionID: "c-1", ScenarioID: "k8s/c"},
		{At: at(25), Event: "check", SessionID: "c-1", ScenarioID: "k8s/c", Passed: yes()},
		// d: passed a minute after the deadline.
		{At: at(110), Event: "start", SessionID: "d-1", ScenarioID: "k8s/d"},
		{At: at(121), Event: "check", SessionID: "d-1", ScenarioID: "k8s/d", Passed: yes()},
		// e: never started. Something else passed meanwhile.
		{At: at(30), Event: "start", SessionID: "z-1", ScenarioID: "k8s/z"},
		{At: at(31), Event: "check", SessionID: "z-1", ScenarioID: "k8s/z", Passed: yes()},
	}
	res := s.Grade(records)
	want := map[string][3]bool{ // passed, tried, hinted
		"k8s/a": {true, true, false},
		"k8s/b": {false, false, false},
		"k8s/c": {false, true, true},
		"k8s/d": {false, false, false},
		"k8s/e": {false, false, false},
	}
	for _, o := range res.Outcomes {
		got := [3]bool{o.Passed, o.Tried, o.Hinted}
		if got != want[o.Item.Scenario] {
			t.Errorf("%s: passed, tried, hinted = %v, want %v", o.Item.Scenario, got, want[o.Item.Scenario])
		}
	}
	// 20 of 60 minutes passed.
	if res.Passed() != 1 || res.Score < 33.3 || res.Score > 33.4 {
		t.Fatalf("passed %d, score %.2f; want 1 and 33.33", res.Passed(), res.Score)
	}

	// Closed by hand after ten minutes: a's pass at minute nine still counts,
	// nothing later does.
	closed := at(10)
	s.Ended = &closed
	if s.Running(at(11)) || !s.Running(at(9)) {
		t.Fatalf("a sitting closed at minute 10 runs until then and no longer")
	}
	if res := s.Grade(records); res.Passed() != 1 || res.Outcomes[2].Tried {
		t.Fatalf("after closing at minute 10: %+v", res.Outcomes)
	}
}

func TestSaveAndLoad(t *testing.T) {
	root := t.TempDir()
	if s, err := Load(root); err != nil || s != nil {
		t.Fatalf("Load with nothing on file = %v, %v; want nil, nil", s, err)
	}
	start := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	in := &Sitting{Exam: "ckad", Seed: 9, Started: start, Deadline: start.Add(2 * time.Hour), Without: []string{"x"},
		Items: []Item{{Scenario: "k8s/a", Domain: "d", Limit: session.Duration(12 * time.Minute)}}}
	if err := Save(root, in); err != nil {
		t.Fatal(err)
	}
	out, err := Load(root)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprintf("%+v", *out) != fmt.Sprintf("%+v", *in) {
		t.Fatalf("loaded %+v, saved %+v", *out, *in)
	}
	// Corrupt mock.json preserves underlying json.SyntaxError via %w.
	if err := os.WriteFile(filepath.Join(root, "mock.json"), []byte("{bad"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Load(root); err == nil {
		t.Fatal("Load corrupt mock.json succeeded")
	} else {
		var syn *json.SyntaxError
		if !errors.As(err, &syn) {
			t.Errorf("Load corrupt mock.json error = %v, want wrapped *json.SyntaxError", err)
		}
	}
}

// Every hands-on exam must give a sitting from the repository's own
// scenarios that fits its length and is drawn from the right domains.
func TestRepositorySittings(t *testing.T) {
	specs, err := scenario.Discover("../../scenarios")
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range exam.All() {
		if e.Format != exam.FormatHandsOn {
			continue
		}
		length := time.Duration(e.Minutes) * time.Minute
		candidates := Candidates(e, specs)
		items, without := Draw(e, candidates, length, rand.New(rand.NewSource(1)))
		if len(items) < 3 {
			t.Errorf("%s: a sitting of %d scenarios", e.ID, len(items))
		}
		filed := map[string][]string{}
		for _, c := range candidates {
			filed[c.ID] = c.Domains
		}
		var sum time.Duration
		for _, it := range items {
			sum += time.Duration(it.Limit)
			ok := false
			for _, d := range filed[it.Scenario] {
				ok = ok || d == it.Domain
			}
			if !ok {
				t.Errorf("%s: %s was drawn for %s, where it is not filed", e.ID, it.Scenario, it.Domain)
			}
		}
		if limit := time.Duration(float64(length) * WorkShare); sum > limit {
			t.Errorf("%s: the playlist takes %s, more than %s", e.ID, sum, limit)
		}
		for _, slug := range without {
			for _, c := range candidates {
				for _, d := range c.Domains {
					if d == slug {
						t.Errorf("%s: %s is reported as empty and %s is filed under it", e.ID, slug, c.ID)
					}
				}
			}
		}
	}
}

func TestDrawShortPrefersShortScenariosAndPreservesWeights(t *testing.T) {
	e := threeDomains()
	var candidates []Candidate
	for _, d := range []string{"a", "b", "c"} {
		// Mix of short (10m) and long (25m) scenarios in every domain.
		candidates = append(candidates, many(d+"-short", 10, 10*time.Minute)...)
		for i := len(candidates) - 10; i < len(candidates); i++ {
			candidates[i].Domains = []string{d}
		}
		candidates = append(candidates, many(d+"-long", 10, 25*time.Minute)...)
		for i := len(candidates) - 10; i < len(candidates); i++ {
			candidates[i].Domains = []string{d}
		}
	}

	items, without := DrawWithOptions(e, candidates, 100*time.Minute, rand.New(rand.NewSource(7)), DrawOptions{Short: true})
	if len(without) != 0 {
		t.Fatalf("without = %v, want none", without)
	}
	counts, sum := perDomain(items)
	if sum != 90*time.Minute || counts["a"] != 4 || counts["b"] != 3 || counts["c"] != 2 {
		t.Fatalf("short draw got %v for %s, want a:4 b:3 c:2 for 1h30m", counts, sum)
	}
	for _, it := range items {
		if time.Duration(it.Limit) > ShortLimit {
			t.Errorf("drew long scenario %s (%s) when short scenarios were available", it.Scenario, time.Duration(it.Limit))
		}
	}

	// Same seed produces the exact same short playlist.
	again, _ := DrawWithOptions(e, candidates, 100*time.Minute, rand.New(rand.NewSource(7)), DrawOptions{Short: true})
	if fmt.Sprint(items) != fmt.Sprint(again) {
		t.Fatalf("short draw was not deterministic:\n%v\n%v", items, again)
	}
}

func TestDrawShortFallsBackToLongOnlyWhenDomainLacksShort(t *testing.T) {
	e := threeDomains()
	// Domain a has only 20m scenarios; b has one 10m and several 20m; c has plenty of 10m and 25m.
	var candidates []Candidate
	candidates = append(candidates, many("a", 5, 20*time.Minute)...)
	candidates = append(candidates, Candidate{ID: "b/short-0", Domains: []string{"b"}, Limit: 10 * time.Minute})
	candidates = append(candidates, many("b", 5, 20*time.Minute)...)
	candidates = append(candidates, many("c", 5, 10*time.Minute)...)
	for i := 0; i < 5; i++ {
		candidates = append(candidates, Candidate{ID: fmt.Sprintf("c/long-%d", i), Domains: []string{"c"}, Limit: 25 * time.Minute})
	}

	items, without := DrawWithOptions(e, candidates, 100*time.Minute, rand.New(rand.NewSource(3)), DrawOptions{Short: true})
	if len(without) != 0 {
		t.Fatalf("without = %v, want none", without)
	}
	counts, sum := perDomain(items)
	if counts["a"] == 0 {
		t.Fatalf("domain a got 0 items; expected fallback to long scenarios: %v", items)
	}
	if sum > 90*time.Minute {
		t.Fatalf("total %s exceeds working share 1h30m", sum)
	}
	// b must pick its lone short scenario before falling back to a 20m scenario.
	sawBShort := false
	for _, it := range items {
		if it.Domain == "b" && it.Scenario == "b/short-0" {
			sawBShort = true
		}
		if it.Domain == "c" && time.Duration(it.Limit) > ShortLimit {
			t.Errorf("domain c drew long scenario %s despite having plenty of short ones", it.Scenario)
		}
	}
	if !sawBShort {
		t.Errorf("domain b did not draw its short scenario before falling back: %v", items)
	}
}

func TestRepositorySittingsShort(t *testing.T) {
	specs, err := scenario.Discover("../../scenarios")
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range exam.All() {
		if e.Format != exam.FormatHandsOn {
			continue
		}
		length := time.Duration(e.Minutes) * time.Minute
		candidates := Candidates(e, specs)
		items, _ := DrawWithOptions(e, candidates, length, rand.New(rand.NewSource(1)), DrawOptions{Short: true})
		if len(items) < 3 {
			t.Errorf("%s (--short): drew only %d scenarios", e.ID, len(items))
		}
		var sum time.Duration
		for _, it := range items {
			sum += time.Duration(it.Limit)
		}
		if limit := time.Duration(float64(length) * WorkShare); sum > limit {
			t.Errorf("%s (--short): playlist takes %s, more than %s", e.ID, sum, limit)
		}
	}
}

func TestSittingStartupCreditAndRemaining(t *testing.T) {
	start := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	deadline := start.Add(60 * time.Minute)
	s := &Sitting{
		Exam:     "cka",
		Started:  start,
		Deadline: deadline,
		Items: []Item{
			{Scenario: "k8s/a", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "k8s/b", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		},
	}

	if !s.Contains("k8s/a") || s.Contains("k8s/z") {
		t.Fatalf("Contains returned unexpected results")
	}
	if s.EndsAt() != deadline || s.End() != deadline {
		t.Fatalf("without credit: EndsAt=%v End=%v, want %v", s.EndsAt(), s.End(), deadline)
	}
	if got := s.Remaining(start.Add(10 * time.Minute)); got != 50*time.Minute {
		t.Fatalf("Remaining = %s, want 50m", got)
	}

	// Non-positive credits are ignored.
	s.CreditStartup(0)
	s.CreditStartup(-5 * time.Second)
	if s.StartupCredit != 0 {
		t.Fatalf("StartupCredit = %s after non-positive credits, want 0", time.Duration(s.StartupCredit))
	}

	// Accumulate startup credit across two scenarios.
	s.CreditStartup(45 * time.Second)
	s.CreditStartup(90 * time.Second)
	wantCredit := 2*time.Minute + 15*time.Second
	if time.Duration(s.StartupCredit) != wantCredit {
		t.Fatalf("StartupCredit = %s, want %s", time.Duration(s.StartupCredit), wantCredit)
	}
	wantEndsAt := deadline.Add(wantCredit)
	if s.EndsAt() != wantEndsAt || s.End() != wantEndsAt {
		t.Fatalf("with credit: EndsAt=%v End=%v, want %v", s.EndsAt(), s.End(), wantEndsAt)
	}
	// After original deadline, still running because of startup credit.
	checkTime := deadline.Add(time.Minute)
	if !s.Running(checkTime) {
		t.Fatalf("expected sitting to still be running at %v with startup credit", checkTime)
	}
	if got := s.Remaining(checkTime); got != time.Minute+15*time.Second {
		t.Fatalf("Remaining = %s, want 1m15s", got)
	}
	if got := s.Remaining(wantEndsAt.Add(time.Second)); got != 0 {
		t.Fatalf("Remaining after end = %s, want 0", got)
	}

	// Grade accepts a pass that lands inside the startup-credited window,
	// and rejects one after the effective deadline.
	records := []session.Record{
		{At: start.Add(50 * time.Minute), Event: "start", SessionID: "a-1", ScenarioID: "k8s/a"},
		{At: deadline.Add(time.Minute), Event: "check", SessionID: "a-1", ScenarioID: "k8s/a", Passed: yes()},
		{At: start.Add(55 * time.Minute), Event: "start", SessionID: "b-1", ScenarioID: "k8s/b"},
		{At: wantEndsAt.Add(time.Second), Event: "check", SessionID: "b-1", ScenarioID: "k8s/b", Passed: yes()},
	}
	res := s.Grade(records)
	if !res.Outcomes[0].Passed || res.Outcomes[1].Passed {
		t.Fatalf("Grade outcomes = %+v, want k8s/a passed and k8s/b not passed", res.Outcomes)
	}

	// Early manual close still overrides effective deadline.
	closed := start.Add(30 * time.Minute)
	s.Ended = &closed
	if s.End() != closed || s.Running(start.Add(31*time.Minute)) {
		t.Fatalf("manual close should cap End() even with StartupCredit")
	}
}

func TestStartupCreditJSONCompatibility(t *testing.T) {
	root := t.TempDir()
	// Legacy mock.json without startup_credit field loads cleanly.
	legacy := `{
  "exam": "cka",
  "seed": 1,
  "started": "2026-12-01T09:00:00Z",
  "deadline": "2026-12-01T11:00:00Z",
  "items": [{"scenario": "k8s/a", "domain": "storage", "limit": "10m0s"}]
}`
	if err := os.WriteFile(filepath.Join(root, "mock.json"), []byte(legacy), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, err := Load(root)
	if err != nil {
		t.Fatalf("Load legacy mock.json: %v", err)
	}
	if loaded.StartupCredit != 0 || loaded.EndsAt() != loaded.Deadline {
		t.Fatalf("legacy sitting got StartupCredit=%v EndsAt=%v", loaded.StartupCredit, loaded.EndsAt())
	}

	// Saving with zero StartupCredit omits the field.
	if err := Save(root, loaded); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(root, "mock.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "startup_credit") {
		t.Fatalf("expected startup_credit to be omitted when zero, got:\n%s", raw)
	}

	// Saving with non-zero StartupCredit round-trips cleanly.
	loaded.CreditStartup(2*time.Minute + 15*time.Second)
	if err := Save(root, loaded); err != nil {
		t.Fatal(err)
	}
	reloaded, err := Load(root)
	if err != nil {
		t.Fatal(err)
	}
	if time.Duration(reloaded.StartupCredit) != 2*time.Minute+15*time.Second {
		t.Fatalf("reloaded StartupCredit = %s, want 2m15s", time.Duration(reloaded.StartupCredit))
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatal(err)
	}
}

func TestResultNextUnpassed(t *testing.T) {
	res := Result{
		Outcomes: []Outcome{
			{Item: Item{Scenario: "k8s/1"}, Passed: true},
			{Item: Item{Scenario: "k8s/2"}, Passed: false, Hinted: true, Tried: true},
			{Item: Item{Scenario: "k8s/3"}, Passed: false},
		},
	}
	next := res.NextUnpassed()
	if next == nil || next.Scenario != "k8s/2" {
		t.Fatalf("NextUnpassed = %v, want k8s/2", next)
	}
	res.Outcomes[1].Passed = true
	res.Outcomes[2].Passed = true
	if got := res.NextUnpassed(); got != nil {
		t.Fatalf("NextUnpassed when all passed = %v, want nil", got)
	}
}

func TestSittingWarmFieldsOmitEmptyAndRoundTrip(t *testing.T) {
	root := t.TempDir()
	start := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)

	// Non-warm sitting omits all warm fields in JSON.
	plain := &Sitting{
		Exam:     "cka",
		Seed:     1,
		Started:  start,
		Deadline: start.Add(time.Hour),
		Items:    []Item{{Scenario: "k8s/storage/pvc", Domain: "storage", Limit: session.Duration(10 * time.Minute)}},
	}
	if err := Save(root, plain); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(root, "mock.json"))
	if err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{`"warm"`, `"warm_cluster"`, `"warm_kubeconfig"`} {
		if strings.Contains(string(raw), field) {
			t.Fatalf("expected %s to be omitted for non-warm sitting, got:\n%s", field, raw)
		}
	}
	if plain.HasWarmCluster() {
		t.Fatal("HasWarmCluster() = true on non-warm sitting")
	}

	// Warm sitting round-trips Warm, WarmCluster, and WarmKubeconfig cleanly.
	clusterName, err := NewWarmClusterName()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(clusterName, "sev-mock-") || len(clusterName) != len("sev-mock-")+8 {
		t.Fatalf("unexpected warm cluster name %q", clusterName)
	}
	otherName, err := NewWarmClusterName()
	if err != nil {
		t.Fatal(err)
	}
	if otherName == clusterName {
		t.Fatalf("expected distinct warm cluster names, got %q twice", clusterName)
	}
	kubeconfig := WarmKubeconfigPath(root, clusterName)
	if !strings.HasPrefix(kubeconfig, filepath.Join(root, "warm", clusterName)) {
		t.Fatalf("WarmKubeconfigPath = %q, want under %s/warm/%s", kubeconfig, root, clusterName)
	}

	warmSitting := &Sitting{
		Exam:           "cka",
		Seed:           2,
		Started:        start,
		Deadline:       start.Add(time.Hour),
		Items:          plain.Items,
		Warm:           true,
		WarmCluster:    clusterName,
		WarmKubeconfig: kubeconfig,
	}
	if !warmSitting.HasWarmCluster() {
		t.Fatal("HasWarmCluster() = false when cluster and kubeconfig are set")
	}
	if err := Save(root, warmSitting); err != nil {
		t.Fatal(err)
	}
	loaded, err := Load(root)
	if err != nil {
		t.Fatal(err)
	}
	if !loaded.Warm || loaded.WarmCluster != clusterName || loaded.WarmKubeconfig != kubeconfig {
		t.Fatalf("reloaded warm sitting = %+v, want Warm=true cluster=%s kubeconfig=%s", loaded, clusterName, kubeconfig)
	}

	// ClearWarmCluster clears handles while keeping Warm=true.
	loaded.ClearWarmCluster()
	if loaded.HasWarmCluster() || !loaded.Warm || loaded.WarmCluster != "" || loaded.WarmKubeconfig != "" {
		t.Fatalf("after ClearWarmCluster: %+v", loaded)
	}
}
