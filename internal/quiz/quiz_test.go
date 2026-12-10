package quiz

import (
	"bytes"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/exam"
)

const goodBank = `spec_version: 1
exam: kcna
questions:
  - id: kcna-fundamentals-one
    domain: kubernetes-fundamentals
    question: Which component assigns a newly created Pod to a node?
    options:
      - kube-scheduler
      - kubelet
      - kube-proxy
      - etcd
    answer: 1
    explanation: The scheduler watches for Pods with no node assigned and selects a node for them.
    reference: https://kubernetes.io/docs/concepts/overview/components/
  - id: kcna-orchestration-one
    domain: container-orchestration
    question: Which object gives a set of Pods one stable virtual IP address?
    options: [ConfigMap, Service, Namespace, Node]
    answer: 2
    explanation: A Service exposes the Pods its selector matches behind one stable address.
    reference: https://kubernetes.io/docs/concepts/services-networking/service/
`

func writeBank(t *testing.T, name, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestLoadValid(t *testing.T) {
	b, err := Load(writeBank(t, "kcna.yaml", goodBank))
	if err != nil {
		t.Fatal(err)
	}
	if len(b.Questions) != 2 || b.Questions[1].Correct() != "Service" {
		t.Errorf("bank = %+v", b)
	}
	if got := RecordID("kcna", "kcna-x"); got != "quiz/kcna/kcna-x" {
		t.Errorf("RecordID = %q", got)
	}
}

func TestLoadRejects(t *testing.T) {
	replace := func(old, new string) string { return strings.Replace(goodBank, old, new, 1) }
	tests := []struct {
		name, file, yaml, want string
	}{
		{"unknown field", "kcna.yaml", goodBank + "author: me\n", "field author not found"},
		{"spec_version", "kcna.yaml", replace("spec_version: 1", "spec_version: 2"), "spec_version"},
		{"unknown exam", "kcna.yaml", replace("exam: kcna", "exam: rhcsa"), "is not one of"},
		{"file name", "other.yaml", goodBank, "must be named kcna.yaml"},
		{"id prefix", "kcna.yaml", replace("id: kcna-fundamentals-one", "id: fundamentals-one"), "start with"},
		{"duplicate id", "kcna.yaml", replace("id: kcna-orchestration-one", "id: kcna-fundamentals-one"), "used twice"},
		{"domain", "kcna.yaml", replace("domain: container-orchestration", "domain: storage"), "has no domain"},
		{"three options", "kcna.yaml", replace("      - etcd\n", ""), "exactly 4 options"},
		{"repeated option", "kcna.yaml", replace("      - etcd\n", "      - Kubelet\n"), "repeats another option"},
		{"answer out of range", "kcna.yaml", replace("answer: 2", "answer: 5"), "answer must be"},
		{"answer missing", "kcna.yaml", replace("    answer: 2\n", ""), "answer must be"},
		{"no explanation", "kcna.yaml", replace("explanation: A Service exposes the Pods its selector matches behind one stable address.", "explanation: Yes."), "explanation"},
		{"http reference", "kcna.yaml", replace("reference: https://kubernetes.io/docs/concepts/services-networking/service/", "reference: http://example.com/"), "reference"},
		{"no questions", "kcna.yaml", "spec_version: 1\nexam: kcna\nquestions: []\n", "questions is empty"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, err := Load(writeBank(t, tc.file, tc.yaml))
			if err == nil {
				t.Fatalf("Load accepted %s", tc.name)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Errorf("error %q does not mention %q", err, tc.want)
			}
		})
	}
}

func TestLoadExamMissingIsNotAnError(t *testing.T) {
	b, err := LoadExam(t.TempDir(), "kcsa")
	if b != nil || err != nil {
		t.Errorf("LoadExam = %v, %v", b, err)
	}
}

func TestPickRanksThenLimits(t *testing.T) {
	b, err := Load(writeBank(t, "kcna.yaml", goodBank))
	if err != nil {
		t.Fatal(err)
	}
	rank := func(q *Question) int {
		if q.ID == "kcna-orchestration-one" {
			return 0
		}
		return 1
	}
	for seed := int64(0); seed < 5; seed++ {
		got := Pick(b, "", 1, rank, rand.New(rand.NewSource(seed)))
		if len(got) != 1 || got[0].ID != "kcna-orchestration-one" {
			t.Fatalf("seed %d: Pick = %v", seed, got)
		}
	}
	if got := Pick(b, "kubernetes-fundamentals", 0, nil, rand.New(rand.NewSource(1))); len(got) != 1 || got[0].Domain != "kubernetes-fundamentals" {
		t.Errorf("domain filter: %v", got)
	}
}

func TestAskGradesWhateverOrderTheOptionsComeIn(t *testing.T) {
	b, err := Load(writeBank(t, "kcna.yaml", goodBank))
	if err != nil {
		t.Fatal(err)
	}
	qs := []*Question{&b.Questions[0], &b.Questions[1]}
	for seed := int64(0); seed < 8; seed++ {
		// Find where the shuffle puts the right option of each question by
		// replaying the same generator, then answer the first one right and
		// the second one wrong.
		probe := rand.New(rand.NewSource(seed))
		var input strings.Builder
		for n, q := range qs {
			order := probe.Perm(len(q.Options))
			for i, idx := range order {
				right := idx == q.Answer-1
				if (n == 0 && right) || (n == 1 && !right) {
					input.WriteString("x\n") // an invalid line is asked again, not graded
					input.WriteByte(byte('a' + i))
					input.WriteByte('\n')
					break
				}
			}
		}
		var out bytes.Buffer
		var seen []string
		results, err := Ask(&out, strings.NewReader(input.String()), qs, rand.New(rand.NewSource(seed)), func(r Result) error {
			seen = append(seen, r.Question.ID)
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		if len(results) != 2 || !results[0].Correct || results[1].Correct || len(seen) != 2 {
			t.Fatalf("seed %d: results = %+v\n%s", seed, results, out.String())
		}
		for _, want := range []string{"RIGHT.", "WRONG. The answer is", ") Service", "See: https://kubernetes.io/"} {
			if !strings.Contains(out.String(), want) {
				t.Errorf("seed %d: output lacks %q:\n%s", seed, want, out.String())
			}
		}
	}
}

func TestAskStopsOnQOrEndOfInput(t *testing.T) {
	b, err := Load(writeBank(t, "kcna.yaml", goodBank))
	if err != nil {
		t.Fatal(err)
	}
	qs := []*Question{&b.Questions[0], &b.Questions[1]}
	for _, input := range []string{"q\n", "", "a\n"} {
		var out bytes.Buffer
		results, err := Ask(&out, strings.NewReader(input), qs, rand.New(rand.NewSource(1)), nil)
		if err != nil {
			t.Fatalf("input %q: %v", input, err)
		}
		if want := strings.Count(input, "a"); len(results) != want {
			t.Errorf("input %q: %d results, want %d", input, len(results), want)
		}
	}
}

// TestRepositoryBanks holds the banks that ship in quizzes/ to the same
// rules, and to two more that only make sense for the real files: every
// domain of the exam has at least one question, and the right answer is not
// always in the same position in the file.
func TestRepositoryBanks(t *testing.T) {
	root := filepath.Join("..", "..", "quizzes")
	banks, err := Discover(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(banks) == 0 {
		t.Skip("no banks under quizzes/")
	}
	for _, b := range banks {
		e, _ := exam.Lookup(b.Exam)
		perDomain := map[string]int{}
		positions := map[int]int{}
		for i := range b.Questions {
			perDomain[b.Questions[i].Domain]++
			positions[b.Questions[i].Answer]++
		}
		for _, d := range e.Domains {
			if perDomain[d.Slug] == 0 {
				t.Errorf("%s: no question for domain %s", b.Exam, d.Slug)
			}
		}
		if len(b.Questions) >= 8 && len(positions) < OptionCount {
			t.Errorf("%s: the right answer only ever sits in positions %v", b.Exam, positions)
		}
	}
}

func TestSitSaysNothingUntilThePaperIsIn(t *testing.T) {
	b := &Bank{Exam: "kcna", Questions: []Question{
		{ID: "q1", Domain: "d", Question: "one?", Options: []string{"right", "w1", "w2", "w3"}, Answer: 1, Explanation: "because one", Reference: "https://kubernetes.io/1"},
		{ID: "q2", Domain: "d", Question: "two?", Options: []string{"right", "w1", "w2", "w3"}, Answer: 1, Explanation: "because two", Reference: "https://kubernetes.io/2"},
		{ID: "q3", Domain: "d", Question: "three?", Options: []string{"right", "w1", "w2", "w3"}, Answer: 1, Explanation: "because three", Reference: "https://kubernetes.io/3"},
	}}
	questions := []*Question{&b.Questions[0], &b.Questions[1], &b.Questions[2]}

	// The clock is asked before each question and after each answer. It
	// runs out before the third question.
	left := []time.Duration{10 * time.Minute, 9 * time.Minute, 5 * time.Minute, 4 * time.Minute, 0}
	calls := 0
	clock := func() time.Duration {
		d := left[calls]
		calls++
		return d
	}
	var out bytes.Buffer
	results, err := Sit(&out, strings.NewReader("a\nb\nc\n"), questions, rand.New(rand.NewSource(3)), clock, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(results) != 2 {
		t.Fatalf("%d answers counted, want 2 (the clock ran out before the third question)", len(results))
	}
	text := out.String()
	for _, leak := range []string{"RIGHT", "WRONG", "Why:", "because", "kubernetes.io"} {
		if strings.Contains(text, leak) {
			t.Errorf("a sitting must not mark an answer before the end, but printed %q:\n%s", leak, text)
		}
	}
	if !strings.Contains(text, "Time is up: 1 of 3 questions were not reached.") {
		t.Errorf("no word that time ran out:\n%s", text)
	}

	// An answer typed after the time ran out is not counted.
	late := []time.Duration{time.Minute, 0}
	calls = 0
	results, err = Sit(&out, strings.NewReader("a\n"), questions, rand.New(rand.NewSource(3)), func() time.Duration {
		d := late[calls]
		calls++
		return d
	}, nil)
	if err != nil || len(results) != 0 {
		t.Fatalf("a late answer was counted: %v, %v", results, err)
	}

	if _, err := Sit(&out, strings.NewReader(""), questions, rand.New(rand.NewSource(3)), nil, nil); err == nil {
		t.Fatal("Sit without a clock must be an error")
	}
}

func TestReviewShowsOnlyWhatWasWrong(t *testing.T) {
	right := &Question{ID: "q-right", Domain: "d", Question: "one?", Options: []string{"yes", "no"}, Answer: 1, Explanation: "because one", Reference: "https://kubernetes.io/1"}
	wrong := &Question{ID: "q-wrong", Domain: "d", Question: "two?", Options: []string{"yes", "no"}, Answer: 1, Explanation: "because two", Reference: "https://kubernetes.io/2"}
	var out bytes.Buffer
	Review(&out, []Result{{Question: right, Chosen: "yes", Correct: true}, {Question: wrong, Chosen: "no"}})
	text := out.String()
	if strings.Contains(text, "q-right") || !strings.Contains(text, "q-wrong") {
		t.Fatalf("review should list q-wrong only:\n%s", text)
	}
	for _, want := range []string{"you chose: no", "right:     yes", "Why: because two", "See: https://kubernetes.io/2"} {
		if !strings.Contains(text, want) {
			t.Errorf("review lacks %q:\n%s", want, text)
		}
	}
}
