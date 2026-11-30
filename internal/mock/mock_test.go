package mock

import (
	"fmt"
	"math/rand"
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
