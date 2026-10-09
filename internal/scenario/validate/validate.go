// Package validate runs the loop every scenario must survive before it is
// accepted: start, check must fail, solution must succeed, check must pass,
// stop. CI runs it for every scenario in the repository. For a ctf scenario
// the flag solution.sh prints on its last line is what the final check is
// given, so the loop proves the flag can be found and is accepted.
package validate

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Step is one stage of the loop and how it went.
type Step struct {
	Name   string
	OK     bool
	Detail string
	Took   time.Duration
}

// Report is the outcome of validating one scenario.
type Report struct {
	ScenarioID string
	SessionID  string
	Steps      []Step
	Passed     bool
}

// Options tunes a run.
type Options struct {
	// Keep leaves the environment running when a step fails so it can be
	// inspected. It is never kept after success.
	Keep bool
	// Out receives one line per step. nil discards them.
	Out io.Writer
}

// ErrFailed is wrapped by every error that means "the scenario did not pass
// validation" as opposed to "validation could not run".
var ErrFailed = errors.New("validation failed")

// Run validates spec with rt, recording the outcome in store. The returned
// error wraps ErrFailed when a step produced the wrong result.
func Run(ctx context.Context, rt runtime.Runtime, store *session.Store, spec *scenario.Spec, opts Options) (*Report, error) {
	out := opts.Out
	if out == nil {
		out = io.Discard
	}
	sess, err := store.Create(spec.ID, spec.Track, spec.Duration())
	if err != nil {
		return nil, err
	}
	rep := &Report{ScenarioID: spec.ID, SessionID: sess.ID}
	fmt.Fprintf(out, "validate %s (session %s)\n", spec.ID, sess.ID)

	var failure error
	fail := func(step, format string, args ...any) {
		failure = fmt.Errorf("%w: %s: %s", ErrFailed, step, fmt.Sprintf(format, args...))
	}
	step := func(name string, fn func() (string, error)) bool {
		started := time.Now()
		detail, err := fn()
		s := Step{Name: name, OK: err == nil, Detail: detail, Took: time.Since(started).Round(time.Millisecond)}
		rep.Steps = append(rep.Steps, s)
		if err != nil {
			fmt.Fprintf(out, "  %-14s FAIL (%s)\n", name, s.Took)
			for _, line := range strings.Split(strings.TrimSpace(err.Error()), "\n") {
				fmt.Fprintf(out, "      %s\n", line)
			}
			if failure == nil {
				failure = err
			}
			return false
		}
		fmt.Fprintf(out, "  %-14s ok   (%s)\n", name, s.Took)
		return true
	}

	started := step("start", func() (string, error) {
		if err := rt.Start(ctx, spec, sess); err != nil {
			return "", fmt.Errorf("%w: start: %v", ErrFailed, err)
		}
		return "", store.Save(sess)
	})

	stopped := false
	stop := func() {
		if stopped {
			return
		}
		stopped = true
		step("stop", func() (string, error) {
			if err := rt.Stop(context.WithoutCancel(ctx), sess); err != nil {
				return "", fmt.Errorf("%w: stop: %v", ErrFailed, err)
			}
			return "", store.Stop(sess)
		})
	}
	defer func() {
		if failure != nil && opts.Keep {
			fmt.Fprintf(out, "  keeping session %s for inspection (sev stop --session %s)\n", sess.ID, sess.ID)
			return
		}
		stop()
		rep.Passed = failure == nil
		passed := rep.Passed
		_ = store.Record(session.Record{
			Event: "validate", SessionID: sess.ID, ScenarioID: spec.ID, Passed: &passed,
			Detail: summarize(rep, failure),
		})
	}()

	if !started {
		return rep, failure
	}

	if !step("check-before", func() (string, error) {
		res, err := rt.Check(ctx, spec, sess, runtime.CheckOptions{})
		if err != nil {
			return res.Output, fmt.Errorf("%w: check.sh could not run before the fix: %v", ErrFailed, err)
		}
		if res.Passed {
			return res.Output, fmt.Errorf("%w: check.sh passed before the fix; the scenario is not broken or the check is too weak:\n%s", ErrFailed, res.Output)
		}
		return res.Output, nil
	}) {
		return rep, failure
	}

	var after runtime.CheckOptions
	if !step("solution", func() (string, error) {
		res, err := runtime.RunScript(ctx, rt, spec, sess, scenario.FileSolution, "solution", runtime.SolutionTimeout)
		if err != nil {
			return "", fmt.Errorf("%w: solution.sh could not run: %v", ErrFailed, err)
		}
		if res.ExitCode != 0 {
			return res.Output(), fmt.Errorf("%w: solution.sh exited %d:\n%s", ErrFailed, res.ExitCode, res.Output())
		}
		if spec.Type == scenario.TypeCTF {
			flag := LastLine(res.Stdout)
			if !scenario.FlagPattern.MatchString(flag) {
				return res.Output(), fmt.Errorf("%w: solution.sh of a ctf scenario must print the flag as its last line, got %q:\n%s", ErrFailed, flag, res.Output())
			}
			after.Flag = flag
		}
		return res.Output(), nil
	}) {
		return rep, failure
	}

	if !step("check-after", func() (string, error) {
		res, err := rt.Check(ctx, spec, sess, after)
		if err != nil {
			return res.Output, fmt.Errorf("%w: check.sh could not run after the fix: %v", ErrFailed, err)
		}
		if !res.Passed {
			return res.Output, fmt.Errorf("%w: check.sh still fails after solution.sh:\n%s", ErrFailed, res.Output)
		}
		return res.Output, nil
	}) {
		return rep, failure
	}

	stop()
	if failure != nil {
		return rep, failure
	}
	fail = nil
	_ = fail
	return rep, nil
}

// LastLine is the last non-empty line of s, trimmed: where a ctf
// solution.sh leaves the flag it found.
func LastLine(s string) string {
	lines := strings.Split(s, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if l := strings.TrimSpace(lines[i]); l != "" {
			return l
		}
	}
	return ""
}

func summarize(rep *Report, failure error) string {
	if failure == nil {
		return "all steps passed"
	}
	for _, s := range rep.Steps {
		if !s.OK {
			return "failed at " + s.Name
		}
	}
	return failure.Error()
}
