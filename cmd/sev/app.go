package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"

	"github.com/thiha-min-thant/sevzero/internal/policy"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/runtime/docker"
	"github.com/thiha-min-thant/sevzero/internal/runtime/kind"
	"github.com/thiha-min-thant/sevzero/internal/runtime/vm"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// app wires the global options to the packages a command needs.
type app struct {
	opts *options
	out  io.Writer // normal output
	err  io.Writer // progress and warnings
	in   io.Reader

	// Optional overrides for deterministic unit tests; nil in production.
	clock          func() time.Time
	runtimeFactory func(ctx context.Context, track string) (runtime.Runtime, func(), error)
	doctorProbe    *doctorProber
	initRunner     *initRunner
}

func newApp(opts *options) *app {
	return &app{opts: opts, out: os.Stdout, err: os.Stderr, in: os.Stdin}
}

func (a *app) now() time.Time {
	if a.clock != nil {
		return a.clock()
	}
	return time.Now()
}

// signalContext returns a context derived from parent that is cancelled by
// Ctrl-C or SIGTERM.
func signalContext(parent context.Context) (context.Context, context.CancelFunc) {
	if parent == nil {
		parent = context.Background()
	}
	return signal.NotifyContext(parent, os.Interrupt, syscall.SIGTERM)
}

func (a *app) store() *session.Store {
	return session.NewStore(a.opts.home)
}

func (a *app) requireScenariosDir() error {
	info, err := os.Stat(a.opts.scenariosDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("scenarios directory %q not found; run 'sev init', run sev from a sevzero checkout, or set --scenarios / SEV_SCENARIOS", a.opts.scenariosDir)
		}
		return fmt.Errorf("scenarios directory %q: %w", a.opts.scenariosDir, err)
	}
	if !info.IsDir() {
		return fmt.Errorf("scenarios path %q is not a directory; set --scenarios or SEV_SCENARIOS to a sevzero scenarios directory", a.opts.scenariosDir)
	}
	return nil
}

func (a *app) requireQuizzesDir() error {
	info, err := os.Stat(a.opts.quizzesDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("quizzes directory %q not found; run 'sev init', run sev from a sevzero checkout, or set --quizzes / SEV_QUIZZES", a.opts.quizzesDir)
		}
		return fmt.Errorf("quizzes directory %q: %w", a.opts.quizzesDir, err)
	}
	if !info.IsDir() {
		return fmt.Errorf("quizzes path %q is not a directory; set --quizzes or SEV_QUIZZES to a sevzero quizzes directory", a.opts.quizzesDir)
	}
	return nil
}

func (a *app) findScenario(ref string) (*scenario.Spec, error) {
	trimmed := strings.TrimSpace(strings.TrimSuffix(ref, "/"))
	if trimmed != "" {
		if info, err := os.Stat(filepath.Join(trimmed, scenario.FileSpec)); err == nil && !info.IsDir() {
			return scenario.Find(a.opts.scenariosDir, ref)
		}
	}
	if err := a.requireScenariosDir(); err != nil {
		return nil, err
	}
	return scenario.Find(a.opts.scenariosDir, ref)
}

// scenarioFor loads the scenario a session was started from.
func (a *app) scenarioFor(sess *session.Session) (*scenario.Spec, error) {
	spec, err := a.findScenario(sess.ScenarioID)
	if err != nil {
		return nil, fmt.Errorf("session %s was started from %s, which cannot be loaded now (use --scenarios to point at the right directory): %w", sess.ID, sess.ScenarioID, err)
	}
	return spec, nil
}

// runtimeKeyForSpec returns the runtime lookup key for a scenario spec.
func runtimeKeyForSpec(spec *scenario.Spec) string {
	if spec.EffectiveRuntime() == scenario.RuntimeVM {
		return scenario.RuntimeVM
	}
	return spec.Track
}

// runtimeKeyForSession returns the runtime lookup key for an existing session.
func runtimeKeyForSession(sess *session.Session) string {
	if sess.Runtime["driver"] == scenario.RuntimeVM {
		return scenario.RuntimeVM
	}
	return sess.Track
}

// runtimeFor picks the runtime for a track or runtime key. The returned func releases it.
func (a *app) runtimeFor(ctx context.Context, track string) (runtime.Runtime, func(), error) {
	if a.runtimeFactory != nil {
		return a.runtimeFactory(ctx, track)
	}
	switch track {
	case scenario.TrackLinux, scenario.RuntimeDocker:
		rt, err := docker.New(ctx, docker.Options{Out: a.err, Stdin: a.in, Stdout: a.out, Stderr: a.err})
		if err != nil {
			return nil, nil, err
		}
		return rt, func() { _ = rt.Close() }, nil
	case scenario.TrackK8s, scenario.RuntimeKind:
		rt, err := kind.New(ctx, kind.Options{Out: a.err, Stdin: a.in, Stdout: a.out, Stderr: a.err})
		if err != nil {
			return nil, nil, err
		}
		return rt, func() {}, nil
	case scenario.RuntimeVM:
		rt, err := vm.New(ctx, vm.Options{Out: a.err, Stdin: a.in, Stdout: a.out, Stderr: a.err})
		if err != nil {
			return nil, nil, err
		}
		return rt, func() {}, nil
	default:
		return nil, nil, fmt.Errorf("unknown track %q", track)
	}
}

// resolveSession applies the shared --session / scenario-argument rules.
func (a *app) resolveSession(sessionID string, args []string) (*session.Session, error) {
	ref := ""
	if len(args) > 0 {
		ref = args[0]
	}
	return a.store().Resolve(sessionID, ref)
}

// printBrief shows the scenario the way the user sees it before starting.
func (a *app) printBrief(spec *scenario.Spec) {
	w := a.out
	fmt.Fprintf(w, "%s  (%s)\n", spec.Title, spec.ID)
	fmt.Fprintf(w, "Level: %s   Time limit: %s   Type: %s\n\n", spec.Level, spec.TimeLimit, spec.Type)
	fmt.Fprintln(w, strings.TrimSpace(spec.Description))
	fmt.Fprintln(w)
	if spec.Type == scenario.TypeCTF {
		fmt.Fprintln(w, "This is a capture-the-flag scenario: find the flag (it looks like")
		fmt.Fprintln(w, "sev{0123456789abcdef} and is different in every session) and submit it with")
		fmt.Fprintln(w, "`sev check --flag sev{...}`. The brief says what must stay intact.")
		fmt.Fprintln(w)
	}
	if spec.Type == scenario.TypeTask {
		fmt.Fprintln(w, "This is a build task: nothing is broken. Create or change what the brief")
		fmt.Fprintln(w, "asks for, with the names it gives; `sev check` grades the result by how it")
		fmt.Fprintln(w, "behaves, and what the brief says to leave alone has to stay as it is.")
		fmt.Fprintln(w)
	}
	if spec.Type == scenario.TypeGuided {
		fmt.Fprintf(w, "This is a guided walkthrough (%d steps): work through each step in order\n", len(spec.Steps))
		fmt.Fprintln(w, "and run `sev check` to verify progress and reveal the next step.")
		fmt.Fprintln(w)
	}
	switch spec.EffectiveRuntime() {
	case scenario.RuntimeVM:
		fmt.Fprintln(w, "This scenario runs in a disposable Lima Linux VM with no host mounts,")
		fmt.Fprintln(w, "no SSH agent forwarding, and no automatic host port forwarding; the VM")
		fmt.Fprintln(w, "and any extra disks are deleted on `sev stop`.")
		privs := spec.PrivilegeList()
		if len(privs) == 0 {
			fmt.Fprintln(w, "Extra privileges requested by this scenario: none")
		} else {
			fmt.Fprintln(w, "Extra privileges requested by this scenario:")
			for _, p := range privs {
				fmt.Fprintf(w, "  - %s\n", p.Describe())
			}
		}
	case scenario.RuntimeDocker:
		fmt.Fprintln(w, "Sandbox baseline:")
		for _, line := range policy.Baseline() {
			fmt.Fprintf(w, "  - %s\n", line)
		}
		privs := spec.PrivilegeList()
		if len(privs) == 0 {
			fmt.Fprintln(w, "Extra privileges requested by this scenario: none")
		} else {
			fmt.Fprintln(w, "Extra privileges requested by this scenario:")
			for _, p := range privs {
				fmt.Fprintf(w, "  - %s\n", p.Describe())
			}
		}
	case scenario.RuntimeKind:
		fmt.Fprintln(w, "This scenario creates a throwaway kind cluster. kind runs the node as a")
		fmt.Fprintln(w, "privileged Docker container by design; sev uses kind's defaults unchanged")
		fmt.Fprintln(w, "and deletes the cluster on `sev stop`. The cluster gets its own kubeconfig")
		fmt.Fprintf(w, "under %s; your ~/.kube/config is never read or written.\n", a.opts.home)
	}
	fmt.Fprintln(w)
}

// confirm asks a yes/no question on the terminal. Without a terminal it
// refuses, so scripts must pass --yes explicitly.
func (a *app) confirm(prompt string) (bool, error) {
	f, ok := a.in.(*os.File)
	if !ok || !term.IsTerminal(int(f.Fd())) {
		return false, errors.New("confirmation needed but stdin is not a terminal; pass --yes to accept")
	}
	fmt.Fprintf(a.out, "%s [y/N] ", prompt)
	line, err := bufio.NewReader(a.in).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	answer := strings.ToLower(strings.TrimSpace(line))
	return answer == "y" || answer == "yes", nil
}

// runShell attaches the user's terminal to the session and records a transcript.
func (a *app) runShell(ctx context.Context, rt runtime.Runtime, spec *scenario.Spec, sess *session.Session) error {
	return a.attachShell(spec, sess, func(transcript io.Writer) error {
		return rt.Shell(ctx, sess, transcript)
	})
}

// runNodeShell attaches the user's terminal directly to a Kubernetes cluster
// node container and records a transcript.
func (a *app) runNodeShell(ctx context.Context, ns runtime.NodeSheller, spec *scenario.Spec, sess *session.Session, node string) error {
	return a.attachShell(spec, sess, func(transcript io.Writer) error {
		return ns.NodeShell(ctx, sess, node, transcript)
	})
}

func (a *app) attachShell(spec *scenario.Spec, sess *session.Session, run func(transcript io.Writer) error) error {
	var transcript io.Writer
	tr, err := session.OpenTranscript(sess.TranscriptPath())
	if err != nil {
		fmt.Fprintf(a.err, "warning: no transcript will be kept: %v\n", err)
	} else {
		transcript = tr
		defer func() {
			if err := tr.Close(); err != nil {
				fmt.Fprintf(a.err, "warning: close transcript: %v\n", err)
			}
		}()
	}
	now := a.now()
	if sess.Expired(now) {
		fmt.Fprintf(a.err, "Attaching to %s. The time limit (%s) has passed; you can keep going.\n", sess.ID, spec0(sess))
	} else {
		fmt.Fprintf(a.err, "Attaching to %s. Time remaining: %s. Type `exit` to detach.\n", sess.ID, fmtDuration(sess.Remaining(now)))
	}
	if err := run(transcript); err != nil {
		return err
	}
	switch spec.Type {
	case scenario.TypeCTF:
		fmt.Fprintf(a.err, "\nDetached from %s. `sev check --flag sev{...}` submits the flag, `sev shell` returns, `sev stop` tears it down.\n", sess.ID)
	case scenario.TypeTask:
		fmt.Fprintf(a.err, "\nDetached from %s. `sev check` grades what you built, `sev shell` returns, `sev stop` tears it down.\n", sess.ID)
	case scenario.TypeGuided:
		fmt.Fprintf(a.err, "\nDetached from %s. `sev check` checks step progress, `sev shell` returns, `sev stop` tears it down.\n", sess.ID)
	default:
		fmt.Fprintf(a.err, "\nDetached from %s. `sev check` grades it, `sev shell` returns, `sev stop` tears it down.\n", sess.ID)
	}
	return nil
}

func spec0(sess *session.Session) string {
	return fmtDuration(time.Duration(sess.TimeLimit))
}

func fmtDuration(d time.Duration) string {
	d = d.Round(time.Second)
	if d >= time.Hour {
		return fmt.Sprintf("%dh%02dm", int(d.Hours()), int(d.Minutes())%60)
	}
	if d >= time.Minute {
		return fmt.Sprintf("%dm%02ds", int(d.Minutes()), int(d.Seconds())%60)
	}
	return fmt.Sprintf("%ds", int(d.Seconds()))
}

func boolPtr(b bool) *bool { return &b }
