package main

import (
	"fmt"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newCheckCmd(a *app) *cobra.Command {
	var (
		sessionID string
		flag      string
	)
	cmd := &cobra.Command{
		Use:               "check [scenario] [--flag sev{...}]",
		Short:             "Grade the current fix, or the flag you found (exit 0 pass, 1 fail, 2 error)",
		GroupID:           groupLab,
		ValidArgsFunction: a.completeActiveScenarios,
		Long: `check runs the scenario's check.sh and reports pass or fail. A fix scenario
is graded on the state of the environment, and so is a task scenario, on
what you built. A ctf scenario is graded on the flag you submit with
--flag; without one, check still reports whether the evidence you were told
to keep is intact.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			sess, err := a.resolveSession(sessionID, args)
			if err != nil {
				return err
			}
			spec, err := a.scenarioFor(sess)
			if err != nil {
				return err
			}
			rt, release, err := a.runtimeFor(ctx, sess.Track)
			if err != nil {
				return err
			}
			defer release()

			fmt.Fprintf(a.err, "Checking %s (%s)\n", sess.ID, spec.ID)
			res, err := rt.Check(ctx, spec, sess, runtime.CheckOptions{Flag: flag})
			if err != nil {
				if res.Output != "" {
					fmt.Fprintln(a.out, res.Output)
				}
				return err
			}
			if res.Output != "" {
				fmt.Fprintln(a.out, res.Output)
			}
			within := !res.Expired
			if err := a.store().Record(session.Record{
				Event: "check", SessionID: sess.ID, ScenarioID: spec.ID,
				Passed: boolPtr(res.Passed), Elapsed: session.Duration(res.Elapsed), WithinLimit: &within,
			}); err != nil {
				return err
			}
			clock := fmt.Sprintf("elapsed %s of %s", fmtDuration(res.Elapsed), spec.TimeLimit)
			if res.Expired {
				clock += " (over the limit)"
			}
			if res.Passed {
				fmt.Fprintf(a.out, "\nPASSED  %s, hints used %d. Run `sev stop` to tear the environment down.\n", clock, sess.HintsUsed)
				return nil
			}
			switch spec.Type {
			case scenario.TypeCTF:
				fmt.Fprintf(a.out, "\nNOT YET  %s. Submit the flag with `sev check --flag sev{...}`.\n", clock)
			case scenario.TypeTask:
				fmt.Fprintf(a.out, "\nNOT YET  %s. Finish what the FAIL lines above name and run `sev check` again.\n", clock)
			default:
				fmt.Fprintf(a.out, "\nNOT YET  %s. Fix the FAIL lines above and run `sev check` again.\n", clock)
			}
			return &exitError{code: exitCodeFail}
		},
	}
	cmd.Flags().StringVar(&sessionID, "session", "", "session id (needed when several sessions are active)")
	_ = cmd.RegisterFlagCompletionFunc("session", a.completeSessions)
	cmd.Flags().StringVar(&flag, "flag", "", "the flag found in a ctf scenario, e.g. sev{0123456789abcdef}")
	return cmd
}
