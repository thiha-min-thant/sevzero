package main

import (
	"context"
	"errors"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/mock"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newStopCmd(a *app) *cobra.Command {
	var (
		sessionID string
		all       bool
	)
	cmd := &cobra.Command{
		Use:               "stop [scenario]",
		Short:             "Tear a session down",
		GroupID:           groupLab,
		ValidArgsFunction: a.completeActiveScenarios,
		Args:              cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			store := a.store()

			var targets []*session.Session
			var warmSitting *mock.Sitting
			if all {
				active, err := store.Active()
				if err != nil {
					return err
				}
				targets = active
				if s, err := mock.Load(a.opts.home); err == nil && s != nil && s.HasWarmCluster() {
					warmSitting = s
				}
				if len(targets) == 0 && warmSitting == nil {
					fmt.Fprintln(a.out, "No active sessions.")
					return nil
				}
			} else {
				sess, err := a.resolveSession(sessionID, args)
				if err != nil {
					return err
				}
				targets = []*session.Session{sess}
			}

			var errs []error
			for _, sess := range targets {
				if err := a.stopSession(ctx, store, sess); err != nil {
					errs = append(errs, fmt.Errorf("%s: %w", sess.ID, err))
					continue
				}
				fmt.Fprintf(a.out, "Stopped %s (%s) after %s.\n", sess.ID, sess.ScenarioID, fmtDuration(sess.Elapsed(a.now())))
			}
			if warmSitting != nil {
				if err := a.teardownWarmCluster(ctx, warmSitting); err != nil {
					errs = append(errs, err)
				} else if err := mock.Save(a.opts.home, warmSitting); err != nil {
					errs = append(errs, err)
				}
			}
			return errors.Join(errs...)
		},
	}
	cmd.Flags().StringVar(&sessionID, "session", "", "session id (needed when several sessions are active)")
	_ = cmd.RegisterFlagCompletionFunc("session", a.completeSessions)
	cmd.Flags().BoolVar(&all, "all", false, "stop every active session")
	return cmd
}

func (a *app) stopSession(ctx context.Context, store *session.Store, sess *session.Session) error {
	rt, release, err := a.runtimeFor(ctx, runtimeKeyForSession(sess))
	if err != nil {
		return err
	}
	defer release()
	if err := rt.Stop(ctx, sess); err != nil {
		return err
	}
	if err := store.Stop(sess); err != nil {
		return err
	}
	return store.Record(session.Record{Event: "stop", SessionID: sess.ID, ScenarioID: sess.ScenarioID, Elapsed: session.Duration(sess.Elapsed(a.now()))})
}
