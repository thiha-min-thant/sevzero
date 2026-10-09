package main

import (
	"github.com/spf13/cobra"
)

func newShellCmd(a *app) *cobra.Command {
	var sessionID string
	cmd := &cobra.Command{
		Use:   "shell [scenario]",
		Short: "Open a shell into a running session",
		Args:  cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext()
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
			return a.runShell(ctx, rt, spec, sess)
		},
	}
	cmd.Flags().StringVar(&sessionID, "session", "", "session id (needed when several sessions are active)")
	return cmd
}
