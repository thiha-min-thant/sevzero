package quiz

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"strings"
	"time"
)

// Result is one answered question.
type Result struct {
	Question *Question
	Chosen   string // the text of the option picked
	Correct  bool
}

// Pick chooses up to count questions. Questions for which rank returns a
// lower number come first (the caller ranks "never answered" before "last
// answer wrong" before "last answer right"); ties are shuffled. A domain
// filter of "" keeps every domain. count <= 0 means all of them.
func Pick(b *Bank, domain string, count int, rank func(*Question) int, rng *rand.Rand) []*Question {
	var pool []*Question
	for i := range b.Questions {
		if domain == "" || b.Questions[i].Domain == domain {
			pool = append(pool, &b.Questions[i])
		}
	}
	rng.Shuffle(len(pool), func(i, j int) { pool[i], pool[j] = pool[j], pool[i] })
	if rank != nil {
		// Stable insertion sort by rank keeps the shuffle inside each rank.
		for i := 1; i < len(pool); i++ {
			for j := i; j > 0 && rank(pool[j]) < rank(pool[j-1]); j-- {
				pool[j], pool[j-1] = pool[j-1], pool[j]
			}
		}
	}
	if count > 0 && count < len(pool) {
		pool = pool[:count]
	}
	return pool
}

// Ask puts the questions to the reader one at a time, options in a shuffled
// order, and reports each answer as soon as it is given: right or wrong, why,
// and where the documentation says so. answered is called after each
// question so the caller can record it; an error from it stops the run.
// Typing q, or the input ending, stops early and returns what was answered.
func Ask(w io.Writer, r io.Reader, questions []*Question, rng *rand.Rand, answered func(Result) error) ([]Result, error) {
	return ask(w, r, questions, rng, nil, answered)
}

// Sit puts the questions the way an exam does: no word on whether an answer
// was right until the paper is handed in, and one clock for all of it.
// remaining says how much time is left; the paper stops at the first
// question that would start with none, and an answer typed after the time
// ran out is not counted. Review prints what Ask would have said, for the
// answers that were wrong.
func Sit(w io.Writer, r io.Reader, questions []*Question, rng *rand.Rand, remaining func() time.Duration, answered func(Result) error) ([]Result, error) {
	if remaining == nil {
		return nil, errors.New("quiz: a sitting needs a clock")
	}
	return ask(w, r, questions, rng, remaining, answered)
}

// Review prints, for every wrong answer, the question, what was chosen, the
// right option, the reason and the page that settles it.
func Review(w io.Writer, results []Result) {
	for _, res := range results {
		if res.Correct {
			continue
		}
		q := res.Question
		fmt.Fprintf(w, "\n%s  (%s)\n%s\n  you chose: %s\n  right:     %s\nWhy: %s\nSee: %s\n",
			q.ID, q.Domain, strings.TrimSpace(q.Question), strings.TrimSpace(res.Chosen),
			strings.TrimSpace(q.Correct()), strings.TrimSpace(q.Explanation), q.Reference)
	}
}

// ask is the loop behind Ask and Sit. With a clock it gives no feedback.
func ask(w io.Writer, r io.Reader, questions []*Question, rng *rand.Rand, remaining func() time.Duration, answered func(Result) error) ([]Result, error) {
	in := bufio.NewReader(r)
	var results []Result
	for n, q := range questions {
		if remaining != nil {
			left := remaining()
			if left <= 0 {
				fmt.Fprintf(w, "\nTime is up: %d of %d questions were not reached.\n", len(questions)-n, len(questions))
				return results, nil
			}
			fmt.Fprintf(w, "\n%d min left", int(left.Round(time.Minute)/time.Minute))
		}
		order := rng.Perm(len(q.Options))
		fmt.Fprintf(w, "\n[%d/%d] %s  (%s)\n%s\n\n", n+1, len(questions), q.ID, q.Domain, strings.TrimSpace(q.Question))
		for i, idx := range order {
			fmt.Fprintf(w, "  %c) %s\n", 'a'+i, strings.TrimSpace(q.Options[idx]))
		}
		choice := -1
		for choice < 0 {
			fmt.Fprintf(w, "\nYour answer [a-%c, q to stop]: ", 'a'+len(order)-1)
			line, err := in.ReadString('\n')
			line = strings.ToLower(strings.TrimSpace(line))
			if line == "q" || (line == "" && errors.Is(err, io.EOF)) {
				fmt.Fprintln(w)
				return results, nil
			}
			if len(line) == 1 && line[0] >= 'a' && int(line[0]-'a') < len(order) {
				choice = int(line[0] - 'a')
			} else if err != nil {
				if errors.Is(err, io.EOF) {
					fmt.Fprintln(w)
					return results, nil
				}
				return results, err
			} else {
				fmt.Fprintf(w, "Type one letter, a to %c.", 'a'+len(order)-1)
			}
		}
		res := Result{Question: q, Chosen: q.Options[order[choice]], Correct: order[choice] == q.Answer-1}
		if remaining != nil {
			if remaining() <= 0 {
				fmt.Fprintf(w, "Time ran out before that answer; it is not counted. %d of %d questions were not answered in time.\n", len(questions)-n, len(questions))
				return results, nil
			}
		} else {
			if res.Correct {
				fmt.Fprintln(w, "RIGHT.")
			} else {
				right := 0
				for i, idx := range order {
					if idx == q.Answer-1 {
						right = i
					}
				}
				fmt.Fprintf(w, "WRONG. The answer is %c) %s\n", 'a'+right, strings.TrimSpace(q.Correct()))
			}
			fmt.Fprintf(w, "Why: %s\nSee: %s\n", strings.TrimSpace(q.Explanation), q.Reference)
		}
		results = append(results, res)
		if answered != nil {
			if err := answered(res); err != nil {
				return results, err
			}
		}
	}
	return results, nil
}
