// Package runtime defines how sev talks to an environment, whatever it is
// made of. The Docker runtime (internal/runtime/docker) runs Linux
// scenarios in a hardened container; the kind runtime (internal/runtime/kind)
// runs Kubernetes scenarios in a throwaway cluster.
package runtime

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/grader"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Script timeouts.
const (
	SetupTimeoutLinux = 2 * time.Minute
	SetupTimeoutK8s   = 5 * time.Minute
	SetupTimeoutVM    = 5 * time.Minute
	CheckTimeout      = 2 * time.Minute
	SolutionTimeout   = 6 * time.Minute
)

// Runtime provisions, drives and tears down one scenario environment.
type Runtime interface {
	// Name identifies the runtime, e.g. "docker" or "kind".
	Name() string
	// Start provisions the environment for spec and runs its setup.sh.
	// Runtime handles are stored on sess.
	Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error
	// Exec runs a script non-interactively inside the environment. The
	// script is streamed over stdin and never written into the environment.
	Exec(ctx context.Context, sess *session.Session, script []byte, opts ExecOptions) (ExecResult, error)
	// Shell attaches an interactive shell to the environment, copying
	// everything shown to the user into transcript as well.
	Shell(ctx context.Context, sess *session.Session, transcript io.Writer) error
	// Check runs check.sh and reports the verdict. opts carries the flag a
	// ctf scenario is graded on.
	Check(ctx context.Context, spec *scenario.Spec, sess *session.Session, opts CheckOptions) (CheckResult, error)
	// Stop tears the environment down. It is safe to call more than once.
	Stop(ctx context.Context, sess *session.Session) error
}

// NodeSheller is an optional interface implemented by runtimes that can
// attach an interactive shell directly to one of the session's cluster
// nodes (for example, kind node containers).
type NodeSheller interface {
	NodeShell(ctx context.Context, sess *session.Session, node string, transcript io.Writer) error
}

// WarmClusterRuntime is an optional interface implemented by runtimes that can
// manage a long-lived shared cluster for warm mock sittings.
type WarmClusterRuntime interface {
	// CreateWarmCluster provisions a shared single-node cluster with its own
	// private kubeconfig at kubeconfig.
	CreateWarmCluster(ctx context.Context, name, kubeconfig string) error
	// DeleteWarmCluster tears down a shared warm cluster and removes its
	// private kubeconfig and cache. It is safe to call more than once.
	DeleteWarmCluster(ctx context.Context, name, kubeconfig string) error
	// StartOnWarmCluster resets non-system namespaces on the warm cluster,
	// attaches sess to it (marking it as shared so Stop cleans namespaces
	// instead of deleting the cluster), and runs spec's setup.sh.
	StartOnWarmCluster(ctx context.Context, spec *scenario.Spec, sess *session.Session, clusterName, kubeconfig string) error
}

// ExecOptions controls a script run.
type ExecOptions struct {
	// Label names the script in errors and logs: "setup", "check", "solution".
	Label string
	// Env holds extra KEY=VALUE pairs on top of the standard SEV_* variables.
	Env []string
	// Timeout bounds the run. Zero means the runtime's default.
	Timeout time.Duration
}

// ExecResult is what a script produced.
type ExecResult struct {
	ExitCode int
	Stdout   string
	Stderr   string
}

// Output returns stdout and stderr together, trimmed.
func (r ExecResult) Output() string {
	return strings.TrimSpace(r.Stdout + r.Stderr)
}

// CheckOptions is what the user hands to a check.
type CheckOptions struct {
	// Flag is the flag submitted for a ctf scenario, empty when none was.
	// check.sh receives it as SEV_FLAG and decides whether it is right.
	Flag string
}

// CheckResult is the verdict of check.sh.
type CheckResult struct {
	Passed  bool
	Output  string
	Elapsed time.Duration
	Expired bool
}

// ErrNotRunning is returned when a session's environment no longer exists.
var ErrNotRunning = errors.New("environment is not running")

// BaseEnv returns the SEV_* variables every script receives.
func BaseEnv(spec *scenario.Spec, sess *session.Session) []string {
	return []string{
		"SEV_SCENARIO_ID=" + spec.ID,
		"SEV_SESSION_ID=" + sess.ID,
		"SEV_NONCE=" + sess.Nonce,
	}
}

type runtimeGraderExec struct {
	rt   Runtime
	sess *session.Session
}

func (e runtimeGraderExec) Exec(ctx context.Context, script []byte, env []string) (int, string, string, error) {
	res, err := e.rt.Exec(ctx, e.sess, script, ExecOptions{Label: "check", Env: env, Timeout: CheckTimeout})
	if err != nil {
		return 0, "", "", err
	}
	return res.ExitCode, res.Stdout, res.Stderr, nil
}

// RunCheck grades a scenario using checks.yaml (declarative Go grader),
// check.sh, or both when both files are present. Exit codes for check.sh map
// to a verdict: 0 passes, 1 fails, anything else is an error. Runtimes
// implement Check with it so the contract is identical everywhere.
//
// For a ctf scenario the submitted flag travels as SEV_FLAG, empty when none
// was submitted so the check can still grade collateral and say that a flag is
// due. A fix scenario has no flag to take.
func RunCheck(ctx context.Context, rt Runtime, spec *scenario.Spec, sess *session.Session, opts CheckOptions) (CheckResult, error) {
	env, err := CheckEnv(spec, sess, opts)
	if err != nil {
		return CheckResult{}, err
	}

	hasChecksYAML := spec.HasFile(scenario.FileChecks)
	hasCheckScript := spec.HasFile(scenario.FileCheck)
	if !hasChecksYAML && !hasCheckScript {
		_, err := spec.Script(scenario.FileCheck)
		return CheckResult{}, err
	}

	var (
		outputs []string
		passed  = true
	)

	if hasChecksYAML {
		suite, err := grader.Load(spec.Path(scenario.FileChecks))
		if err != nil {
			return CheckResult{}, fmt.Errorf("load %s: %w", scenario.FileChecks, err)
		}
		gres, err := suite.Run(ctx, runtimeGraderExec{rt: rt, sess: sess}, env)
		if err != nil {
			return CheckResult{}, fmt.Errorf("run %s: %w", scenario.FileChecks, err)
		}
		if gres.Output != "" {
			outputs = append(outputs, gres.Output)
		}
		if !gres.Passed {
			passed = false
		}
	}

	if hasCheckScript {
		script, err := spec.Script(scenario.FileCheck)
		if err != nil {
			return CheckResult{}, err
		}
		res, err := rt.Exec(ctx, sess, script, ExecOptions{Label: "check", Env: env, Timeout: CheckTimeout})
		if err != nil {
			return CheckResult{}, fmt.Errorf("run check.sh: %w", err)
		}
		scriptOut := res.Output()
		if scriptOut != "" {
			outputs = append(outputs, scriptOut)
		}
		switch res.ExitCode {
		case 0:
		case 1:
			passed = false
		default:
			now := time.Now()
			out := CheckResult{Output: strings.Join(outputs, "\n"), Elapsed: sess.Elapsed(now), Expired: sess.Expired(now)}
			return out, fmt.Errorf("check.sh exited %d instead of 0 (pass) or 1 (fail):\n%s", res.ExitCode, scriptOut)
		}
	}

	now := time.Now()
	return CheckResult{
		Passed:  passed,
		Output:  strings.Join(outputs, "\n"),
		Elapsed: sess.Elapsed(now),
		Expired: sess.Expired(now),
	}, nil
}

// CheckEnv is BaseEnv plus SEV_FLAG for a ctf scenario. It rejects a flag
// on a scenario that has none to capture, and a flag that is not shaped like
// one, before anything runs.
func CheckEnv(spec *scenario.Spec, sess *session.Session, opts CheckOptions) ([]string, error) {
	flag := strings.TrimSpace(opts.Flag)
	env := BaseEnv(spec, sess)
	if spec.Type != scenario.TypeCTF {
		if flag != "" {
			return nil, fmt.Errorf("%s is a %s scenario and has no flag to submit; run sev check without --flag", spec.ID, spec.Type)
		}
		return env, nil
	}
	if flag != "" && !scenario.FlagPattern.MatchString(flag) {
		return nil, fmt.Errorf("%q does not look like a flag; flags look like sev{0123456789abcdef}", flag)
	}
	return append(env, "SEV_FLAG="+flag), nil
}

// RunScript reads a named script from the scenario and runs it with the
// standard environment and the given timeout. It returns an error when the
// script cannot run; a non-zero exit code is reported in the result only.
func RunScript(ctx context.Context, rt Runtime, spec *scenario.Spec, sess *session.Session, name, label string, timeout time.Duration) (ExecResult, error) {
	script, err := spec.Script(name)
	if err != nil {
		return ExecResult{}, err
	}
	res, err := rt.Exec(ctx, sess, script, ExecOptions{Label: label, Env: BaseEnv(spec, sess), Timeout: timeout})
	if err != nil {
		return ExecResult{}, fmt.Errorf("run %s: %w", name, err)
	}
	return res, nil
}
