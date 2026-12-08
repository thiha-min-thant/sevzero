// Package history computes study analytics from recorded runs and prepares
// shell transcripts for review.
package history

import (
	"sort"
	"strings"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/scorecard"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Kind identifies the source of a graded run entry.
type Kind string

const (
	KindScenario Kind = "scenario"
	KindQuiz     Kind = "quiz"
	KindMock     Kind = "mock"
)

// Entry is one graded run (scenario check, quiz answer, or mock sitting).
type Entry struct {
	At          time.Time        `json:"at"`
	Kind        Kind             `json:"kind"`
	SessionID   string           `json:"session_id"`
	ID          string           `json:"id"`
	Passed      bool             `json:"passed"`
	Clean       bool             `json:"clean"`
	Elapsed     session.Duration `json:"elapsed,omitempty"`
	TimeLimit   session.Duration `json:"time_limit,omitempty"`
	WithinLimit *bool            `json:"within_limit,omitempty"`
	HintsUsed   int              `json:"hints_used"`
	Exams       []string         `json:"exams,omitempty"`
	Detail      string           `json:"detail,omitempty"`
}

// WeakDomain describes a curriculum domain with incomplete clean coverage.
type WeakDomain struct {
	ExamID    string  `json:"exam"`
	Slug      string  `json:"domain"`
	Name      string  `json:"name"`
	Weight    int     `json:"weight"`
	Clean     int     `json:"clean"`
	Total     int     `json:"total"`
	Readiness float64 `json:"readiness"`
}

// Summary aggregates metrics over the matching run entries.
type Summary struct {
	TotalRuns      int              `json:"total_runs"`
	PassedRuns     int              `json:"passed_runs"`
	FailedRuns     int              `json:"failed_runs"`
	CleanRuns      int              `json:"clean_runs"`
	CleanPassRate  float64          `json:"clean_pass_rate"`
	AvgSolveTime   session.Duration `json:"avg_solve_time,omitempty"`
	SolvedCount    int              `json:"solved_count"`
	WeakestDomains []WeakDomain     `json:"weakest_domains,omitempty"`
}

// Filter narrows which run entries are included in a Report.
type Filter struct {
	ExamID     string
	FailedOnly bool
	Limit      int
}

// Report is the analytics payload produced for `sev history`.
type Report struct {
	Entries []Entry `json:"entries"`
	Summary Summary `json:"summary"`
}

const maxWeakDomains = 5

// Load reads runs and sessions from store and builds a Report.
func Load(store *session.Store, specs []*scenario.Spec, banks []*quiz.Bank, filter Filter) (*Report, error) {
	records, err := store.Records()
	if err != nil {
		return nil, err
	}
	sessions, err := store.List()
	if err != nil {
		return nil, err
	}
	return Build(records, sessions, specs, banks, filter), nil
}

// Build computes a history Report from already-loaded records, sessions,
// scenarios, and question banks.
func Build(records []session.Record, sessions []*session.Session, specs []*scenario.Spec, banks []*quiz.Bank, filter Filter) *Report {
	sessByID := make(map[string]*session.Session, len(sessions))
	for _, s := range sessions {
		sessByID[s.ID] = s
	}

	specByID := make(map[string]*scenario.Spec, len(specs))
	for _, s := range specs {
		specByID[s.ID] = s
	}

	bankByExam := make(map[string]*quiz.Bank, len(banks))
	quizDomain := make(map[string]string)
	for _, b := range banks {
		if b == nil {
			continue
		}
		bankByExam[b.Exam] = b
		for i := range b.Questions {
			q := &b.Questions[i]
			quizDomain[quiz.RecordID(b.Exam, q.ID)] = b.Exam + "/" + q.Domain
		}
	}

	hintsBySession := map[string]int{}
	hasHintEvent := map[string]bool{}
	var all []indexedEntry

	for i, r := range records {
		switch r.Event {
		case "hint":
			hintsBySession[r.SessionID]++
			hasHintEvent[r.SessionID] = true

		case "check":
			if strings.HasPrefix(r.ScenarioID, "quiz/") {
				continue
			}
			passed := r.Passed != nil && *r.Passed
			hints := hintsBySession[r.SessionID]
			sess := sessByID[r.SessionID]
			if !hasHintEvent[r.SessionID] && sess != nil && sess.HintsUsed > 0 {
				hints = sess.HintsUsed
			}
			var limit session.Duration
			if sess != nil && sess.TimeLimit > 0 {
				limit = sess.TimeLimit
			} else if spec := specByID[r.ScenarioID]; spec != nil && spec.Duration() > 0 {
				limit = session.Duration(spec.Duration())
			}
			clean := passed && r.WithinLimit != nil && *r.WithinLimit && hints == 0
			var exams []string
			if spec := specByID[r.ScenarioID]; spec != nil && len(spec.Exams) > 0 {
				exams = append([]string(nil), spec.Exams...)
			}
			all = append(all, indexedEntry{
				idx: i,
				entry: Entry{
					At:          r.At,
					Kind:        KindScenario,
					SessionID:   r.SessionID,
					ID:          r.ScenarioID,
					Passed:      passed,
					Clean:       clean,
					Elapsed:     r.Elapsed,
					TimeLimit:   limit,
					WithinLimit: r.WithinLimit,
					HintsUsed:   hints,
					Exams:       exams,
					Detail:      r.Detail,
				},
			})

		case "quiz":
			passed := r.Passed != nil && *r.Passed
			var exams []string
			if ref, ok := quizDomain[r.ScenarioID]; ok {
				exams = []string{ref}
			} else if examID := quizExamID(r.ScenarioID); examID != "" {
				exams = []string{examID}
			}
			all = append(all, indexedEntry{
				idx: i,
				entry: Entry{
					At:        r.At,
					Kind:      KindQuiz,
					SessionID: r.SessionID,
					ID:        r.ScenarioID,
					Passed:    passed,
					Clean:     passed,
					Exams:     exams,
					Detail:    r.Detail,
				},
			})

		case "mock":
			passed := r.Passed != nil && *r.Passed
			examID := strings.TrimPrefix(r.ScenarioID, "mock/")
			var limit session.Duration
			var exams []string
			if examID != "" && examID != r.ScenarioID {
				exams = []string{examID}
				if e, ok := exam.Lookup(examID); ok {
					limit = session.Duration(time.Duration(e.Minutes) * time.Minute)
				}
			}
			all = append(all, indexedEntry{
				idx: i,
				entry: Entry{
					At:        r.At,
					Kind:      KindMock,
					SessionID: r.SessionID,
					ID:        r.ScenarioID,
					Passed:    passed,
					Clean:     passed,
					Elapsed:   r.Elapsed,
					TimeLimit: limit,
					Exams:     exams,
					Detail:    r.Detail,
				},
			})
		}
	}

	examFilter := strings.ToLower(strings.TrimSpace(filter.ExamID))
	filtered := make([]indexedEntry, 0, len(all))
	for _, item := range all {
		if examFilter != "" && !matchesExam(item.entry, examFilter) {
			continue
		}
		if filter.FailedOnly && item.entry.Passed {
			continue
		}
		filtered = append(filtered, item)
	}

	summary := computeSummary(filtered)
	if examFilter != "" || len(all) > 0 {
		summary.WeakestDomains = computeWeakestDomains(examFilter, specs, bankByExam, records)
	}

	// Sort newest first; preserve reverse record order when timestamps tie.
	sort.Slice(filtered, func(i, j int) bool {
		if !filtered[i].entry.At.Equal(filtered[j].entry.At) {
			return filtered[i].entry.At.After(filtered[j].entry.At)
		}
		return filtered[i].idx > filtered[j].idx
	})

	limit := len(filtered)
	if filter.Limit > 0 && filter.Limit < limit {
		limit = filter.Limit
	}
	entries := make([]Entry, limit)
	for i := 0; i < limit; i++ {
		entries[i] = filtered[i].entry
	}

	return &Report{
		Entries: entries,
		Summary: summary,
	}
}

func quizExamID(scenarioID string) string {
	rest, ok := strings.CutPrefix(scenarioID, "quiz/")
	if !ok {
		return ""
	}
	if i := strings.IndexByte(rest, '/'); i > 0 {
		return rest[:i]
	}
	return ""
}

func matchesExam(e Entry, examID string) bool {
	switch e.Kind {
	case KindQuiz:
		return strings.HasPrefix(e.ID, "quiz/"+examID+"/")
	case KindMock:
		return e.ID == "mock/"+examID
	default:
		prefix := examID + "/"
		for _, ref := range e.Exams {
			if ref == examID || strings.HasPrefix(ref, prefix) {
				return true
			}
		}
		return false
	}
}

type indexedEntry struct {
	idx   int
	entry Entry
}

func computeSummary(items []indexedEntry) Summary {
	var s Summary
	var totalSolve time.Duration
	for _, it := range items {
		e := it.entry
		s.TotalRuns++
		if e.Passed {
			s.PassedRuns++
			if e.Elapsed > 0 {
				totalSolve += time.Duration(e.Elapsed)
				s.SolvedCount++
			}
		} else {
			s.FailedRuns++
		}
		if e.Clean {
			s.CleanRuns++
		}
	}
	if s.TotalRuns > 0 {
		s.CleanPassRate = 100 * float64(s.CleanRuns) / float64(s.TotalRuns)
	}
	if s.SolvedCount > 0 {
		s.AvgSolveTime = session.Duration(totalSolve / time.Duration(s.SolvedCount))
	}
	return s
}

func computeWeakestDomains(examFilter string, specs []*scenario.Spec, bankByExam map[string]*quiz.Bank, records []session.Record) []WeakDomain {
	var targets []*exam.Exam
	if examFilter != "" {
		e, ok := exam.Lookup(examFilter)
		if !ok {
			return nil
		}
		targets = []*exam.Exam{e}
	} else {
		targets = exam.All()
	}

	var weak []WeakDomain
	for _, e := range targets {
		card := scorecard.Build(e, specs, bankByExam[e.ID], records)
		if examFilter == "" && !hasAttemptedItems(card) {
			continue
		}
		for i := range card.Domains {
			d := &card.Domains[i]
			total := len(d.Items)
			if total == 0 {
				continue
			}
			clean := d.Count(scorecard.Clean)
			if clean == total {
				continue
			}
			weak = append(weak, WeakDomain{
				ExamID:    e.ID,
				Slug:      d.Domain.Slug,
				Name:      d.Domain.Name,
				Weight:    d.Domain.Weight,
				Clean:     clean,
				Total:     total,
				Readiness: 100 * float64(clean) / float64(total),
			})
		}
	}

	sort.Slice(weak, func(i, j int) bool {
		if weak[i].Readiness != weak[j].Readiness {
			return weak[i].Readiness < weak[j].Readiness
		}
		if weak[i].Weight != weak[j].Weight {
			return weak[i].Weight > weak[j].Weight
		}
		if weak[i].ExamID != weak[j].ExamID {
			return weak[i].ExamID < weak[j].ExamID
		}
		return weak[i].Slug < weak[j].Slug
	})

	if len(weak) > maxWeakDomains {
		weak = weak[:maxWeakDomains]
	}
	return weak
}

func hasAttemptedItems(card *scorecard.Card) bool {
	for i := range card.Domains {
		for _, it := range card.Domains[i].Items {
			if it.State != scorecard.Untried {
				return true
			}
		}
	}
	return false
}
