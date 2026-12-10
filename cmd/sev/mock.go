package main

import (
	"context"
	"fmt"
	"math/rand"
	"sort"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/mock"
	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/runtime/kind"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newMockCmd(a *app) *cobra.Command {
	var (
		minutes   int
		questions int
		seed      int64
		end       bool
		short     bool
		warm      bool
	)
	cmd := &cobra.Command{
		Use:               "mock [kcna|kcsa|cka|ckad|cks|ckne|lfcs|interview]",
		Short:             "Sit a timed mock exam or mixed interview drill",
		GroupID:           groupExams,
		ValidArgsFunction: a.completeMockTargets,
		Long: `mock rehearses the pace of an exam or timed interview drill, not just its topics.

For a multiple-choice exam (kcna, kcsa) it asks a paper of questions drawn by
domain weight, under one clock, and says nothing about any answer until the
paper is handed in. Then it prints the score, the domains, and every wrong
answer with the reason and the page of the documentation that settles it.

For a hands-on exam (cka, ckad, cks, ckne, lfcs) it draws a playlist of scenarios by
domain weight whose time limits fill nine tenths of the sitting (the rest is
for clusters starting) and starts the clock.

For a mixed interview drill (interview) it draws a balanced playlist of Linux
and Kubernetes hands-on scenarios (fix and task, preferring incident-response
scenarios across distinct failure domains) under a 60-minute default clock.

Pass --short to prefer shorter scenarios (<= 15m) so a sitting packs more
tasks while keeping balance. Pass --warm to reuse one shared single-node kind
cluster across compatible Kubernetes scenarios (multi-node, custom-networking,
control-plane and Linux scenarios still run isolated). Work through the
playlist in any order with sev start, sev check and sev stop, or step through
it with sev mock next. Cluster and setup startup time for scenarios in the
sitting is credited back to the clock. A scenario counts when a check passed
before the clock ran out, in a session started during the sitting, with no
hint taken. sev mock without an argument shows the clock and the state of each
item; sev mock --end closes the sitting early and tears down any warm cluster.

A sitting or interview drill draws only from this repository's material, so it
cannot contain what the repository does not cover (docs/exam-coverage.md lists
exam coverage). Its score measures timed practice on this repository's material
only and is not a prediction of an exam or interview result.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			now := a.now().UTC()
			if len(args) == 0 {
				if short {
					return fmt.Errorf("--short starts a new hands-on sitting; pass an exam such as cka or interview")
				}
				if warm {
					return fmt.Errorf("--warm starts a new hands-on sitting; pass an exam such as cka or interview")
				}
				ctx, cancel := signalContext(cmd.Context())
				defer cancel()
				return a.mockStatus(ctx, now, end)
			}
			if end {
				return fmt.Errorf("--end closes the sitting on file; run it without an exam")
			}
			if minutes < 0 || questions < 0 {
				return fmt.Errorf("--minutes and --questions cannot be negative")
			}
			if strings.EqualFold(args[0], mock.InterviewID) {
				if questions > 0 {
					return fmt.Errorf("--questions applies to multiple-choice exams only (kcna, kcsa)")
				}
				if minutes == 0 {
					minutes = mock.DefaultInterviewMinutes
				}
				if seed == 0 {
					seed = now.UnixNano()
				}
				rng := rand.New(rand.NewSource(seed))
				ctx, cancel := signalContext(cmd.Context())
				defer cancel()
				return a.mockInterviewStart(ctx, time.Duration(minutes)*time.Minute, seed, rng, now, mock.DrawOptions{Short: short}, warm)
			}
			e, ok := exam.Lookup(args[0])
			if !ok {
				return fmt.Errorf("unknown exam %q (known: %s, %s)", args[0], strings.Join(exam.IDs(), ", "), mock.InterviewID)
			}
			if minutes == 0 {
				minutes = e.Minutes
			}
			if seed == 0 {
				seed = now.UnixNano()
			}
			rng := rand.New(rand.NewSource(seed))
			if e.Format == exam.FormatMultipleChoice {
				if short {
					return fmt.Errorf("--short applies to hands-on exams only (cka, ckad, cks, ckne, lfcs)")
				}
				if warm {
					return fmt.Errorf("--warm applies to hands-on exams only (cka, ckad, cks, ckne, lfcs)")
				}
				return a.mockPaper(e, questions, time.Duration(minutes)*time.Minute, rng)
			}
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.mockStart(ctx, e, time.Duration(minutes)*time.Minute, seed, rng, now, mock.DrawOptions{Short: short}, warm)
		},
	}
	cmd.Flags().IntVar(&minutes, "minutes", 0, "length of the sitting (default: the exam's own length)")
	cmd.Flags().IntVar(&questions, "questions", 0, "questions on a multiple-choice paper (default: the exam's own number, or the whole bank if it is smaller)")
	cmd.Flags().Int64Var(&seed, "seed", 0, "fix the draw (0 picks one from the clock)")
	cmd.Flags().BoolVar(&end, "end", false, "close the hands-on sitting on file now and print its result")
	cmd.Flags().BoolVar(&short, "short", false, "prefer shorter scenarios (<= 15m) when drawing a hands-on sitting")
	cmd.Flags().BoolVar(&warm, "warm", false, "reuse one shared single-node kind cluster across compatible scenarios in a hands-on sitting")
	cmd.AddCommand(newMockNextCmd(a))
	return cmd
}

func newMockNextCmd(a *app) *cobra.Command {
	var (
		stopPrevious bool
		noShell      bool
	)
	cmd := &cobra.Command{
		Use:   "next",
		Short: "Start the next unpassed scenario in the active hands-on mock sitting",
		Long: `next checks the active hands-on mock sitting on file, stops any already-passed
mock session that is still running (or any active mock session with
--stop-previous), and starts the next unpassed scenario in playlist order.
Cluster and setup startup time is credited back to the sitting's clock.

When every scenario has passed or the clock has expired, next prints the
sitting summary instead of starting a new cluster.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.mockNext(ctx, a.now().UTC(), stopPrevious, noShell)
		},
	}
	cmd.Flags().BoolVar(&stopPrevious, "stop-previous", false, "stop any still-running mock scenario session before starting the next one, even if it has not passed")
	cmd.Flags().BoolVar(&noShell, "no-shell", false, "set up the next scenario environment but do not open a shell")
	return cmd
}

// passLine puts a score next to the exam's published pass mark, or says
// that none is published. Either way it is orientation, not a verdict.
func passLine(e *exam.Exam, score float64) string {
	if e.PassMark == 0 {
		return fmt.Sprintf("The Linux Foundation's FAQ for %s states no pass mark.", strings.ToUpper(e.ID))
	}
	side := "below"
	if score >= float64(e.PassMark) {
		side = "at or above"
	}
	return fmt.Sprintf("That is %s the %d%% the real %s asks for.", side, e.PassMark, strings.ToUpper(e.ID))
}

// minutes prints a duration the way time limits are written: 15m, 2h5m.
func minutes(d time.Duration) string {
	m := int(d.Round(time.Minute) / time.Minute)
	if m < 60 {
		return fmt.Sprintf("%dm", m)
	}
	return fmt.Sprintf("%dh%dm", m/60, m%60)
}

const (
	mockCaveat      = "A sitting draws only from what this repository holds; the score says how this sitting went, not what the exam will."
	interviewCaveat = "An interview drill draws only from this repository's material; the score measures timed practice on these scenarios only."
)

func sittingLabel(s *mock.Sitting) string {
	if s.IsInterview() {
		return "interview"
	}
	return strings.ToUpper(s.Exam)
}

func (a *app) mockPaper(e *exam.Exam, count int, length time.Duration, rng *rand.Rand) error {
	if err := a.requireQuizzesDir(); err != nil {
		return err
	}
	bank, err := quiz.LoadExam(a.opts.quizzesDir, e.ID)
	if err != nil {
		return err
	}
	if bank == nil {
		return fmt.Errorf("no question bank for %s under %s (use --quizzes or SEV_QUIZZES)", e.ID, a.opts.quizzesDir)
	}
	if count == 0 {
		count = e.Questions
	}
	paper := mock.Paper(e, bank, count, rng)
	if len(paper) == 0 {
		return fmt.Errorf("the question bank for %s is empty", e.ID)
	}
	fmt.Fprintf(a.out, "%s, mock paper: %d questions, %d minutes, one right answer each.\n", e.Name, len(paper), int(length/time.Minute))
	if len(paper) < count {
		fmt.Fprintf(a.out, "The bank holds %d questions, fewer than the %d asked for: this is the whole bank, and a repeat sitting repeats it.\n", len(bank.Questions), count)
	}
	fmt.Fprintln(a.out, "No answer is marked until the paper is handed in. q hands it in early.")

	store := a.store()
	started := a.now()
	deadline := started.Add(length)
	runID := fmt.Sprintf("mock-%s-%d", e.ID, started.Unix())
	results, err := quiz.Sit(a.out, a.in, paper, rng, func() time.Duration { return deadline.Sub(a.now()) }, func(r quiz.Result) error {
		return store.Record(session.Record{
			Event: "quiz", SessionID: runID, ScenarioID: quiz.RecordID(e.ID, r.Question.ID),
			Passed: boolPtr(r.Correct), Detail: r.Chosen,
		})
	})
	if err != nil {
		return err
	}

	// A question that was not answered is a question that was not right.
	right := 0
	perDomain := map[string][2]int{}
	for _, q := range paper {
		c := perDomain[q.Domain]
		c[1]++
		perDomain[q.Domain] = c
	}
	for _, r := range results {
		if r.Correct {
			right++
			c := perDomain[r.Question.Domain]
			c[0]++
			perDomain[r.Question.Domain] = c
		}
	}
	score := 100 * float64(right) / float64(len(paper))
	elapsed := a.now().Sub(started)
	fmt.Fprintf(a.out, "\nHanded in after %s: %d of %d answered, %d right. Score %.0f%%.\n",
		elapsed.Round(time.Second), len(results), len(paper), right, score)
	for i := range e.Domains {
		d := &e.Domains[i]
		if c, ok := perDomain[d.Slug]; ok {
			fmt.Fprintf(a.out, "  %3d%%  %-45s %d/%d\n", d.Weight, d.Slug, c[0], c[1])
		}
	}
	fmt.Fprintln(a.out, passLine(e, score))
	fmt.Fprintln(a.out, mockCaveat)
	passed := e.PassMark > 0 && score >= float64(e.PassMark)
	if err := store.Record(session.Record{
		Event: "mock", SessionID: runID, ScenarioID: "mock/" + e.ID, Passed: boolPtr(passed),
		Elapsed: session.Duration(elapsed), Detail: fmt.Sprintf("%d/%d right, %.0f%%", right, len(paper), score),
	}); err != nil {
		return err
	}
	if right < len(results) {
		fmt.Fprintln(a.out, "\nThe answers that were wrong:")
		quiz.Review(a.out, results)
	}
	if passed {
		return nil
	}
	return &exitError{code: exitCodeFail}
}

func (a *app) prepareNewSitting(ctx context.Context, now time.Time) ([]*scenario.Spec, error) {
	current, err := mock.Load(a.opts.home)
	if err != nil {
		return nil, err
	}
	if current != nil && current.Running(now) {
		return nil, fmt.Errorf("a %s sitting is running until %s; `sev mock` shows it, `sev mock --end` closes it",
			sittingLabel(current), current.EndsAt().Local().Format("15:04"))
	}
	if current != nil && current.HasWarmCluster() {
		if err := a.teardownWarmCluster(ctx, current); err != nil {
			fmt.Fprintf(a.err, "warning: could not delete previous warm mock cluster: %v\n", err)
		}
	}
	if err := a.requireScenariosDir(); err != nil {
		return nil, err
	}
	specs, err := scenario.Discover(a.opts.scenariosDir)
	if err != nil {
		fmt.Fprintf(a.err, "warning: some scenarios failed to load:\n%v\n", err)
	}
	return specs, nil
}

func (a *app) mockStart(ctx context.Context, e *exam.Exam, length time.Duration, seed int64, rng *rand.Rand, now time.Time, opts mock.DrawOptions, warm bool) error {
	specs, err := a.prepareNewSitting(ctx, now)
	if err != nil {
		return err
	}
	items, without := mock.DrawWithOptions(e, mock.Candidates(e, specs), length, rng, opts)
	if len(items) == 0 {
		return fmt.Errorf("no scenario tagged for %s fits a sitting of %s", e.ID, length)
	}
	sitting := &mock.Sitting{
		Exam: e.ID, Seed: seed, Started: now.Truncate(time.Second), Deadline: now.Add(length).Truncate(time.Second),
		Items: items, Without: without, Warm: warm,
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		return err
	}
	fmt.Fprintf(a.out, "%s, mock sitting: %d scenarios, %d minutes. The clock is running.\n\n", e.Name, len(items), int(length/time.Minute))
	a.printSitting(e, sitting, sitting.Grade(nil), now)
	if warm {
		fmt.Fprintln(a.out, "\nWarm cluster mode: compatible Kubernetes scenarios will share one kind cluster; multi-node, custom-networking, control-plane and Linux scenarios still run isolated.")
	}
	fmt.Fprintln(a.out, "\nAny order: `sev start <scenario>`, work, `sev check`, `sev stop` (or `sev mock next`). A hint voids its scenario.")
	fmt.Fprintln(a.out, "`sev mock` shows the clock; `sev mock --end` closes the sitting early.")
	return nil
}

func (a *app) mockInterviewStart(ctx context.Context, length time.Duration, seed int64, rng *rand.Rand, now time.Time, opts mock.DrawOptions, warm bool) error {
	specs, err := a.prepareNewSitting(ctx, now)
	if err != nil {
		return err
	}
	items := mock.DrawInterview(mock.InterviewCandidates(specs), length, rng, opts)
	if len(items) == 0 {
		return fmt.Errorf("no Linux or Kubernetes hands-on scenario fits an interview drill of %s", length)
	}
	sitting := &mock.Sitting{
		Exam: mock.InterviewID, Seed: seed, Started: now.Truncate(time.Second), Deadline: now.Add(length).Truncate(time.Second),
		Items: items, Warm: warm,
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		return err
	}
	fmt.Fprintf(a.out, "Interview drill: %d scenarios, %d minutes. The clock is running.\n\n", len(items), int(length/time.Minute))
	a.printSitting(nil, sitting, sitting.Grade(nil), now)
	if warm {
		fmt.Fprintln(a.out, "\nWarm cluster mode: compatible Kubernetes scenarios will share one kind cluster; multi-node, custom-networking, control-plane and Linux scenarios still run isolated.")
	}
	fmt.Fprintln(a.out, "\nAny order: `sev start <scenario>`, work, `sev check`, `sev stop` (or `sev mock next`). A hint voids its scenario.")
	fmt.Fprintln(a.out, "`sev mock` shows the clock; `sev mock --end` closes the sitting early.")
	return nil
}

func (a *app) mockNext(ctx context.Context, now time.Time, stopPrevious, noShell bool) error {
	sitting, err := mock.Load(a.opts.home)
	if err != nil {
		return err
	}
	if sitting == nil {
		return fmt.Errorf("there is no sitting on file; `sev mock cka` (or ckad, cks, ckne, lfcs, interview) starts one, `sev mock kcna` asks a paper")
	}
	var e *exam.Exam
	if !sitting.IsInterview() {
		var ok bool
		e, ok = exam.Lookup(sitting.Exam)
		if !ok {
			return fmt.Errorf("the sitting on file is for an unknown exam %q", sitting.Exam)
		}
	}
	if !sitting.Running(now) {
		return a.mockStatus(ctx, now, false)
	}
	store := a.store()
	records, err := store.Records()
	if err != nil {
		return err
	}
	result := sitting.Grade(records)
	nextItem := result.NextUnpassed()
	if nextItem == nil {
		if sitting.IsInterview() {
			fmt.Fprintf(a.out, "All %d scenarios in the interview drill have passed.\n\n", len(result.Outcomes))
			a.printSitting(nil, sitting, result, now)
			fmt.Fprintln(a.out, interviewCaveat)
		} else {
			fmt.Fprintf(a.out, "All %d scenarios in the %s mock sitting have passed.\n\n", len(result.Outcomes), strings.ToUpper(e.ID))
			a.printSitting(e, sitting, result, now)
			fmt.Fprintln(a.out, passLine(e, result.Score))
			fmt.Fprintln(a.out, mockCaveat)
		}
		return nil
	}

	passed := map[string]bool{}
	for _, o := range result.Outcomes {
		if o.Passed {
			passed[o.Item.Scenario] = true
		}
	}
	active, err := store.Active()
	if err != nil {
		return err
	}
	for _, sess := range active {
		if !sitting.Contains(sess.ScenarioID) {
			continue
		}
		if passed[sess.ScenarioID] || stopPrevious {
			if err := a.stopSession(ctx, store, sess); err != nil {
				return fmt.Errorf("stop previous session %s (%s): %w", sess.ID, sess.ScenarioID, err)
			}
			fmt.Fprintf(a.out, "Stopped %s (%s) after %s.\n", sess.ID, sess.ScenarioID, fmtDuration(sess.Elapsed(a.now())))
			continue
		}
		if sess.ScenarioID == nextItem.Scenario {
			return fmt.Errorf("next scenario %s is already running in session %s; use `sev shell` to return, `sev check` to grade, or `sev mock next --stop-previous` to restart", sess.ScenarioID, sess.ID)
		}
	}

	if sitting.IsInterview() {
		fmt.Fprintf(a.out, "Next in interview drill (%s left): %s (%s, %s)\n\n",
			fmtDuration(sitting.Remaining(now)), nextItem.Scenario, nextItem.Domain, minutes(time.Duration(nextItem.Limit)))
	} else {
		fmt.Fprintf(a.out, "Next in %s mock sitting (%s left): %s (%s, %s)\n\n",
			strings.ToUpper(e.ID), fmtDuration(sitting.Remaining(now)), nextItem.Scenario, nextItem.Domain, minutes(time.Duration(nextItem.Limit)))
	}
	return a.startScenario(ctx, nextItem.Scenario, true, noShell)
}

// teardownWarmCluster deletes the sitting's shared warm kind cluster, marks
// any active sessions attached to it as stopped, and clears the warm cluster
// handles on sitting. The caller is responsible for saving sitting.
func (a *app) teardownWarmCluster(ctx context.Context, sitting *mock.Sitting) error {
	if sitting == nil || !sitting.HasWarmCluster() {
		return nil
	}
	clusterName := sitting.WarmCluster
	kubeconfig := sitting.WarmKubeconfig

	rt, release, err := a.runtimeFor(ctx, scenario.TrackK8s)
	if err != nil {
		return fmt.Errorf("delete warm cluster %s: %w", clusterName, err)
	}
	defer release()

	if warmRT, ok := rt.(runtime.WarmClusterRuntime); ok {
		if err := warmRT.DeleteWarmCluster(ctx, clusterName, kubeconfig); err != nil {
			return fmt.Errorf("delete warm cluster %s: %w", clusterName, err)
		}
	}

	store := a.store()
	if active, err := store.Active(); err == nil {
		for _, sess := range active {
			if kind.SharedClusterName(sess) == clusterName {
				if err := store.Stop(sess); err == nil {
					_ = store.Record(session.Record{
						Event: "stop", SessionID: sess.ID, ScenarioID: sess.ScenarioID,
						Elapsed: session.Duration(sess.Elapsed(a.now())),
					})
				}
			}
		}
	}

	sitting.ClearWarmCluster()
	fmt.Fprintf(a.out, "Deleted warm mock cluster %s.\n", clusterName)
	return nil
}

// creditMockStartup credits environment provisioning time to the active
// hands-on mock sitting when scenarioID belongs to its playlist, and prints
// the remaining mock clock.
func (a *app) creditMockStartup(scenarioID string, startBegin, readyAt time.Time) {
	sitting, err := mock.Load(a.opts.home)
	if err != nil {
		fmt.Fprintf(a.err, "warning: could not load mock sitting for startup credit: %v\n", err)
		return
	}
	if sitting == nil || !sitting.Running(startBegin) || !sitting.Contains(scenarioID) {
		return
	}
	elapsed := readyAt.Sub(startBegin).Round(time.Second)
	if elapsed > 0 {
		sitting.CreditStartup(elapsed)
		if err := mock.Save(a.opts.home, sitting); err != nil {
			fmt.Fprintf(a.err, "warning: could not save mock sitting startup credit: %v\n", err)
		}
		fmt.Fprintf(a.out, "Mock sitting (%s): %s left (+%s cluster startup credited, %s total credited).\n",
			sittingLabel(sitting), fmtDuration(sitting.Remaining(readyAt)), fmtDuration(elapsed), fmtDuration(time.Duration(sitting.StartupCredit)))
		return
	}
	fmt.Fprintf(a.out, "Mock sitting (%s): %s left.\n", sittingLabel(sitting), fmtDuration(sitting.Remaining(readyAt)))
}

func (a *app) mockStatus(ctx context.Context, now time.Time, end bool) error {
	sitting, err := mock.Load(a.opts.home)
	if err != nil {
		return err
	}
	if sitting == nil {
		return fmt.Errorf("there is no sitting on file; `sev mock cka` (or ckad, cks, ckne, lfcs, interview) starts one, `sev mock kcna` asks a paper")
	}
	var e *exam.Exam
	if !sitting.IsInterview() {
		var ok bool
		e, ok = exam.Lookup(sitting.Exam)
		if !ok {
			return fmt.Errorf("the sitting on file is for an unknown exam %q", sitting.Exam)
		}
	}
	if end {
		if !sitting.Running(now) {
			if !sitting.HasWarmCluster() {
				return fmt.Errorf("the sitting on file is already over")
			}
			if err := a.teardownWarmCluster(ctx, sitting); err != nil {
				return err
			}
			if err := mock.Save(a.opts.home, sitting); err != nil {
				return err
			}
		} else {
			if sitting.HasWarmCluster() {
				if err := a.teardownWarmCluster(ctx, sitting); err != nil {
					return err
				}
			}
			closed := now.Truncate(time.Second)
			sitting.Ended = &closed
			if err := mock.Save(a.opts.home, sitting); err != nil {
				return err
			}
		}
	}
	records, err := a.store().Records()
	if err != nil {
		return err
	}
	result := sitting.Grade(records)
	a.printSitting(e, sitting, result, now)
	if sitting.Running(now) {
		return nil
	}
	var runID, scenarioID string
	var passed bool
	if sitting.IsInterview() {
		fmt.Fprintln(a.out, interviewCaveat)
		runID = fmt.Sprintf("mock-%s-%d", mock.InterviewID, sitting.Started.Unix())
		scenarioID = "mock/" + mock.InterviewID
		passed = len(result.Outcomes) > 0 && result.Passed() == len(result.Outcomes)
	} else {
		fmt.Fprintln(a.out, passLine(e, result.Score))
		fmt.Fprintln(a.out, mockCaveat)
		runID = fmt.Sprintf("mock-%s-%d", e.ID, sitting.Started.Unix())
		scenarioID = "mock/" + e.ID
		passed = e.PassMark > 0 && result.Score >= float64(e.PassMark)
	}
	// Record the result once: when the sitting is closed by hand, or the
	// first time it is looked at after its deadline.
	for _, r := range records {
		if r.Event == "mock" && r.SessionID == runID {
			return nil
		}
	}
	return a.store().Record(session.Record{
		Event: "mock", SessionID: runID, ScenarioID: scenarioID,
		Passed:  boolPtr(passed),
		Elapsed: session.Duration(sitting.End().Sub(sitting.Started)),
		Detail:  fmt.Sprintf("%d/%d scenarios, %.0f%%", result.Passed(), len(result.Outcomes), result.Score),
	})
}

func (a *app) printSitting(e *exam.Exam, s *mock.Sitting, result mock.Result, now time.Time) {
	w := a.out
	clock := fmt.Sprintf("over since %s", s.End().Local().Format("15:04"))
	if s.Running(now) {
		clock = fmt.Sprintf("%s left, until %s", minutes(s.Remaining(now)), s.EndsAt().Local().Format("15:04"))
	}
	if s.StartupCredit > 0 {
		clock += fmt.Sprintf(" (+%s cluster startup credited)", fmtDuration(time.Duration(s.StartupCredit)))
	}
	if s.IsInterview() {
		fmt.Fprintf(w, "Interview drill, started %s: %s.\n", s.Started.Local().Format("15:04"), clock)
	} else {
		fmt.Fprintf(w, "%s mock sitting, started %s: %s.\n", strings.ToUpper(e.ID), s.Started.Local().Format("15:04"), clock)
	}
	if s.Warm {
		if s.HasWarmCluster() {
			fmt.Fprintf(w, "Warm cluster: %s (active)\n", s.WarmCluster)
		} else if s.Running(now) {
			fmt.Fprintln(w, "Warm cluster: enabled (created on first compatible scenario)")
		}
	}
	tw := tabwriter.NewWriter(w, 2, 4, 2, ' ', 0)
	fmt.Fprintln(tw, "  \tSTATE\tLIMIT\tDOMAIN\tSCENARIO")
	for i, o := range result.Outcomes {
		state := "open"
		switch {
		case o.Passed:
			state = "passed"
		case o.Hinted:
			state = "hint taken"
		case o.Tried:
			state = "not yet"
		}
		fmt.Fprintf(tw, "  %d\t%s\t%s\t%s\t%s\n", i+1, state, minutes(time.Duration(o.Item.Limit)), o.Item.Domain, o.Item.Scenario)
	}
	tw.Flush()
	fmt.Fprintf(w, "Score: %.0f%% of the sitting by time limit (%d of %d scenarios passed).\n", result.Score, result.Passed(), len(result.Outcomes))
	if e != nil && len(s.Without) > 0 {
		missing := 0
		sort.Strings(s.Without)
		for _, slug := range s.Without {
			if d, ok := e.Domain(slug); ok {
				missing += d.Weight
			}
		}
		fmt.Fprintf(w, "Not in this sitting: %s. The repository has no scenario for %d%% of the exam by weight; that time went to the other domains.\n",
			strings.Join(s.Without, ", "), missing)
	}
}
