package scorecard

import (
	"fmt"
	"sort"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

const shortScenarioLimit = 15 * time.Minute

// NextOptions filters which scenarios Recommend considers.
type NextOptions struct {
	// Short restricts hands-on picks to scenarios with time_limit <= 15m.
	Short bool
	// Level restricts hands-on picks to one difficulty (beginner, intermediate, advanced).
	Level string
}

// Recommendation is the single highest-impact practice item for an exam given
// the user's current scorecard.
type Recommendation struct {
	ExamID       string         `json:"exam"`
	ExamName     string         `json:"exam_name"`
	Format       string         `json:"format"`
	DomainSlug   string         `json:"domain"`
	DomainName   string         `json:"domain_name"`
	DomainWeight int            `json:"domain_weight"`
	DomainClean  int            `json:"domain_clean"`
	DomainTotal  int            `json:"domain_total"`
	ScenarioID   string         `json:"scenario_id,omitempty"`
	Title        string         `json:"title,omitempty"`
	Type         string         `json:"type,omitempty"`
	Level        string         `json:"level,omitempty"`
	TimeLimit    string         `json:"time_limit,omitempty"`
	State        string         `json:"state,omitempty"`
	Command      string         `json:"command"`
	Reason       string         `json:"reason"`
	Spec         *scenario.Spec `json:"-"`
}

type domainCandidate struct {
	domain *DomainScore
	clean  int
	total  int
	gap    float64
	items  []itemCandidate
}

type itemCandidate struct {
	item Item
	spec *scenario.Spec
}

// Recommend picks the single next practice item for card based on weighted
// readiness gap: domains with the largest weight * (1 - clean_share) come
// first. Within a hands-on domain, untried items precede tried items, which
// precede clean items, progressing beginner -> intermediate -> advanced.
func Recommend(card *Card, specs []*scenario.Spec, opts NextOptions) (Recommendation, bool) {
	if card == nil || card.Exam == nil {
		return Recommendation{}, false
	}

	if card.Exam.Format == exam.FormatMultipleChoice {
		return recommendQuizDomain(card)
	}

	byID := make(map[string]*scenario.Spec, len(specs))
	for _, s := range specs {
		byID[s.ID] = s
	}

	var domains []domainCandidate
	for i := range card.Domains {
		d := &card.Domains[i]
		if len(d.Items) == 0 {
			continue
		}
		var eligible []itemCandidate
		for _, it := range d.Items {
			if it.Kind != KindScenario {
				continue
			}
			sp, ok := byID[it.ID]
			if !ok {
				continue
			}
			if opts.Short && sp.Duration() > shortScenarioLimit {
				continue
			}
			if opts.Level != "" && sp.Level != opts.Level {
				continue
			}
			eligible = append(eligible, itemCandidate{item: it, spec: sp})
		}
		if len(eligible) == 0 {
			continue
		}
		clean := d.Count(Clean)
		total := len(d.Items)
		gap := float64(d.Domain.Weight) * (1.0 - float64(clean)/float64(total))
		domains = append(domains, domainCandidate{
			domain: d,
			clean:  clean,
			total:  total,
			gap:    gap,
			items:  eligible,
		})
	}
	if len(domains) == 0 {
		return Recommendation{}, false
	}

	sort.SliceStable(domains, func(i, j int) bool {
		if domains[i].gap != domains[j].gap {
			return domains[i].gap > domains[j].gap
		}
		return domains[i].domain.Domain.Weight > domains[j].domain.Domain.Weight
	})

	chosenDomain := domains[0]
	sort.SliceStable(chosenDomain.items, func(i, j int) bool {
		a, b := chosenDomain.items[i], chosenDomain.items[j]
		if a.item.State != b.item.State {
			return a.item.State < b.item.State // Untried (0) < Tried (1) < Clean (2)
		}
		la, lb := levelRank(a.spec.Level), levelRank(b.spec.Level)
		if la != lb {
			return la < lb
		}
		ga, gb := typeRank(a.spec.Type), typeRank(b.spec.Type)
		if ga != gb {
			return ga < gb
		}
		if a.spec.Duration() != b.spec.Duration() {
			return a.spec.Duration() < b.spec.Duration()
		}
		return a.spec.ID < b.spec.ID
	})

	pick := chosenDomain.items[0]
	reason := fmt.Sprintf("weakest domain: %s (%d%% weight, %d/%d clean)",
		chosenDomain.domain.Domain.Name, chosenDomain.domain.Domain.Weight, chosenDomain.clean, chosenDomain.total)
	if chosenDomain.clean == chosenDomain.total {
		reason = fmt.Sprintf("all domains clean; review %s (%d%% weight, %d/%d clean)",
			chosenDomain.domain.Domain.Name, chosenDomain.domain.Domain.Weight, chosenDomain.clean, chosenDomain.total)
	}

	return Recommendation{
		ExamID:       card.Exam.ID,
		ExamName:     card.Exam.Name,
		Format:       card.Exam.Format,
		DomainSlug:   chosenDomain.domain.Domain.Slug,
		DomainName:   chosenDomain.domain.Domain.Name,
		DomainWeight: chosenDomain.domain.Domain.Weight,
		DomainClean:  chosenDomain.clean,
		DomainTotal:  chosenDomain.total,
		ScenarioID:   pick.spec.ID,
		Title:        pick.spec.Title,
		Type:         pick.spec.Type,
		Level:        pick.spec.Level,
		TimeLimit:    pick.spec.TimeLimit,
		State:        pick.item.State.String(),
		Command:      "sev start " + pick.spec.ID,
		Reason:       reason,
		Spec:         pick.spec,
	}, true
}

func recommendQuizDomain(card *Card) (Recommendation, bool) {
	var best *DomainScore
	bestGap := -1.0
	for i := range card.Domains {
		d := &card.Domains[i]
		if len(d.Items) == 0 {
			continue
		}
		gap := float64(d.Domain.Weight) * (1.0 - float64(d.Count(Clean))/float64(len(d.Items)))
		if best == nil || gap > bestGap || (gap == bestGap && d.Domain.Weight > best.Domain.Weight) {
			best = d
			bestGap = gap
		}
	}
	if best == nil {
		return Recommendation{}, false
	}
	clean := best.Count(Clean)
	total := len(best.Items)
	reason := fmt.Sprintf("weakest domain: %s (%d%% weight, %d/%d clean)",
		best.Domain.Name, best.Domain.Weight, clean, total)
	if clean == total {
		reason = fmt.Sprintf("all domains clean; review %s (%d%% weight, %d/%d clean)",
			best.Domain.Name, best.Domain.Weight, clean, total)
	}
	return Recommendation{
		ExamID:       card.Exam.ID,
		ExamName:     card.Exam.Name,
		Format:       card.Exam.Format,
		DomainSlug:   best.Domain.Slug,
		DomainName:   best.Domain.Name,
		DomainWeight: best.Domain.Weight,
		DomainClean:  clean,
		DomainTotal:  total,
		Command:      fmt.Sprintf("sev quiz %s --domain %s", card.Exam.ID, best.Domain.Slug),
		Reason:       reason,
	}, true
}

func levelRank(level string) int {
	switch level {
	case "beginner":
		return 0
	case "intermediate":
		return 1
	case "advanced":
		return 2
	default:
		return 3
	}
}

func typeRank(typ string) int {
	switch typ {
	case scenario.TypeGuided:
		return 0
	case scenario.TypeFix:
		return 1
	case scenario.TypeTask:
		return 2
	default:
		return 3
	}
}
