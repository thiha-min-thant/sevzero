package main

import (
	"fmt"
	"math/rand"
	"sort"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newQuizCmd(a *app) *cobra.Command {
	var (
		count  int
		domain string
		all    bool
		seed   int64
	)
	cmd := &cobra.Command{
		Use:               "quiz <exam>",
		Short:             "Answer multiple-choice questions for an exam (exit 0 all right, 1 not yet)",
		GroupID:           groupExams,
		ValidArgsFunction: a.completeQuizExams,
		Long: `quiz asks questions from quizzes/<exam>.yaml one at a time, with the options
in a different order every run. After each answer it says whether you were
right, why, and which page of the official documentation settles it. Every
answer is recorded in runs.jsonl and counted by sev exam.

Questions you have never answered come first, then the ones you got wrong
last time, then the rest.`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			e, ok := exam.Lookup(args[0])
			if !ok {
				return fmt.Errorf("unknown exam %q (known: %s)", args[0], strings.Join(exam.IDs(), ", "))
			}
			if e.Format != exam.FormatMultipleChoice {
				return fmt.Errorf("%s is a %s exam and has no multiple-choice question bank; see `sev list --exam %s`",
					e.ID, e.Format, e.ID)
			}
			if err := a.requireQuizzesDir(); err != nil {
				return err
			}
			bank, err := quiz.LoadExam(a.opts.quizzesDir, e.ID)
			if err != nil {
				return err
			}
			if bank == nil {
				return fmt.Errorf("no question bank for %s under %s (use --quizzes or SEV_QUIZZES)", e.ID, a.opts.quizzesDir)
			}
			if domain != "" {
				if _, found := e.Domain(domain); !found {
					slugs := make([]string, len(e.Domains))
					for i, d := range e.Domains {
						slugs[i] = d.Slug
					}
					return fmt.Errorf("%s has no domain %q (known: %s)", e.ID, domain, strings.Join(slugs, ", "))
				}
			}
			store := a.store()
			records, err := store.Records()
			if err != nil {
				return err
			}
			// 0 never answered, 1 last answer wrong, 2 last answer right.
			last := map[string]int{}
			prefix := quiz.RecordID(e.ID, "")
			for _, r := range records {
				if r.Event != "quiz" || !strings.HasPrefix(r.ScenarioID, prefix) {
					continue
				}
				if r.Passed != nil && *r.Passed {
					last[strings.TrimPrefix(r.ScenarioID, prefix)] = 2
				} else {
					last[strings.TrimPrefix(r.ScenarioID, prefix)] = 1
				}
			}
			if seed == 0 {
				seed = time.Now().UnixNano()
			}
			rng := rand.New(rand.NewSource(seed))
			if all {
				count = 0
			}
			questions := quiz.Pick(bank, domain, count, func(q *quiz.Question) int { return last[q.ID] }, rng)
			if len(questions) == 0 {
				return fmt.Errorf("no questions for %s in domain %q", e.ID, domain)
			}
			fmt.Fprintf(a.out, "%s: %d of %d questions. Every question has exactly one right answer.\n", e.Name, len(questions), len(bank.Questions))

			runID := fmt.Sprintf("quiz-%s-%d", e.ID, time.Now().Unix())
			results, err := quiz.Ask(a.out, a.in, questions, rng, func(r quiz.Result) error {
				return store.Record(session.Record{
					Event: "quiz", SessionID: runID, ScenarioID: quiz.RecordID(e.ID, r.Question.ID),
					Passed: boolPtr(r.Correct), Detail: r.Chosen,
				})
			})
			if err != nil {
				return err
			}
			right := 0
			perDomain := map[string][2]int{}
			var wrong []string
			for _, r := range results {
				c := perDomain[r.Question.Domain]
				c[1]++
				if r.Correct {
					right++
					c[0]++
				} else {
					wrong = append(wrong, r.Question.ID)
				}
				perDomain[r.Question.Domain] = c
			}
			fmt.Fprintf(a.out, "\nAnswered %d of %d, %d right", len(results), len(questions), right)
			if len(results) > 0 {
				fmt.Fprintf(a.out, " (%d%%)", right*100/len(results))
			}
			fmt.Fprintln(a.out, ".")
			slugs := make([]string, 0, len(perDomain))
			for slug := range perDomain {
				slugs = append(slugs, slug)
			}
			sort.Strings(slugs)
			for _, slug := range slugs {
				fmt.Fprintf(a.out, "  %-45s %d/%d\n", slug, perDomain[slug][0], perDomain[slug][1])
			}
			if len(wrong) > 0 {
				fmt.Fprintf(a.out, "To revisit: %s\n", strings.Join(wrong, ", "))
			}
			fmt.Fprintf(a.out, "`sev exam %s` shows where that leaves you.\n", e.ID)
			if len(results) == len(questions) && right == len(results) {
				return nil
			}
			return &exitError{code: exitCodeFail}
		},
	}
	cmd.Flags().IntVar(&count, "count", 10, "how many questions to ask")
	cmd.Flags().BoolVar(&all, "all", false, "ask every question in the bank")
	cmd.Flags().StringVar(&domain, "domain", "", "only questions from this curriculum domain, e.g. kubernetes-fundamentals")
	cmd.Flags().Int64Var(&seed, "seed", 0, "fix the order of questions and options (0 picks one from the clock)")
	return cmd
}
