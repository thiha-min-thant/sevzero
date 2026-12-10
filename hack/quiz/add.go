// Package quizadd inserts new multiple-choice questions into a sevzero quiz bank,
// each at the end of its domain's section.
package quizadd

import (
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

// Question represents a single multiple-choice question in quizzes/<exam>.yaml.
type Question struct {
	ID          string   `yaml:"id"`
	Domain      string   `yaml:"domain"`
	Question    string   `yaml:"question"`
	Options     []string `yaml:"options"`
	Answer      int      `yaml:"answer"`
	Explanation string   `yaml:"explanation"`
	Reference   string   `yaml:"reference"`
}

// Section maps a domain slug to the section comment that follows it in the file.
// An empty Following string marks the last section in the file.
type Section struct {
	Domain    string
	Following string
}

// Summary holds the post-insert counts for a quiz bank.
type Summary struct {
	Path            string
	Total           int
	PerDomain       map[string]int
	AnswerPositions map[int]int
}

var (
	numRe        = regexp.MustCompile(`^[-+]?[0-9.]+$`)
	existingIDRe = regexp.MustCompile(`(?m)^  - id: (\S+)$`)
)

// Scalar formats a YAML scalar string, quoting values that YAML parsers would misread.
func Scalar(text string) string {
	text = strings.TrimSpace(text)
	if text == "" {
		return `""`
	}
	lower := strings.ToLower(text)
	risky := strings.Contains(text, ": ") ||
		strings.Contains(text, " #") ||
		strings.ContainsRune("'\"`!&*?|>%@-[]{},#", rune(text[0])) ||
		strings.HasSuffix(text, ":") ||
		lower == "yes" || lower == "no" || lower == "true" || lower == "false" || lower == "null" || lower == "~" ||
		numRe.MatchString(text)
	if risky {
		escaped := strings.ReplaceAll(text, `\`, `\\`)
		escaped = strings.ReplaceAll(escaped, `"`, `\"`)
		return `"` + escaped + `"`
	}
	return text
}

// Render formats a single Question as a YAML list entry matching quizzes/<exam>.yaml.
func Render(q Question) (string, error) {
	if len(q.Options) != 4 || q.Answer < 1 || q.Answer > 4 {
		return "", fmt.Errorf("question %q: must have 4 options and answer in 1..4 (got %d options, answer %d)",
			q.ID, len(q.Options), q.Answer)
	}
	lines := make([]string, 0, 11)
	lines = append(lines,
		fmt.Sprintf("  - id: %s", q.ID),
		fmt.Sprintf("    domain: %s", q.Domain),
		fmt.Sprintf("    question: %s", Scalar(q.Question)),
		"    options:",
	)
	for _, opt := range q.Options {
		lines = append(lines, fmt.Sprintf("      - %s", Scalar(opt)))
	}
	lines = append(lines,
		fmt.Sprintf("    answer: %d", q.Answer),
		fmt.Sprintf("    explanation: %s", Scalar(q.Explanation)),
		fmt.Sprintf("    reference: %s", q.Reference),
	)
	return strings.Join(lines, "\n") + "\n", nil
}

// Balance puts the right option of the n-th question in position (start + n) mod 4.
// The quiz shuffles the options when it asks, so the order in the file is only
// bookkeeping; this keeps the bank from leaning on one position.
func Balance(questions []Question, start int) {
	for n := range questions {
		q := &questions[n]
		if len(q.Options) != 4 || q.Answer < 1 || q.Answer > 4 {
			continue
		}
		want := ((start+n)%4 + 4) % 4
		have := q.Answer - 1
		opts := slices.Clone(q.Options)
		opts[want], opts[have] = opts[have], opts[want]
		q.Options = opts
		q.Answer = want + 1
	}
}

type bankFile struct {
	Questions []Question `yaml:"questions"`
}

// Insert appends new questions into the YAML quiz bank at path, placing each
// question at the end of its domain's section, skipping IDs already present,
// and re-parsing the file to verify valid YAML and unique IDs.
func Insert(path string, sections []Section, questions []Question) (Summary, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return Summary{}, fmt.Errorf("read %s: %w", path, err)
	}
	text := string(raw)

	have := make(map[string]bool)
	for _, m := range existingIDRe.FindAllStringSubmatch(text, -1) {
		have[m[1]] = true
	}

	pending := make([]Question, 0, len(questions))
	for _, q := range questions {
		if !have[q.ID] {
			pending = append(pending, q)
		}
	}
	Balance(pending, 0)

	for _, sec := range sections {
		var block strings.Builder
		for _, q := range pending {
			if q.Domain != sec.Domain {
				continue
			}
			rendered, err := Render(q)
			if err != nil {
				return Summary{}, err
			}
			block.WriteString(rendered)
		}
		if block.Len() == 0 {
			continue
		}
		if sec.Following == "" {
			text = strings.TrimRight(text, "\n") + "\n" + block.String()
		} else {
			idx := strings.Index(text, sec.Following)
			if idx < 0 {
				return Summary{}, fmt.Errorf("section marker %q not found in %s", sec.Following, path)
			}
			text = text[:idx] + block.String() + text[idx:]
		}
	}

	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		return Summary{}, fmt.Errorf("write %s: %w", path, err)
	}

	var parsed bankFile
	if err := yaml.Unmarshal([]byte(text), &parsed); err != nil {
		return Summary{}, fmt.Errorf("validate yaml %s: %w", path, err)
	}

	seen := make(map[string]bool, len(parsed.Questions))
	per := make(map[string]int)
	pos := make(map[int]int)
	for _, q := range parsed.Questions {
		if seen[q.ID] {
			return Summary{}, fmt.Errorf("duplicate question id %q in %s", q.ID, path)
		}
		seen[q.ID] = true
		per[q.Domain]++
		pos[q.Answer]++
	}

	return Summary{
		Path:            path,
		Total:           len(parsed.Questions),
		PerDomain:       per,
		AnswerPositions: pos,
	}, nil
}
