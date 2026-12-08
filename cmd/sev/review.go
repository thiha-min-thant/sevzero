package main

import (
	"fmt"
	"strings"
	"time"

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
		Short:             "Review a session's recorded shell transcript",
		GroupID:           groupTools,
		ValidArgsFunction: a.completeReviewTargets,
		Long: `review prints the metadata and recorded shell transcript for a session.
Without an argument it opens the most recent session (active or stopped).
With an argument it matches a session ID, a full scenario ID, or a short
scenario name.

By default ANSI escape sequences and script(1) carriage-return noise are
stripped so the transcript reads cleanly. Pass --raw to keep the original
bytes, or --tail N to show only the last N lines.`,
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
			transcript, err := history.LoadTranscript(sess, raw, tail)
			if err != nil {
				return err
			}

			w := a.out
			elapsed := fmtDuration(sess.Elapsed(a.now()))
			limit := fmtDuration(time.Duration(sess.TimeLimit))
			fmt.Fprintf(w, "Session:  %s\n", sess.ID)
			fmt.Fprintf(w, "Scenario: %s\n", sess.ScenarioID)
			fmt.Fprintf(w, "State:    %s\n", sess.State)
			fmt.Fprintf(w, "Started:  %s\n", sess.StartedAt.Local().Format("2006-01-02 15:04:05"))
			if sess.TimeLimit > 0 {
				fmt.Fprintf(w, "Elapsed:  %s (limit %s)\n", elapsed, limit)
			} else {
				fmt.Fprintf(w, "Elapsed:  %s\n", elapsed)
			}
			fmt.Fprintf(w, "Hints:    %d\n", sess.HintsUsed)
			fmt.Fprintln(w, "---")
			fmt.Fprint(w, transcript)
			if !strings.HasSuffix(transcript, "\n") {
				fmt.Fprintln(w)
			}
			return nil
		},
	}
	cmd.Flags().IntVar(&tail, "tail", 0, "show only the last N lines of the transcript")
	cmd.Flags().BoolVar(&raw, "raw", false, "print raw transcript bytes without stripping ANSI escape sequences")
	return cmd
}
