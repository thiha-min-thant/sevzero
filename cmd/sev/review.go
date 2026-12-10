package main

import (
	"fmt"
	"strings"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/history"
)

func newReviewCmd(a *app) *cobra.Command {
	var (
		tail int
		raw  bool
	)
	cmd := &cobra.Command{
		Use:               "review [<session-id|scenario>]",
		Short:             "Review a session's post-mortem summary and recorded shell transcript",
		GroupID:           groupTools,
		ValidArgsFunction: a.completeReviewTargets,
		Long: `review prints a concise post-mortem summary (outcome, elapsed time, hints,
approximate command count, and top diagnostic/fix commands) followed by the
recorded shell transcript for a session.
Without an argument it opens the most recent session (active or stopped).
With an argument it matches a session ID, a full scenario ID, or a short
scenario name.

By default ANSI escape sequences and script(1) carriage-return noise are
stripped so the transcript reads cleanly. Pass --raw to omit the post-mortem
summary header and print the original raw transcript bytes, or --tail N to
show only the last N lines of the transcript.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if tail < 0 {
				return fmt.Errorf("--tail must be >= 0 (got %d)", tail)
			}
			ref := ""
			if len(args) > 0 {
				ref = args[0]
			}
			sess, err := history.ResolveSession(a.store(), ref)
			if err != nil {
				return err
			}

			w := a.out
			if raw {
				transcript, err := history.LoadTranscript(sess, true, tail)
				if err != nil {
					return err
				}
				fmt.Fprint(w, transcript)
				if !strings.HasSuffix(transcript, "\n") {
					fmt.Fprintln(w)
				}
				return nil
			}

			fullCleaned, err := history.LoadTranscript(sess, false, 0)
			if err != nil {
				return err
			}
			records, err := a.store().Records()
			if err != nil {
				return err
			}
			pm := history.BuildPostMortem(sess, records, fullCleaned, a.now())
			transcript := history.TailLines(fullCleaned, tail)

			fmt.Fprintln(w, "Post-mortem summary")
			fmt.Fprintf(w, "Session:  %s\n", pm.SessionID)
			fmt.Fprintf(w, "Scenario: %s\n", pm.ScenarioID)
			fmt.Fprintf(w, "Outcome:  %s\n", pm.Outcome)
			fmt.Fprintf(w, "State:    %s\n", pm.State)
			fmt.Fprintf(w, "Started:  %s\n", pm.StartedAt.Local().Format("2006-01-02 15:04:05"))
			if pm.TimeLimit > 0 {
				fmt.Fprintf(w, "Elapsed:  %s (limit %s)\n", fmtDuration(pm.Elapsed), fmtDuration(pm.TimeLimit))
			} else {
				fmt.Fprintf(w, "Elapsed:  %s\n", fmtDuration(pm.Elapsed))
			}
			fmt.Fprintf(w, "Hints:    %d\n", pm.HintsUsed)
			fmt.Fprintf(w, "Commands: %s\n", history.FormatCommandSummary(pm.CommandCount, pm.TopCommands))
			fmt.Fprintln(w, "---")
			fmt.Fprint(w, transcript)
			if !strings.HasSuffix(transcript, "\n") {
				fmt.Fprintln(w)
			}
			return nil
		},
	}
	cmd.Flags().IntVar(&tail, "tail", 0, "show only the last N lines of the transcript")
	cmd.Flags().BoolVar(&raw, "raw", false, "print raw transcript bytes without the post-mortem summary or ANSI stripping")
	return cmd
}
