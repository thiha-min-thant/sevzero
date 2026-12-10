package main

import (
	"fmt"
	"strings"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/scorecard"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newExamCmd(a *app) *cobra.Command {
	cmd := &cobra.Command{
		Use:               "exam [kcna|kcsa|cka|ckad|cks|ckne|lfcs]",
		Short:             "Show the practice material and your scorecard for a Kubestronaut or LFCS exam",
		GroupID:           groupExams,
		ValidArgsFunction: a.completeExams,
		Long: `exam without an argument lists the six CNCF Kubestronaut exams and the
Linux Foundation LFCS exam with how much of each curriculum this repository
can rehearse. With an exam it prints the scorecard: every curriculum domain
with its weight, the scenarios and questions filed under it, and whether you
have done each one cleanly.

A scenario is clean once a check passed inside the time limit in a session
where no hint was taken. A question is clean while your latest answer to it
is right. Readiness weighs the clean share of each domain by the domain's
weight in the exam; a domain with no material counts as zero, so 100% means
every domain has material and all of it is clean. It measures your practice
on what this repository holds, which is not the whole curriculum
(docs/exam-coverage.md lists the competencies with nothing yet), and it is
not a prediction of the exam result.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if len(args) == 0 {
				if err := a.requireScenariosDir(); err != nil {
					return err
				}
				if err := a.requireQuizzesDir(); err != nil {
					return err
				}
				specs, err := scenario.Discover(a.opts.scenariosDir)
				if err != nil {
					fmt.Fprintf(a.err, "warning: some scenarios failed to load:\n%v\n", err)
				}
				records, err := a.store().Records()
				if err != nil {
					return err
				}
				return a.printExams(specs, records)
			}
			e, ok := exam.Lookup(args[0])
			if !ok {
				return fmt.Errorf("unknown exam %q (known: %s)", args[0], strings.Join(exam.IDs(), ", "))
			}
			if e.Format == exam.FormatMultipleChoice {
				if err := a.requireQuizzesDir(); err != nil {
					return err
				}
			} else {
				if err := a.requireScenariosDir(); err != nil {
					return err
				}
			}
			specs, err := scenario.Discover(a.opts.scenariosDir)
			if err != nil {
				fmt.Fprintf(a.err, "warning: some scenarios failed to load:\n%v\n", err)
			}
			records, err := a.store().Records()
			if err != nil {
				return err
			}
			bank, err := quiz.LoadExam(a.opts.quizzesDir, e.ID)
			if err != nil {
				return err
			}
			a.printCard(scorecard.Build(e, specs, bank, records))
			return nil
		},
	}
	return cmd
}

func (a *app) printExams(specs []*scenario.Spec, records []session.Record) error {
	tw := tabwriter.NewWriter(a.out, 2, 4, 2, ' ', 0)
	fmt.Fprintln(tw, "EXAM\tFORMAT\tTIME\tSCENARIOS\tQUESTIONS\tDOMAINS\tREADINESS\tNAME")
	for _, e := range exam.All() {
		bank, err := quiz.LoadExam(a.opts.quizzesDir, e.ID)
		if err != nil {
			return err
		}
		card := scorecard.Build(e, specs, bank, records)
		scenarios, questions := map[string]bool{}, 0
		for _, d := range card.Domains {
			for _, it := range d.Items {
				if it.Kind == scorecard.KindScenario {
					scenarios[it.ID] = true
				} else {
					questions++
				}
			}
		}
		fmt.Fprintf(tw, "%s\t%s\t%dm\t%d\t%d\t%d/%d\t%.0f%%\t%s\n",
			e.ID, e.Format, e.Minutes, len(scenarios), questions, card.DomainsWithMaterial(), len(card.Domains), card.Readiness(), e.Name)
	}
	tw.Flush()
	fmt.Fprintln(a.out)
	fmt.Fprintln(a.out, "DOMAINS counts the curriculum domains with any practice material here; a")
	fmt.Fprintln(a.out, "domain with material is not a domain fully covered. READINESS is the share")
	fmt.Fprintln(a.out, "of that material you have done cleanly, weighted like the exam.")
	fmt.Fprintln(a.out, "`sev exam <exam>` shows the domains; docs/exam-coverage.md lists the gaps.")
	return nil
}

func (a *app) printCard(card *scorecard.Card) {
	e := card.Exam
	w := a.out
	fmt.Fprintf(w, "%s  (%s, %s, %d minutes, curriculum %s)\n\n", e.Name, strings.ToUpper(e.ID), e.Format, e.Minutes, e.Revision)
	for i := range card.Domains {
		d := &card.Domains[i]
		fmt.Fprintf(w, "%3d%%  %s  [%s/%s]\n", d.Domain.Weight, d.Domain.Name, e.ID, d.Domain.Slug)
		if len(d.Items) == 0 {
			fmt.Fprintln(w, "        no practice material yet")
		} else {
			fmt.Fprintf(w, "        %d of %d clean\n", d.Count(scorecard.Clean), len(d.Items))
		}
		for _, it := range d.Items {
			mark := " "
			switch it.State {
			case scorecard.Clean:
				mark = "x"
			case scorecard.Tried:
				mark = "~"
			}
			fmt.Fprintf(w, "        [%s] %-8s %s\n", mark, it.Kind, it.ID)
		}
		fmt.Fprintln(w)
	}
	fmt.Fprintf(w, "Material in %d of %d domains (%d%% of the exam by weight).  Readiness %.1f%%.\n",
		card.DomainsWithMaterial(), len(card.Domains), card.Coverage(), card.Readiness())
	fmt.Fprintln(w, "[x] clean   [~] tried, not clean (failed, over the limit, or a hint was taken)   [ ] untried")
	fmt.Fprintln(w, "Readiness counts only what is listed above; docs/exam-coverage.md lists the competencies with nothing yet.")
	switch e.Format {
	case exam.FormatMultipleChoice:
		fmt.Fprintf(w, "Next: `sev quiz %s` asks the questions you have not answered right yet.\n", e.ID)
	default:
		fmt.Fprintf(w, "Next: `sev list --exam %s`, then `sev start <scenario>`.\n", e.ID)
	}
}
