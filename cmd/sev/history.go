package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/history"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

const defaultHistoryLimit = 20

func newHistoryCmd(a *app) *cobra.Command {
	var (
		examID     string
		failedOnly bool
		limit      int
		asJSON     bool
	)
	cmd := &cobra.Command{
		Use:     "history",
		Short:   "Show recent runs, pass rates, and weakest exam domains",
		GroupID: groupExams,
		Long: `history reads your recorded scenario checks, quiz answers, and mock sittings
to show recent attempts, clean pass rate, average solve time, and the
curriculum domains that still need work.

Use --exam to focus on one Kubestronaut exam, --failed to list only failed
attempts, --limit to change how many rows are shown, or --json for
machine-readable output.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if limit < 0 {
				return fmt.Errorf("--limit must be >= 0 (got %d)", limit)
			}
			if examID != "" {
				e, ok := exam.Lookup(examID)
				if !ok {
					return fmt.Errorf("unknown exam %q (known: %s)", examID, strings.Join(exam.IDs(), ", "))
				}
				examID = e.ID
			}

			specs := a.discoverScenariosBestEffort()
			banks := a.discoverBanksBestEffort()

			report, err := history.Load(a.store(), specs, banks, history.Filter{
				ExamID:     examID,
				FailedOnly: failedOnly,
				Limit:      limit,
			})
			if err != nil {
				return err
			}
			if asJSON {
				enc := json.NewEncoder(a.out)
				enc.SetIndent("", "  ")
				return enc.Encode(report)
			}
			a.printHistory(report, examID, failedOnly)
			return nil
		},
	}
	cmd.Flags().StringVar(&examID, "exam", "", "filter to one exam (kcna, kcsa, cka, ckad, cks, ckne, lfcs)")
	_ = cmd.RegisterFlagCompletionFunc("exam", a.completeExamFlag)
	cmd.Flags().BoolVar(&failedOnly, "failed", false, "only show failed runs")
	cmd.Flags().IntVar(&limit, "limit", defaultHistoryLimit, "maximum number of recent runs to show (0 for all)")
	cmd.Flags().BoolVar(&asJSON, "json", false, "print history and summary as JSON")
	return cmd
}

func (a *app) discoverScenariosBestEffort() []*scenario.Spec {
	info, err := os.Stat(a.opts.scenariosDir)
	if err != nil || !info.IsDir() {
		return nil
	}
	specs, _ := scenario.Discover(a.opts.scenariosDir)
	return specs
}

func (a *app) discoverBanksBestEffort() []*quiz.Bank {
	info, err := os.Stat(a.opts.quizzesDir)
	if err != nil || !info.IsDir() {
		return nil
	}
	banks, _ := quiz.Discover(a.opts.quizzesDir)
	return banks
}

func (a *app) printHistory(report *history.Report, examID string, failedOnly bool) {
	w := a.out
	if len(report.Entries) == 0 {
		switch {
		case examID != "" && failedOnly:
			fmt.Fprintf(w, "No failed runs recorded for %s.\n", examID)
		case examID != "":
			fmt.Fprintf(w, "No runs recorded for %s yet.\n", examID)
		case failedOnly:
			fmt.Fprintln(w, "No failed runs recorded.")
		default:
			fmt.Fprintln(w, "No runs recorded yet. Start a scenario with `sev start <scenario>` or take a quiz with `sev quiz <exam>`.")
		}
		if len(report.Summary.WeakestDomains) > 0 {
			fmt.Fprintln(w)
			a.printWeakestDomains(report.Summary.WeakestDomains)
		}
		return
	}

	tw := tabwriter.NewWriter(w, 2, 4, 2, ' ', 0)
	fmt.Fprintln(tw, "WHEN\tKIND\tRESULT\tELAPSED\tHINTS\tTARGET")
	for _, e := range report.Entries {
		when := e.At.Local().Format("2006-01-02 15:04")
		result := "FAIL"
		if e.Clean {
			result = "CLEAN"
		} else if e.Passed {
			result = "PASS"
		}
		elapsed := formatEntryElapsed(e)
		hints := "-"
		if e.Kind == history.KindScenario {
			hints = fmt.Sprintf("%d", e.HintsUsed)
		}
		target := e.ID
		if e.Kind == history.KindMock && e.Detail != "" {
			target = fmt.Sprintf("%s (%s)", e.ID, e.Detail)
		}
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\n", when, e.Kind, result, elapsed, hints, target)
	}
	tw.Flush()

	s := report.Summary
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Summary:")
	fmt.Fprintf(w, "  Runs:           %d (%d passed, %d failed)\n", s.TotalRuns, s.PassedRuns, s.FailedRuns)
	fmt.Fprintf(w, "  Clean pass:     %.1f%% (%d/%d)\n", s.CleanPassRate, s.CleanRuns, s.TotalRuns)
	if s.SolvedCount > 0 {
		fmt.Fprintf(w, "  Avg solve time: %s\n", fmtDuration(time.Duration(s.AvgSolveTime)))
	} else {
		fmt.Fprintln(w, "  Avg solve time: -")
	}

	if len(s.WeakestDomains) > 0 {
		fmt.Fprintln(w)
		a.printWeakestDomains(s.WeakestDomains)
	}
}

func (a *app) printWeakestDomains(domains []history.WeakDomain) {
	fmt.Fprintln(a.out, "Weakest exam domains:")
	tw := tabwriter.NewWriter(a.out, 2, 4, 2, ' ', 0)
	for _, d := range domains {
		fmt.Fprintf(tw, "  %s/%s\t%d/%d clean (%.0f%%, weight %d%%)\t%s\n",
			d.ExamID, d.Slug, d.Clean, d.Total, d.Readiness, d.Weight, d.Name)
	}
	tw.Flush()
}

func formatEntryElapsed(e history.Entry) string {
	if e.Elapsed <= 0 {
		return "-"
	}
	if e.TimeLimit > 0 {
		return fmt.Sprintf("%s/%s", fmtDuration(time.Duration(e.Elapsed)), fmtDuration(time.Duration(e.TimeLimit)))
	}
	return fmtDuration(time.Duration(e.Elapsed))
}
