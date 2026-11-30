// Package quiz loads the multiple-choice question banks under quizzes/.
// KCNA and KCSA are multiple-choice exams, so a broken sandbox is the wrong
// instrument for them; a bank holds original questions, each with one right
// answer, the reason it is right and the page of the official documentation
// that says so.
package quiz

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"go.yaml.in/yaml/v3"

	"github.com/thiha-min-thant/sevzero/internal/exam"
)

// OptionCount is the number of choices every question offers.
const OptionCount = 4

var idPattern = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)

// Question is one multiple-choice question.
type Question struct {
	ID          string   `yaml:"id"`
	Domain      string   `yaml:"domain"`
	Question    string   `yaml:"question"`
	Options     []string `yaml:"options"`
	Answer      int      `yaml:"answer"` // 1-based index into Options
	Explanation string   `yaml:"explanation"`
	Reference   string   `yaml:"reference"`
}

// Correct returns the text of the right option.
func (q *Question) Correct() string { return q.Options[q.Answer-1] }

// Bank is one exam's question file.
type Bank struct {
	SpecVersion int        `yaml:"spec_version"`
	Exam        string     `yaml:"exam"`
	Questions   []Question `yaml:"questions"`

	// Path is where the bank was loaded from. Not part of the YAML.
	Path string `yaml:"-"`
}

// RecordID is the scenario_id a quiz answer is recorded under in
// runs.jsonl, so answers and scenario checks share one history.
func RecordID(examID, questionID string) string {
	return "quiz/" + examID + "/" + questionID
}

// PathFor is the file a bank for examID lives in under root.
func PathFor(root, examID string) string {
	return filepath.Join(root, examID+".yaml")
}

// LoadExam loads the bank for one exam. A missing file is not an error: the
// exam simply has no questions yet, and the returned bank is nil.
func LoadExam(root, examID string) (*Bank, error) {
	path := PathFor(root, examID)
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	return Load(path)
}

// Discover loads every bank under root, sorted by exam id.
func Discover(root string) ([]*Bank, error) {
	matches, _ := filepath.Glob(filepath.Join(root, "*.yaml"))
	sort.Strings(matches)
	var (
		banks  []*Bank
		broken []error
	)
	for _, m := range matches {
		b, err := Load(m)
		if err != nil {
			broken = append(broken, err)
			continue
		}
		banks = append(banks, b)
	}
	return banks, errors.Join(broken...)
}

// Load reads and validates one bank.
func Load(path string) (*Bank, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var b Bank
	dec := yaml.NewDecoder(f)
	dec.KnownFields(true)
	if err := dec.Decode(&b); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	b.Path = path
	if err := b.validate(); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &b, nil
}

func (b *Bank) validate() error {
	var problems []string
	add := func(format string, args ...any) {
		problems = append(problems, fmt.Sprintf(format, args...))
	}
	if b.SpecVersion != 1 {
		add("spec_version must be 1, got %d", b.SpecVersion)
	}
	e, ok := exam.Lookup(b.Exam)
	switch {
	case !ok || e.ID != b.Exam:
		add("exam %q is not one of %s", b.Exam, strings.Join(exam.IDs(), ", "))
	case filepath.Base(b.Path) != b.Exam+".yaml":
		add("a bank for %s must be named %s.yaml", b.Exam, b.Exam)
	}
	if len(b.Questions) == 0 {
		add("questions is empty")
	}
	seen := map[string]bool{}
	asked := map[string]string{}
	for i := range b.Questions {
		q := &b.Questions[i]
		where := fmt.Sprintf("question %d (%s)", i+1, q.ID)
		switch {
		case !idPattern.MatchString(q.ID) || !strings.HasPrefix(q.ID, b.Exam+"-"):
			add("%s: id must be lowercase with dashes and start with %q", where, b.Exam+"-")
		case seen[q.ID]:
			add("%s: id is used twice", where)
		}
		seen[q.ID] = true
		if ok {
			if _, found := e.Domain(q.Domain); !found {
				add("%s: %s has no domain %q", where, b.Exam, q.Domain)
			}
		}
		text := strings.TrimSpace(q.Question)
		if n := len(text); n < 15 || n > 600 {
			add("%s: question must be 15-600 characters, got %d", where, n)
		}
		if other, dup := asked[text]; dup {
			add("%s: same question text as %s", where, other)
		}
		asked[text] = q.ID
		if len(q.Options) != OptionCount {
			add("%s: needs exactly %d options, got %d", where, OptionCount, len(q.Options))
		}
		opts := map[string]bool{}
		for j, o := range q.Options {
			o = strings.TrimSpace(o)
			if o == "" {
				add("%s: option %d is blank", where, j+1)
			}
			if opts[strings.ToLower(o)] {
				add("%s: option %d repeats another option", where, j+1)
			}
			opts[strings.ToLower(o)] = true
		}
		if q.Answer < 1 || q.Answer > len(q.Options) {
			add("%s: answer must be the number of the right option (1-%d), got %d", where, OptionCount, q.Answer)
		}
		if n := len(strings.TrimSpace(q.Explanation)); n < 20 || n > 800 {
			add("%s: explanation must be 20-800 characters, got %d", where, n)
		}
		if u, err := url.Parse(q.Reference); err != nil || u.Scheme != "https" || u.Host == "" {
			add("%s: reference must be an https URL to the documentation that settles the answer", where)
		}
	}
	if len(problems) == 0 {
		return nil
	}
	return fmt.Errorf("invalid question bank:\n  - %s", strings.Join(problems, "\n  - "))
}
