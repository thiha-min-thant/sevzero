package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

func newListCmd(a *app) *cobra.Command {
	var (
		asJSON bool
		examID string
	)
	cmd := &cobra.Command{
		Use:     "list",
		Short:   "List available scenarios and active sessions",
		GroupID: groupLab,
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if err := a.requireScenariosDir(); err != nil {
				return err
			}
			specs, err := scenario.Discover(a.opts.scenariosDir)
			if err != nil {
				fmt.Fprintf(a.err, "warning: some scenarios failed to load:\n%v\n", err)
			}
			if examID != "" {
				e, ok := exam.Lookup(examID)
				if !ok {
					return fmt.Errorf("unknown exam %q (known: %s)", examID, strings.Join(exam.IDs(), ", "))
				}
				kept := specs[:0:0]
				for _, s := range specs {
					if len(s.PracticeFor(e.ID)) > 0 {
						kept = append(kept, s)
					}
				}
				specs = kept
			}
			if asJSON {
				return writeJSON(a, specs)
			}
			if len(specs) == 0 && examID != "" {
				fmt.Fprintf(a.out, "No scenario under %s is tagged as practice for %s yet (docs/exam-coverage.md lists what is planned).\n", a.opts.scenariosDir, examID)
			} else if len(specs) == 0 {
				fmt.Fprintf(a.out, "No scenarios found under %s (use --scenarios or SEV_SCENARIOS).\n", a.opts.scenariosDir)
			} else {
				tw := tabwriter.NewWriter(a.out, 2, 4, 2, ' ', 0)
				fmt.Fprintln(tw, "ID\tTYPE\tLEVEL\tTIME\tTITLE")
				for _, s := range specs {
					fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\n", s.ID, s.Type, s.Level, s.TimeLimit, s.Title)
				}
				tw.Flush()
			}
			active, err := a.store().Active()
			if err != nil {
				return err
			}
			if len(active) > 0 {
				fmt.Fprintln(a.out)
				fmt.Fprintln(a.out, "Active sessions:")
				now := a.now()
				for _, s := range active {
					fmt.Fprintf(a.out, "  %s  %s  elapsed %s, hints used %d\n", s.ID, s.ScenarioID, fmtDuration(s.Elapsed(now)), s.HintsUsed)
				}
			}
			return nil
		},
	}
	cmd.Flags().BoolVar(&asJSON, "json", false, "print scenarios as JSON")
	cmd.Flags().StringVar(&examID, "exam", "", "only scenarios tagged as practice for this exam (kcna, kcsa, cka, ckad, cks, ckne, lfcs)")
	_ = cmd.RegisterFlagCompletionFunc("exam", a.completeExamFlag)
	return cmd
}

type scenarioJSON struct {
	ID          string          `json:"id"`
	Title       string          `json:"title"`
	Track       string          `json:"track"`
	Topic       string          `json:"topic"`
	Level       string          `json:"level"`
	TimeLimit   string          `json:"time_limit"`
	Type        string          `json:"type"`
	Steps       []scenario.Step `json:"steps,omitempty"`
	Privileges  []string        `json:"privileges"`
	Exams       []string        `json:"exams"`
	Description string          `json:"description"`
	Dir         string          `json:"dir"`
}

func writeJSON(a *app, specs []*scenario.Spec) error {
	out := make([]scenarioJSON, 0, len(specs))
	for _, s := range specs {
		privs := s.Privileges
		if privs == nil {
			privs = []string{}
		}
		exams := s.Exams
		if exams == nil {
			exams = []string{}
		}
		out = append(out, scenarioJSON{
			ID: s.ID, Title: s.Title, Track: s.Track, Topic: s.Topic, Level: s.Level,
			TimeLimit: s.TimeLimit, Type: s.Type, Steps: s.Steps, Privileges: privs, Exams: exams, Description: s.Description, Dir: s.Dir,
		})
	}
	enc := json.NewEncoder(a.out)
	enc.SetIndent("", "  ")
	return enc.Encode(out)
}
