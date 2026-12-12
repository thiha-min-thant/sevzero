package main

import (
	"errors"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

func newShellCmd(a *app) *cobra.Command {
	var sessionID string
	var node string
	cmd := &cobra.Command{
		Use:               "shell [scenario]",
		Short:             "Open a shell into a running session",
		GroupID:           groupLab,
		ValidArgsFunction: a.completeActiveScenarios,
		Args:              cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			sess, err := a.resolveSession(sessionID, args)
			if err != nil {
				return err
			}
			if node != "" && sess.Track != scenario.TrackK8s {
				return errors.New("--node is only available for Kubernetes sessions")
			}
			spec, err := a.scenarioFor(sess)
			if err != nil {
				return err
			}
			rt, release, err := a.runtimeFor(ctx, runtimeKeyForSession(sess))
			if err != nil {
				return err
			}
			defer release()
			if node != "" {
				ns, ok := rt.(runtime.NodeSheller)
				if !ok {
					return errors.New("--node is only available for Kubernetes sessions")
				}
				return a.runNodeShell(ctx, ns, spec, sess, node)
			}
			return a.runShell(ctx, rt, spec, sess)
		},
	}
	cmd.Flags().StringVar(&sessionID, "session", "", "session id (needed when several sessions are active)")
	_ = cmd.RegisterFlagCompletionFunc("session", a.completeSessions)
	cmd.Flags().StringVar(&node, "node", "", "open a shell inside a Kubernetes cluster node container (k8s sessions only)")
	return cmd
}
