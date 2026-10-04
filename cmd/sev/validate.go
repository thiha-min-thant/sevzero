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
		all  bool
		keep bool
	)
	cmd := &cobra.Command{
		Use:   "validate <scenario> | --all",
		Short: "Prove a scenario works: start, check fails, solution, check passes, stop",
		Long: `validate runs the loop every scenario must survive. It exits 1 when any
step deviates (check.sh passing too early, solution.sh failing, check.sh
not passing afterwards, teardown failing) and 2 when validation could not
run at all, for example because Docker or kind is unavailable.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext()
			defer cancel()

			var specs []*scenario.Spec
			failed := 0
			switch {
			case all && len(args) == 0:
				found, err := scenario.Discover(a.opts.scenariosDir)
				if err != nil {
					fmt.Fprintf(a.err, "some scenarios failed to load:\n%v\n", err)
					failed++
				}
				specs = found
				if len(specs) == 0 && failed == 0 {
					return fmt.Errorf("no scenarios under %s", a.opts.scenariosDir)
				}
			case !all && len(args) == 1:
				spec, err := a.findScenario(args[0])
				if err != nil {
					return err
				}
				specs = []*scenario.Spec{spec}
			default:
				return errors.New("pass exactly one scenario or --all")
			}

			store := a.store()
			for _, spec := range specs {
				rt, release, err := a.runtimeFor(ctx, spec.Track)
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
	return cmd
}
