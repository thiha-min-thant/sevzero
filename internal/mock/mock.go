// Package mock draws a timed sitting for one exam and grades it: a playlist
// of scenarios for a hands-on exam, a paper of questions for a
// multiple-choice one, both in the proportions of the curriculum and under
// one clock.
//
// A sitting rehearses the pace of an exam on this repository's material. Its
// score says how the sitting went; it is not a prediction of an exam result.
package mock

import (
	cryptorand "crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// WorkShare is the part of a hands-on sitting that the playlist's time
// limits may add up to. The rest is for environments starting: a kind
// cluster takes about a minute, and the exam has no such wait.
const WorkShare = 0.9

// ShortLimit is the maximum scenario time limit preferred when DrawOptions.Short
// is set.
const ShortLimit = 15 * time.Minute

// DrawOptions controls how a hands-on sitting playlist is drawn.
type DrawOptions struct {
	// Short prefers scenarios with Limit <= ShortLimit, falling back to longer
	// scenarios in a domain only when no short candidate in that domain fits.
	Short bool
}

// Item is one scenario of a hands-on sitting.
type Item struct {
	Scenario string           `json:"scenario"`
	Domain   string           `json:"domain"` // the curriculum domain it was drawn for
	Limit    session.Duration `json:"limit"`  // the scenario's own time limit: its weight in the score
}

// Sitting is one timed mock exam on scenarios. It is kept in one file under
// the home directory; there is one sitting at a time.
type Sitting struct {
	Exam     string     `json:"exam"`
	Seed     int64      `json:"seed"`
	Started  time.Time  `json:"started"`
	Deadline time.Time  `json:"deadline"`
	Ended    *time.Time `json:"ended,omitempty"` // closed by hand before the deadline
	Items    []Item     `json:"items"`
	// Without lists the domains that have no scenario here. The sitting
	// cannot rehearse them, and its time went to the other domains.
	Without []string `json:"without,omitempty"`
	// StartupCredit is the total wall-clock time spent provisioning
	// environments (cluster creation and setup.sh) for scenarios in this
	// sitting. It extends the effective deadline so startup wait does not
	// consume solving time.
	StartupCredit session.Duration `json:"startup_credit,omitempty"`
	// Warm enables shared warm-cluster reuse for compatible Kubernetes
	// scenarios during this sitting.
	Warm bool `json:"warm,omitempty"`
	// WarmCluster is the kind cluster name provisioned for this warm sitting
	// (e.g. "sev-mock-<shortid>"), empty until created or after teardown.
	WarmCluster string `json:"warm_cluster,omitempty"`
	// WarmKubeconfig is the private kubeconfig path for WarmCluster under
	// the sevzero home directory. ~/.kube/config is never touched.
	WarmKubeconfig string `json:"warm_kubeconfig,omitempty"`
}

// EndsAt returns the effective deadline of the sitting: Deadline plus any
// credited environment startup time.
func (s *Sitting) EndsAt() time.Time {
	return s.Deadline.Add(time.Duration(s.StartupCredit))
}

// End is when the sitting stops counting: the moment it was closed, or its
// effective deadline.
func (s *Sitting) End() time.Time {
	effective := s.EndsAt()
	if s.Ended != nil && s.Ended.Before(effective) {
		return *s.Ended
	}
	return effective
}

// Running reports whether work done at now still counts.
func (s *Sitting) Running(now time.Time) bool {
	return now.Before(s.End())
}

// Remaining returns how much time is left before the sitting ends, or zero
// once it is over.
func (s *Sitting) Remaining(now time.Time) time.Duration {
	left := s.End().Sub(now)
	if left < 0 {
		return 0
	}
	return left
}

// Contains reports whether scenarioID is in the sitting's playlist.
func (s *Sitting) Contains(scenarioID string) bool {
	for _, it := range s.Items {
		if it.Scenario == scenarioID {
			return true
		}
	}
	return false
}

// CreditStartup adds environment provisioning time to StartupCredit so cluster
// startup does not eat into solving time. Non-positive durations are ignored.
func (s *Sitting) CreditStartup(d time.Duration) {
	if d <= 0 {
		return
	}
	s.StartupCredit = session.Duration(time.Duration(s.StartupCredit) + d)
}

// HasWarmCluster reports whether this sitting currently has a provisioned
// warm cluster recorded on file.
func (s *Sitting) HasWarmCluster() bool {
	return s.WarmCluster != "" && s.WarmKubeconfig != ""
}

// ClearWarmCluster removes the warm cluster handles after teardown while
// preserving Warm so sitting history still records that warm mode was used.
func (s *Sitting) ClearWarmCluster() {
	s.WarmCluster = ""
	s.WarmKubeconfig = ""
}

// NewWarmClusterName returns a fresh kind cluster name for a warm mock sitting,
// shaped like "sev-mock-<8 lowercase hex chars>".
func NewWarmClusterName() (string, error) {
	b := make([]byte, 4)
	if _, err := cryptorand.Read(b); err != nil {
		return "", fmt.Errorf("generate warm cluster id: %w", err)
	}
	return "sev-mock-" + hex.EncodeToString(b), nil
}

// WarmKubeconfigPath returns the private kubeconfig path for a warm mock
// cluster under the sevzero home directory. It never touches ~/.kube/config.
func WarmKubeconfigPath(root, clusterName string) string {
	return filepath.Join(root, "warm", clusterName, "kubeconfig")
}

// Candidate is a scenario that can be drawn for an exam.
type Candidate struct {
	ID      string
	Domains []string // the exam's domains it is filed under
	Limit   time.Duration
}

// Candidates lists the scenarios tagged for the exam.
func Candidates(e *exam.Exam, specs []*scenario.Spec) []Candidate {
	var out []Candidate
	for _, s := range specs {
		if domains := s.PracticeFor(e.ID); len(domains) > 0 {
			out = append(out, Candidate{ID: s.ID, Domains: domains, Limit: s.Duration()})
		}
	}
	return out
}

// Draw fills a sitting of the given length with scenarios. Each domain that
// has scenarios gets a share of the working time in proportion to its
// weight; the next scenario always goes to the domain that is furthest
// behind its share, until none of the remaining scenarios fits. A scenario
// filed under several domains is drawn once. The second result lists the
// domains with no scenario at all.
func Draw(e *exam.Exam, candidates []Candidate, length time.Duration, rng *rand.Rand) ([]Item, []string) {
	return DrawWithOptions(e, candidates, length, rng, DrawOptions{})
}

// DrawWithOptions behaves like Draw with extra selection options such as
// preferring shorter scenarios.
func DrawWithOptions(e *exam.Exam, candidates []Candidate, length time.Duration, rng *rand.Rand, opts DrawOptions) ([]Item, []string) {
	pools := make([][]Candidate, len(e.Domains))
	weight := 0
	var without []string
	for i := range e.Domains {
		for _, c := range candidates {
			for _, slug := range c.Domains {
				if slug == e.Domains[i].Slug {
					pools[i] = append(pools[i], c)
				}
			}
		}
		if len(pools[i]) == 0 {
			without = append(without, e.Domains[i].Slug)
			continue
		}
		weight += e.Domains[i].Weight
		pool := pools[i]
		if opts.Short {
			var short, long []Candidate
			for _, c := range pool {
				if c.Limit > 0 && c.Limit <= ShortLimit {
					short = append(short, c)
				} else {
					long = append(long, c)
				}
			}
			sort.Slice(short, func(a, b int) bool { return short[a].ID < short[b].ID })
			rng.Shuffle(len(short), func(a, b int) { short[a], short[b] = short[b], short[a] })
			sort.Slice(long, func(a, b int) bool { return long[a].ID < long[b].ID })
			rng.Shuffle(len(long), func(a, b int) { long[a], long[b] = long[b], long[a] })
			pools[i] = append(short, long...)
		} else {
			sort.Slice(pool, func(a, b int) bool { return pool[a].ID < pool[b].ID })
			rng.Shuffle(len(pool), func(a, b int) { pool[a], pool[b] = pool[b], pool[a] })
		}
	}
	if weight == 0 {
		return nil, without
	}

	budget := time.Duration(float64(length) * WorkShare)
	remaining := budget
	used := make([]time.Duration, len(e.Domains))
	picked := map[string]bool{}
	var items []Item
	for {
		// Domains in the order of how far each is behind its share.
		order := make([]int, 0, len(e.Domains))
		for i := range e.Domains {
			if len(pools[i]) > 0 {
				order = append(order, i)
			}
		}
		behind := func(i int) time.Duration {
			return time.Duration(float64(budget)*float64(e.Domains[i].Weight)/float64(weight)) - used[i]
		}
		sort.SliceStable(order, func(a, b int) bool { return behind(order[a]) > behind(order[b]) })

		drawn := false
		for _, i := range order {
			for _, c := range pools[i] {
				if picked[c.ID] || c.Limit <= 0 || c.Limit > remaining {
					continue
				}
				picked[c.ID] = true
				used[i] += c.Limit
				remaining -= c.Limit
				items = append(items, Item{Scenario: c.ID, Domain: e.Domains[i].Slug, Limit: session.Duration(c.Limit)})
				drawn = true
				break
			}
			if drawn {
				break
			}
		}
		if !drawn {
			return items, without
		}
	}
}

// Paper draws n questions in the proportions of the curriculum: each domain
// gets its weight's share of the seats, the seats lost to rounding go to the
// largest remainders, and where a domain's bank is smaller than its share
// the seats go to the other domains. The paper is shuffled; it is shorter
// than n only when the whole bank is.
func Paper(e *exam.Exam, bank *quiz.Bank, n int, rng *rand.Rand) []*quiz.Question {
	pools := make([][]*quiz.Question, len(e.Domains))
	total := 0
	for i := range e.Domains {
		for j := range bank.Questions {
			if bank.Questions[j].Domain == e.Domains[i].Slug {
				pools[i] = append(pools[i], &bank.Questions[j])
			}
		}
		pool := pools[i]
		rng.Shuffle(len(pool), func(a, b int) { pool[a], pool[b] = pool[b], pool[a] })
		total += len(pool)
	}
	if n <= 0 || n > total {
		n = total
	}

	seats := make([]int, len(e.Domains))
	type rest struct {
		domain    int
		remainder int
	}
	rests := make([]rest, 0, len(e.Domains))
	given := 0
	for i := range e.Domains {
		seats[i] = n * e.Domains[i].Weight / 100
		rests = append(rests, rest{i, n * e.Domains[i].Weight % 100})
		given += seats[i]
	}
	sort.SliceStable(rests, func(a, b int) bool { return rests[a].remainder > rests[b].remainder })
	for k := 0; given < n; k++ {
		seats[rests[k%len(rests)].domain]++
		given++
	}
	// A domain cannot seat more questions than it has; hand the surplus to
	// the domains that still have some, heaviest first.
	surplus := 0
	for i := range seats {
		if seats[i] > len(pools[i]) {
			surplus += seats[i] - len(pools[i])
			seats[i] = len(pools[i])
		}
	}
	byWeight := make([]int, len(e.Domains))
	for i := range byWeight {
		byWeight[i] = i
	}
	sort.SliceStable(byWeight, func(a, b int) bool { return e.Domains[byWeight[a]].Weight > e.Domains[byWeight[b]].Weight })
	for surplus > 0 {
		moved := false
		for _, i := range byWeight {
			if surplus > 0 && seats[i] < len(pools[i]) {
				seats[i]++
				surplus--
				moved = true
			}
		}
		if !moved {
			break
		}
	}

	var paper []*quiz.Question
	for i := range pools {
		paper = append(paper, pools[i][:seats[i]]...)
	}
	rng.Shuffle(len(paper), func(a, b int) { paper[a], paper[b] = paper[b], paper[a] })
	return paper
}

// Outcome is what the run history says about one item of a sitting.
type Outcome struct {
	Item   Item
	Passed bool // a check passed inside the sitting, in a session started inside it, with no hint before
	Tried  bool // a check ran inside the sitting
	Hinted bool // a hint was taken in a session of the sitting
}

// Result is a graded sitting.
type Result struct {
	Outcomes []Outcome
	// Score is the share of the playlist, by time limit, whose scenario
	// passed, in percent.
	Score float64
}

// Passed counts the items that passed.
func (r *Result) Passed() int {
	n := 0
	for _, o := range r.Outcomes {
		if o.Passed {
			n++
		}
	}
	return n
}

// NextUnpassed returns the first item in playlist order that has not passed
// yet, or nil when every item has passed.
func (r *Result) NextUnpassed() *Item {
	for i := range r.Outcomes {
		if !r.Outcomes[i].Passed {
			return &r.Outcomes[i].Item
		}
	}
	return nil
}

// Grade reads the run history. An item passes when a check of its scenario
// passed before the sitting ended, in a session that was started after the
// sitting began and in which no hint had been taken by then. A session from
// before the sitting does not count: its work may have been done already.
// The scenario's own time limit is not applied; like the exam, a sitting has
// one clock.
func (s *Sitting) Grade(records []session.Record) Result {
	end := s.End()
	inside := map[string]bool{} // sessions started inside the sitting
	hinted := map[string]bool{}
	type state struct{ passed, tried, hinted bool }
	states := map[string]*state{}
	for _, it := range s.Items {
		states[it.Scenario] = &state{}
	}
	for _, r := range records {
		st, mine := states[r.ScenarioID]
		if !mine || r.At.Before(s.Started) || r.At.After(end) {
			continue
		}
		switch r.Event {
		case "start":
			inside[r.SessionID] = true
		case "hint":
			if inside[r.SessionID] {
				hinted[r.SessionID] = true
				st.hinted = true
			}
		case "check":
			if !inside[r.SessionID] {
				continue
			}
			st.tried = true
			if r.Passed != nil && *r.Passed && !hinted[r.SessionID] {
				st.passed = true
			}
		}
	}
	var res Result
	var all, passed time.Duration
	for _, it := range s.Items {
		st := states[it.Scenario]
		res.Outcomes = append(res.Outcomes, Outcome{Item: it, Passed: st.passed, Tried: st.tried, Hinted: st.hinted})
		all += time.Duration(it.Limit)
		if st.passed {
			passed += time.Duration(it.Limit)
		}
	}
	if all > 0 {
		res.Score = 100 * float64(passed) / float64(all)
	}
	return res
}

func path(root string) string { return filepath.Join(root, "mock.json") }

// Load returns the sitting on file, or nil when there is none.
func Load(root string) (*Sitting, error) {
	data, err := os.ReadFile(path(root))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	var s Sitting
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, fmt.Errorf("mock.json: %w", err)
	}
	return &s, nil
}

// Save writes the sitting, replacing the one on file.
func Save(root string, s *Sitting) error {
	if err := os.MkdirAll(root, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(root, ".mock-*.json")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Chmod(tmpName, 0o600); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path(root)); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}
