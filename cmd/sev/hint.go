package main

import (
	"fmt"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newHintCmd(a *app) *cobra.Command {
	var (
		sessionID string
		all       bool
	)
	cmd := &cobra.Command{
		Use:               "hint [scenario]",
		Short:             "Reveal the next hint",
		GroupID:           groupLab,
		ValidArgsFunction: a.completeActiveScenarios,
		Args:              cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			sess, err := a.resolveSession(sessionID, args)
			if err != nil {
				return err
			}
			spec, err := a.scenarioFor(sess)
			if err != nil {
				return err
			}
			total := len(spec.Hints)
			if all {
				for i, h := range spec.Hints {
					fmt.Fprintf(a.out, "Hint %d/%d: %s\n", i+1, total, h)
				}
				sess.HintsUsed = total
			} else {
				if sess.HintsUsed >= total {
					fmt.Fprintf(a.out, "No more hints (%d of %d already shown). `sev hint --all` repeats them.\n", total, total)
					return nil
				}
				fmt.Fprintf(a.out, "Hint %d/%d: %s\n", sess.HintsUsed+1, total, spec.Hints[sess.HintsUsed])
				sess.HintsUsed++
			}
			store := a.store()
			if err := store.Save(sess); err != nil {
				return err
			}
			return store.Record(session.Record{Event: "hint", SessionID: sess.ID, ScenarioID: spec.ID, Detail: fmt.Sprintf("%d/%d", sess.HintsUsed, total)})
		},
	}
	cmd.Flags().StringVar(&sessionID, "session", "", "session id (needed when several sessions are active)")
	_ = cmd.RegisterFlagCompletionFunc("session", a.completeSessions)
	cmd.Flags().BoolVar(&all, "all", false, "show every hint")
	return cmd
}
