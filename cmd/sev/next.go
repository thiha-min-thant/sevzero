package main

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/scorecard"
)

func newNextCmd(a *app) *cobra.Command {
	var (
		start   bool
		short   bool
		level   string
		asJSON  bool
		yes     bool
		noShell bool
	)
	cmd := &cobra.Command{
		Use:               "next <kcna|kcsa|cka|ckad|cks|ckne|lfcs>",
		Short:             "Pick the single highest-impact next scenario or quiz domain for an exam",
		GroupID:           groupExams,
		ValidArgsFunction: a.completeExams,
		Long: `next reads your run history and recommends the single next practice item for
the chosen exam, targeting the domain with the largest weighted readiness gap.

For hands-on exams (cka, ckad, cks, ckne, lfcs), untried scenarios come before
tried (failed, hinted, or overtime) scenarios, progressing from beginner to
advanced. Pass --start to launch the recommended scenario immediately.

For multiple-choice exams (kcna, kcsa), next recommends the weakest domain and
prints the corresponding sev quiz command.`,
		Example: `  sev next cka
  sev next lfcs --short --start
  sev next cks --level intermediate --json
  sev next kcna`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			e, ok := exam.Lookup(args[0])
			if !ok {
				return fmt.Errorf("unknown exam %q (known: %s)", args[0], strings.Join(exam.IDs(), ", "))
			}
			if level != "" && level != "beginner" && level != "intermediate" && level != "advanced" {
				return fmt.Errorf("invalid --level %q (must be beginner, intermediate, or advanced)", level)
			}

			var specs []*scenario.Spec
			var bank *quiz.Bank
			if e.Format == exam.FormatMultipleChoice {
				if start {
					return fmt.Errorf("%s is a multiple-choice exam; run `sev quiz %s` instead of --start", e.ID, e.ID)
				}
				if err := a.requireQuizzesDir(); err != nil {
					return err
				}
				var err error
				bank, err = quiz.LoadExam(a.opts.quizzesDir, e.ID)
				if err != nil {
					return err
				}
			} else {
				if err := a.requireScenariosDir(); err != nil {
					return err
				}
				var err error
				specs, err = scenario.Discover(a.opts.scenariosDir)
				if err != nil {
					fmt.Fprintf(a.err, "warning: some scenarios failed to load:\n%v\n", err)
				}
			}

			records, err := a.store().Records()
			if err != nil {
				return err
			}
			card := scorecard.Build(e, specs, bank, records)
			rec, found := scorecard.Recommend(card, specs, scorecard.NextOptions{
				Short: short,
				Level: level,
			})
			if !found {
				return fmt.Errorf("no matching practice material found for %s with the given filters", e.ID)
			}

			if asJSON {
				enc := json.NewEncoder(a.out)
				enc.SetIndent("", "  ")
				return enc.Encode(rec)
			}

			if e.Format == exam.FormatMultipleChoice {
				fmt.Fprintf(a.out, "Next for %s: %s (%s)\n", strings.ToUpper(e.ID), rec.DomainName, rec.DomainSlug)
				fmt.Fprintf(a.out, "Reason: %s\n", rec.Reason)
				fmt.Fprintf(a.out, "Run: %s\n", rec.Command)
				return nil
			}

			fmt.Fprintf(a.out, "Next for %s: %s (%s, %s, %s, %s)\n",
				strings.ToUpper(e.ID), rec.ScenarioID, rec.Level, rec.TimeLimit, rec.Type, rec.State)
			fmt.Fprintf(a.out, "Title:  %s\n", rec.Title)
			fmt.Fprintf(a.out, "Reason: %s\n", rec.Reason)
			if !start {
				fmt.Fprintf(a.out, "Run:    %s\n", rec.Command)
				return nil
			}
			fmt.Fprintln(a.out)
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.startScenario(ctx, rec.ScenarioID, yes, noShell)
		},
	}
	cmd.Flags().BoolVar(&start, "start", false, "immediately start the recommended hands-on scenario")
	cmd.Flags().BoolVar(&short, "short", false, "prefer quick scenarios (time_limit <= 15m)")
	cmd.Flags().StringVar(&level, "level", "", "filter by difficulty (beginner, intermediate, advanced)")
	cmd.Flags().BoolVar(&asJSON, "json", false, "print recommendation as JSON")
	cmd.Flags().BoolVarP(&yes, "yes", "y", false, "accept extra privileges without asking (used with --start)")
	cmd.Flags().BoolVar(&noShell, "no-shell", false, "set up the environment without opening a shell (used with --start)")
	return cmd
}
