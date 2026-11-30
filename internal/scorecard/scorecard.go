// Package scorecard turns the run history into a readiness figure for one
// exam: how much of the curriculum has practice material at all, and how
// much of that material the trainee has done cleanly.
package scorecard

import (
	"sort"
	"strings"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// State of one practice item.
type State int

const (
	// Untried: no check and no answer on record.
	Untried State = iota
	// Tried: attempted, but not cleanly.
	Tried
	// Clean: for a scenario, at least one session whose check passed inside
	// the time limit with no hint taken; for a question, the latest answer
	// was right.
	Clean
)

func (s State) String() string {
	switch s {
	case Clean:
		return "clean"
	case Tried:
		return "tried"
	default:
		return "untried"
	}
}

// Kinds of item.
const (
	KindScenario = "scenario"
	KindQuestion = "question"
)

// Item is one scenario or question counted towards a domain.
type Item struct {
	Kind  string
	ID    string
	State State
}

// DomainScore is one row of the card.
type DomainScore struct {
	Domain *exam.Domain
	Items  []Item
}

// Count returns how many items are in the given state.
func (d *DomainScore) Count(s State) int {
	n := 0
	for _, it := range d.Items {
		if it.State == s {
			n++
		}
	}
	return n
}

// DomainsWithMaterial counts the domains that have at least one item.
func (c *Card) DomainsWithMaterial() int {
	n := 0
	for i := range c.Domains {
		if len(c.Domains[i].Items) > 0 {
			n++
		}
	}
	return n
}

// Card is the scorecard of one exam.
type Card struct {
	Exam    *exam.Exam
	Domains []DomainScore
}

// Coverage is the share of the exam, in percent of curriculum weight, whose
// domain has at least one practice item. It is an upper bound, not a claim:
// a domain with one scenario counts in full although most of its
// competencies may have nothing yet (docs/exam-coverage.md keeps that list).
func (c *Card) Coverage() int {
	sum := 0
	for i := range c.Domains {
		if len(c.Domains[i].Items) > 0 {
			sum += c.Domains[i].Domain.Weight
		}
	}
	return sum
}

// Readiness is the weighted share of clean items, in percent: each domain
// contributes its weight times the fraction of its items done cleanly. A
// domain with no material contributes nothing, so readiness can never
// exceed coverage and 100 means every domain has material and all of it is
// clean.
func (c *Card) Readiness() float64 {
	total := 0.0
	for i := range c.Domains {
		d := &c.Domains[i]
		if len(d.Items) == 0 {
			continue
		}
		total += float64(d.Domain.Weight) * float64(d.Count(Clean)) / float64(len(d.Items))
	}
	return total
}

// Build computes the card. bank may be nil.
func Build(e *exam.Exam, specs []*scenario.Spec, bank *quiz.Bank, records []session.Record) *Card {
	scenarioState := scenarioStates(records)
	answerState := answerStates(e.ID, records)

	card := &Card{Exam: e}
	for i := range e.Domains {
		d := &e.Domains[i]
		row := DomainScore{Domain: d}
		for _, s := range specs {
			for _, slug := range s.PracticeFor(e.ID) {
				if slug == d.Slug {
					row.Items = append(row.Items, Item{Kind: KindScenario, ID: s.ID, State: scenarioState[s.ID]})
				}
			}
		}
		if bank != nil && bank.Exam == e.ID {
			for j := range bank.Questions {
				q := &bank.Questions[j]
				if q.Domain == d.Slug {
					row.Items = append(row.Items, Item{Kind: KindQuestion, ID: q.ID, State: answerState[q.ID]})
				}
			}
		}
		sort.SliceStable(row.Items, func(a, b int) bool {
			if row.Items[a].Kind != row.Items[b].Kind {
				return row.Items[a].Kind == KindScenario
			}
			return row.Items[a].ID < row.Items[b].ID
		})
		card.Domains = append(card.Domains, row)
	}
	return card
}

// scenarioStates reads check and hint events. A session is clean when one of
// its checks passed inside the limit and no hint was recorded in that
// session before the pass.
func scenarioStates(records []session.Record) map[string]State {
	states := map[string]State{}
	hinted := map[string]bool{}
	for _, r := range records {
		switch r.Event {
		case "hint":
			hinted[r.SessionID] = true
		case "check":
			if strings.HasPrefix(r.ScenarioID, "quiz/") {
				continue
			}
			clean := r.Passed != nil && *r.Passed && r.WithinLimit != nil && *r.WithinLimit && !hinted[r.SessionID]
			switch {
			case clean:
				states[r.ScenarioID] = Clean
			case states[r.ScenarioID] != Clean:
				states[r.ScenarioID] = Tried
			}
		}
	}
	return states
}

// answerStates reads quiz events; the latest answer to a question decides.
func answerStates(examID string, records []session.Record) map[string]State {
	states := map[string]State{}
	prefix := quiz.RecordID(examID, "")
	for _, r := range records {
		if r.Event != "quiz" || !strings.HasPrefix(r.ScenarioID, prefix) {
			continue
		}
		id := strings.TrimPrefix(r.ScenarioID, prefix)
		if r.Passed != nil && *r.Passed {
			states[id] = Clean
		} else {
			states[id] = Tried
		}
	}
	return states
}
