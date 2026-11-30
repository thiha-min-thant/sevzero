package main

import (
	"fmt"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newStartCmd(a *app) *cobra.Command {
	var (
		yes     bool
		noShell bool
	)
	cmd := &cobra.Command{
		Use:   "start <scenario>",
		Short: "Start a scenario and open a shell into it",
		Long: `start builds the environment, breaks it the way the scenario describes,
and drops you into a shell. The brief, the sandbox baseline and any extra
privileges the scenario requests are printed first.`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext()
			defer cancel()

			spec, err := a.findScenario(args[0])
			if err != nil {
				return err
			}
			a.printBrief(spec)
			if len(spec.PrivilegeList()) > 0 && !yes {
				ok, err := a.confirm("This scenario needs the extra privileges listed above. Continue?")
				if err != nil {
					return err
				}
				if !ok {
					return &exitError{code: exitCodeFail, msg: "aborted"}
				}
			}

			rt, release, err := a.runtimeFor(ctx, spec.Track)
			if err != nil {
				return err
			}
			defer release()

			store := a.store()
			sess, err := store.Create(spec.ID, spec.Track, spec.Duration())
			if err != nil {
				return err
			}
			fmt.Fprintf(a.err, "Starting session %s\n", sess.ID)
			if err := rt.Start(ctx, spec, sess); err != nil {
				_ = store.Stop(sess)
				return fmt.Errorf("start %s: %w", spec.ID, err)
			}
			// Start may have run for a while (image build); the clock starts now.
			sess.StartedAt = time.Now().UTC().Truncate(time.Second)
			if err := store.Save(sess); err != nil {
				return err
			}
			if err := store.Record(session.Record{Event: "start", SessionID: sess.ID, ScenarioID: spec.ID, Detail: rt.Name()}); err != nil {
				return err
			}
			fmt.Fprintf(a.out, "Session %s is ready. Time limit %s.\n", sess.ID, spec.TimeLimit)
			switch spec.Type {
			case scenario.TypeCTF:
				fmt.Fprintln(a.out, "  sev check --flag sev{...}   submit the flag   sev hint   get a nudge")
				fmt.Fprintln(a.out, "  sev shell   return to the shell              sev stop   tear it down")
			case scenario.TypeTask:
				fmt.Fprintln(a.out, "  sev check   grade what you built   sev hint   get a nudge")
				fmt.Fprintln(a.out, "  sev shell   return to the shell    sev stop   tear it down")
			default:
				fmt.Fprintln(a.out, "  sev check   grade your fix        sev hint   get a nudge")
				fmt.Fprintln(a.out, "  sev shell   return to the shell   sev stop   tear it down")
			}
			if noShell {
				return nil
			}
			fmt.Fprintln(a.out)
			return a.runShell(ctx, rt, spec, sess)
		},
	}
	cmd.Flags().BoolVarP(&yes, "yes", "y", false, "accept the scenario's extra privileges without asking")
	cmd.Flags().BoolVar(&noShell, "no-shell", false, "set up the environment but do not open a shell")
	return cmd
}
