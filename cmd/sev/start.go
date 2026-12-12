package main

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/mock"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/runtime/kind"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newStartCmd(a *app) *cobra.Command {
	var (
		yes     bool
		noShell bool
	)
	cmd := &cobra.Command{
		Use:               "start <scenario>",
		Short:             "Start a scenario and open a shell into it",
		GroupID:           groupLab,
		ValidArgsFunction: a.completeScenarios,
		Long: `start builds the environment, breaks it the way the scenario describes,
and drops you into a shell. The brief, the sandbox baseline and any extra
privileges the scenario requests are printed first.`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.startScenario(ctx, args[0], yes, noShell)
		},
	}
	cmd.Flags().BoolVarP(&yes, "yes", "y", false, "accept the scenario's extra privileges without asking")
	cmd.Flags().BoolVar(&noShell, "no-shell", false, "set up the environment but do not open a shell")
	return cmd
}

func (a *app) startScenario(ctx context.Context, ref string, yes, noShell bool) error {
	spec, err := a.findScenario(ref)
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

	rt, release, err := a.runtimeFor(ctx, runtimeKeyForSpec(spec))
	if err != nil {
		return err
	}
	defer release()

	store := a.store()
	sess, err := store.Create(spec.ID, spec.Track, spec.Duration())
	if err != nil {
		return err
	}
	startBegin := a.now().UTC()
	fmt.Fprintf(a.err, "Starting session %s\n", sess.ID)
	startedWarm, err := a.tryStartOnWarmCluster(ctx, rt, store, spec, sess, startBegin)
	if err != nil {
		_ = store.Stop(sess)
		return fmt.Errorf("start %s: %w", spec.ID, err)
	}
	if !startedWarm {
		if err := rt.Start(ctx, spec, sess); err != nil {
			_ = store.Stop(sess)
			return fmt.Errorf("start %s: %w", spec.ID, err)
		}
	}
	// Start may have run for a while (image build, kind cluster); the clock starts now.
	readyAt := a.now().UTC()
	sess.StartedAt = readyAt.Truncate(time.Second)
	if err := store.Save(sess); err != nil {
		return err
	}
	if err := store.Record(session.Record{At: readyAt, Event: "start", SessionID: sess.ID, ScenarioID: spec.ID, Detail: rt.Name()}); err != nil {
		return err
	}
	a.creditMockStartup(spec.ID, startBegin, readyAt)
	fmt.Fprintf(a.out, "Session %s is ready. Time limit %s.\n", sess.ID, spec.TimeLimit)
	switch spec.Type {
	case scenario.TypeCTF:
		fmt.Fprintln(a.out, "  sev check --flag sev{...}   submit the flag   sev hint   get a nudge")
		fmt.Fprintln(a.out, "  sev shell   return to the shell              sev stop   tear it down")
	case scenario.TypeTask:
		fmt.Fprintln(a.out, "  sev check   grade what you built   sev hint   get a nudge")
		fmt.Fprintln(a.out, "  sev shell   return to the shell    sev stop   tear it down")
	case scenario.TypeGuided:
		fmt.Fprintln(a.out, "  sev check   check step progress   sev hint   get a nudge")
		fmt.Fprintln(a.out, "  sev shell   return to the shell   sev stop   tear it down")
		if len(spec.Steps) > 0 {
			fmt.Fprintf(a.out, "\nStep 1/%d: %s\n%s\n", len(spec.Steps), spec.Steps[0].Title, strings.TrimSpace(spec.Steps[0].Prompt))
		}
	default:
		fmt.Fprintln(a.out, "  sev check   grade your fix        sev hint   get a nudge")
		fmt.Fprintln(a.out, "  sev shell   return to the shell   sev stop   tear it down")
	}
	if noShell {
		return nil
	}
	fmt.Fprintln(a.out)
	return a.runShell(ctx, rt, spec, sess)
}

// tryStartOnWarmCluster starts spec on the active warm mock sitting's shared
// cluster when applicable and compatible. It returns (true, nil) if the
// session was started on the warm cluster, (false, nil) to fall back to an
// isolated cluster/container, or (false, err) on failure.
func (a *app) tryStartOnWarmCluster(ctx context.Context, rt runtime.Runtime, store *session.Store, spec *scenario.Spec, sess *session.Session, now time.Time) (bool, error) {
	sitting, err := mock.Load(a.opts.home)
	if err != nil || sitting == nil || !sitting.Running(now) || !sitting.Warm || !sitting.Contains(spec.ID) {
		return false, nil
	}
	warmRT, ok := rt.(runtime.WarmClusterRuntime)
	if !ok {
		return false, nil
	}
	compat, reason := kind.WarmCompatible(spec)
	if !compat {
		fmt.Fprintf(a.err, "Warm cluster skipped for %s (%s); starting isolated environment.\n", spec.ID, reason)
		return false, nil
	}
	if sitting.HasWarmCluster() {
		active, err := store.Active()
		if err != nil {
			return false, err
		}
		for _, other := range active {
			if other.ID != sess.ID && kind.SharedClusterName(other) == sitting.WarmCluster {
				return false, fmt.Errorf("warm cluster %s is currently in use by session %s (%s); stop it first with `sev stop` or use `sev mock next --stop-previous`",
					sitting.WarmCluster, other.ID, other.ScenarioID)
			}
		}
	} else {
		clusterName, err := mock.NewWarmClusterName()
		if err != nil {
			return false, err
		}
		kubeconfig := mock.WarmKubeconfigPath(a.opts.home, clusterName)
		fmt.Fprintf(a.err, "Creating warm mock cluster %s for this sitting\n", clusterName)
		if err := warmRT.CreateWarmCluster(ctx, clusterName, kubeconfig); err != nil {
			return false, fmt.Errorf("create warm cluster %s: %w", clusterName, err)
		}
		sitting.WarmCluster = clusterName
		sitting.WarmKubeconfig = kubeconfig
		if err := mock.Save(a.opts.home, sitting); err != nil {
			_ = warmRT.DeleteWarmCluster(ctx, clusterName, kubeconfig)
			return false, err
		}
	}
	if err := warmRT.StartOnWarmCluster(ctx, spec, sess, sitting.WarmCluster, sitting.WarmKubeconfig); err != nil {
		return false, err
	}
	return true, nil
}
