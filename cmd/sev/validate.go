package main

import (
	"errors"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/scenario/validate"
)

func newValidateCmd(a *app) *cobra.Command {
	var (
		all            bool
		keep           bool
		since          string
		list           bool
		runtimeFilter  string
		excludeRuntime string
	)
	cmd := &cobra.Command{
		Use:               "validate <scenario> | --all | --since <revision>",
		Short:             "Prove a scenario works: start, check fails, solution, check passes, stop",
		GroupID:           groupTools,
		ValidArgsFunction: a.completeScenarios,
		Long: `validate runs the loop every scenario must survive. It exits 1 when any
step deviates (check.sh passing too early, solution.sh failing, check.sh
not passing afterwards, teardown failing) and 2 when validation could not
run at all, for example because Docker or kind is unavailable.

--since validates what a change can affect instead of everything: the
scenarios whose own files differ from the git revision (the working tree
counts, committed or not), the scenarios that install an add-on that
differs, and every scenario when the difference reaches what runs them all
(Go code, go.mod, the workflow, or a path the rules do not know). It says
why on standard error. --list prints the scenarios that would be validated,
one id per line, and stops; CI deals that list over its runners.`,
		Example: `  sev validate k8s/workloads/stuck-rollout
  sev validate --since origin/main          # before a push
  sev validate --since origin/main --list   # what would that run?`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()

			var specs []*scenario.Spec
			failed := 0
			switch {
			case since != "" && !all && len(args) == 0:
				if err := a.requireScenariosDir(); err != nil {
					return err
				}
				found, err := scenario.Discover(a.opts.scenariosDir)
				if err != nil {
					fmt.Fprintf(a.err, "some scenarios failed to load:\n%v\n", err)
					failed++
				}
				specs, err = a.affectedSince(ctx, since, found)
				if err != nil {
					return err
				}
			case all && since == "" && len(args) == 0:
				if err := a.requireScenariosDir(); err != nil {
					return err
				}
				found, err := scenario.Discover(a.opts.scenariosDir)
				if err != nil {
					fmt.Fprintf(a.err, "some scenarios failed to load:\n%v\n", err)
					failed++
				}
				specs = found
				if len(specs) == 0 && failed == 0 {
					return fmt.Errorf("no scenarios under %s", a.opts.scenariosDir)
				}
			case !all && since == "" && len(args) == 1:
				spec, err := a.findScenario(args[0])
				if err != nil {
					return err
				}
				specs = []*scenario.Spec{spec}
			default:
				return errors.New("pass exactly one of: a scenario, --all, --since <revision>")
			}

			if runtimeFilter != "" || excludeRuntime != "" {
				var filtered []*scenario.Spec
				for _, spec := range specs {
					eff := spec.EffectiveRuntime()
					if runtimeFilter != "" && eff != runtimeFilter {
						continue
					}
					if excludeRuntime != "" && eff == excludeRuntime {
						continue
					}
					filtered = append(filtered, spec)
				}
				specs = filtered
			}

			if list {
				for _, spec := range specs {
					fmt.Fprintln(a.out, spec.ID)
				}
				if failed > 0 {
					return &exitError{code: exitCodeFail, msg: "a scenario that does not load cannot be validated"}
				}
				return nil
			}

			store := a.store()
			for _, spec := range specs {
				rt, release, err := a.runtimeFor(ctx, runtimeKeyForSpec(spec))
				if err != nil {
					return fmt.Errorf("%s: %w", spec.ID, err)
				}
				rep, err := validate.Run(ctx, rt, store, spec, validate.Options{Keep: keep, Out: a.out})
				release()
				switch {
				case err == nil:
					fmt.Fprintf(a.out, "PASS %s\n\n", spec.ID)
				case errors.Is(err, validate.ErrFailed):
					fmt.Fprintf(a.out, "FAIL %s: %v\n\n", spec.ID, err)
					failed++
				default:
					return fmt.Errorf("%s: %w", spec.ID, err)
				}
				_ = rep
				if ctx.Err() != nil {
					return ctx.Err()
				}
			}
			if failed > 0 {
				return &exitError{code: exitCodeFail, msg: fmt.Sprintf("%d scenario(s) failed validation", failed)}
			}
			fmt.Fprintf(a.out, "%d scenario(s) validated\n", len(specs))
			return nil
		},
	}
	cmd.Flags().BoolVar(&all, "all", false, "validate every scenario under --scenarios")
	cmd.Flags().BoolVar(&keep, "keep", false, "leave a failing environment running for inspection")
	cmd.Flags().StringVar(&since, "since", "", "validate what the changes since this git revision can affect")
	cmd.Flags().BoolVar(&list, "list", false, "print the scenarios that would be validated, one id per line, and stop")
	cmd.Flags().StringVar(&runtimeFilter, "runtime", "", "limit validation to one runtime backend (docker, kind, vm)")
	cmd.Flags().StringVar(&excludeRuntime, "exclude-runtime", "", "skip scenarios using this runtime backend (docker, kind, vm)")
	return cmd
}
