// Package kind runs Kubernetes scenarios in a throwaway kind cluster.
//
// Every session gets its own cluster and its own kubeconfig file under the
// session directory. The kind and kubectl binaries are driven directly;
// nothing here reads or writes ~/.kube/config, and scripts run with an
// environment that cannot see the user's own KUBECONFIG either.
package kind

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Keys stored in session.Runtime.
const (
	keyCluster     = "cluster_name"
	keyKubeconfig  = "kubeconfig"
	keyScenarioDir = "scenario_dir"
)

const (
	clusterPrefix = "sev-"
	// createWait is how long kind waits for the control plane node to be
	// Ready. A node is never Ready without a CNI, so a cluster whose
	// cluster.yaml disables kind's own (the scenario's setup.sh installs
	// another) is not waited for: kind would sit out the whole two minutes
	// and then carry on anyway.
	createWait         = "120s"
	createNoWait       = "0s"
	defaultExecTimeout = 2 * time.Minute
)

// waitFor picks the --wait value for a cluster configuration file.
func waitFor(clusterFile string) string {
	data, err := os.ReadFile(clusterFile)
	if err != nil {
		return createWait // kind will report the unreadable file itself
	}
	var cfg struct {
		Networking struct {
			DisableDefaultCNI bool `yaml:"disableDefaultCNI"`
		} `yaml:"networking"`
	}
	if err := yaml.Unmarshal(data, &cfg); err != nil {
		return createWait
	}
	if cfg.Networking.DisableDefaultCNI {
		return createNoWait
	}
	return createWait
}

// command is one external process to run.
type command struct {
	name  string
	args  []string
	env   []string
	dir   string
	stdin io.Reader
}

// result is what the process produced.
type result struct {
	exitCode int
	stdout   string
	stderr   string
}

// runner executes a command, optionally streaming its output to stream as
// it runs. Tests inject a recording fake.
type runner func(ctx context.Context, c command, stream io.Writer) (result, error)

// Options configures a Runtime.
type Options struct {
	// Out receives progress output such as kind's own messages.
	Out io.Writer
	// Stdin, Stdout and Stderr are the user's terminal for Shell.
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
	// KindBinary and KubectlBinary override the executables. Empty means
	// "kind" and "kubectl" on PATH.
	KindBinary    string
	KubectlBinary string

	// Testing hooks. nil means the real thing.
	run         runner
	lookPath    func(string) (string, error)
	interactive func(ctx context.Context, name string, args, env []string) error
	goos        string
	environ     func() []string
}

// Runtime is the kind implementation of runtime.Runtime.
type Runtime struct {
	out         io.Writer
	stdin       io.Reader
	stdout      io.Writer
	stderr      io.Writer
	kind        string
	kubectl     string
	run         runner
	lookPath    func(string) (string, error)
	interactive func(ctx context.Context, name string, args, env []string) error
	goos        string
	environ     func() []string
}

var _ runtime.Runtime = (*Runtime)(nil)

// New checks that kind and kubectl are available.
func New(ctx context.Context, opts Options) (*Runtime, error) {
	r := &Runtime{
		out: opts.Out, stdin: opts.Stdin, stdout: opts.Stdout, stderr: opts.Stderr,
		kind: opts.KindBinary, kubectl: opts.KubectlBinary,
		run: opts.run, lookPath: opts.lookPath, interactive: opts.interactive, goos: opts.goos, environ: opts.environ,
	}
	if r.out == nil {
		r.out = io.Discard
	}
	if r.stdin == nil {
		r.stdin = os.Stdin
	}
	if r.stdout == nil {
		r.stdout = os.Stdout
	}
	if r.stderr == nil {
		r.stderr = os.Stderr
	}
	if r.kind == "" {
		r.kind = "kind"
	}
	if r.kubectl == "" {
		r.kubectl = "kubectl"
	}
	if r.run == nil {
		r.run = execRunner
	}
	if r.lookPath == nil {
		r.lookPath = exec.LookPath
	}
	if r.interactive == nil {
		r.interactive = r.runInteractive
	}
	if r.goos == "" {
		r.goos = goruntime.GOOS
	}
	if r.environ == nil {
		r.environ = os.Environ
	}
	for _, bin := range []string{r.kind, r.kubectl} {
		if _, err := r.lookPath(bin); err != nil {
			return nil, fmt.Errorf("%s is not installed or not on PATH; Kubernetes scenarios need both kind and kubectl", bin)
		}
	}
	return r, nil
}

// Name implements runtime.Runtime.
func (r *Runtime) Name() string { return "kind" }

// ClusterName is the kind cluster used for a session.
func ClusterName(sess *session.Session) string { return clusterPrefix + sess.ID }

// Start implements runtime.Runtime: create the cluster with the scenario's
// cluster.yaml and a session-private kubeconfig, then run setup.sh. A
// failure after the cluster exists deletes it again.
func (r *Runtime) Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error {
	if spec.Track != scenario.TrackK8s {
		return fmt.Errorf("kind runtime cannot run %s scenarios", spec.Track)
	}
	name := ClusterName(sess)
	kubeconfig := sess.KubeconfigPath()
	sess.SetRuntime(keyCluster, name)
	sess.SetRuntime(keyKubeconfig, kubeconfig)
	sess.SetRuntime(keyScenarioDir, spec.Dir)

	fmt.Fprintf(r.out, "creating kind cluster %s (this takes a minute)\n", name)
	res, err := r.run(ctx, command{
		name: r.kind,
		args: []string{"create", "cluster", "--name", name, "--config", spec.Path(scenario.FileCluster), "--kubeconfig", kubeconfig, "--wait", waitFor(spec.Path(scenario.FileCluster))},
		env:  r.scriptEnv(kubeconfig, spec.Dir, nil),
	}, r.out)
	if err != nil {
		_ = r.Stop(context.WithoutCancel(ctx), sess)
		return fmt.Errorf("kind create cluster: %w", err)
	}
	if res.exitCode != 0 {
		_ = r.Stop(context.WithoutCancel(ctx), sess)
		return fmt.Errorf("kind create cluster exited %d:\n%s", res.exitCode, tail(res.stderr+res.stdout))
	}
	if err := os.Chmod(kubeconfig, 0o600); err != nil && !errors.Is(err, os.ErrNotExist) {
		_ = r.Stop(context.WithoutCancel(ctx), sess)
		return fmt.Errorf("protect kubeconfig: %w", err)
	}

	fmt.Fprintln(r.out, "running setup.sh")
	setup, err := runtime.RunScript(ctx, r, spec, sess, scenario.FileSetup, "setup", runtime.SetupTimeoutK8s)
	if err != nil {
		_ = r.Stop(context.WithoutCancel(ctx), sess)
		return err
	}
	if setup.ExitCode != 0 {
		_ = r.Stop(context.WithoutCancel(ctx), sess)
		return fmt.Errorf("setup.sh exited %d:\n%s", setup.ExitCode, setup.Output())
	}
	return nil
}

// scriptEnv builds the environment for kind, kubectl and scenario scripts.
// It deliberately starts from a minimal set rather than the user's
// environment so an inherited KUBECONFIG can never leak in.
func (r *Runtime) scriptEnv(kubeconfig, scenarioDir string, extra []string) []string {
	env := []string{
		"KUBECONFIG=" + kubeconfig,
		"KUBECACHEDIR=" + filepath.Join(filepath.Dir(kubeconfig), "kube-cache"),
		"SEV_SCENARIO_DIR=" + scenarioDir,
	}
	for _, key := range []string{"PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "TERM", "USER", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG", "SSL_CERT_FILE", "http_proxy", "https_proxy", "no_proxy", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"} {
		if v, ok := lookupEnv(r.environ(), key); ok {
			env = append(env, key+"="+v)
		}
	}
	return append(env, extra...)
}

func lookupEnv(environ []string, key string) (string, bool) {
	for _, kv := range environ {
		if strings.HasPrefix(kv, key+"=") {
			return kv[len(key)+1:], true
		}
	}
	return "", false
}

// Exec implements runtime.Runtime: bash -s on the host, in the scenario
// directory, with the session's kubeconfig.
func (r *Runtime) Exec(ctx context.Context, sess *session.Session, script []byte, opts runtime.ExecOptions) (runtime.ExecResult, error) {
	kubeconfig := sess.Runtime[keyKubeconfig]
	if kubeconfig == "" {
		return runtime.ExecResult{}, runtime.ErrNotRunning
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = defaultExecTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	res, err := r.run(ctx, command{
		name:  "bash",
		args:  []string{"-s"},
		env:   r.scriptEnv(kubeconfig, sess.Runtime[keyScenarioDir], opts.Env),
		dir:   sess.Runtime[keyScenarioDir],
		stdin: bytes.NewReader(script),
	}, nil)
	if err != nil {
		if ctx.Err() != nil {
			return runtime.ExecResult{}, fmt.Errorf("%s: timed out after %s", opts.Label, timeout)
		}
		return runtime.ExecResult{}, fmt.Errorf("%s: %w", opts.Label, err)
	}
	return runtime.ExecResult{ExitCode: res.exitCode, Stdout: res.stdout, Stderr: res.stderr}, nil
}

// Shell implements runtime.Runtime with the user's own shell and the
// session kubeconfig. The transcript writer is unused: when script(1) is
// available the shell is wrapped in it and the transcript file is appended
// to directly; otherwise no transcript is kept and the user is told.
func (r *Runtime) Shell(ctx context.Context, sess *session.Session, _ io.Writer) error {
	kubeconfig := sess.Runtime[keyKubeconfig]
	if kubeconfig == "" {
		return runtime.ErrNotRunning
	}
	if _, err := os.Stat(kubeconfig); err != nil {
		return fmt.Errorf("%w: kubeconfig %s is missing", runtime.ErrNotRunning, kubeconfig)
	}
	shell, _ := lookupEnv(r.environ(), "SHELL")
	if shell == "" {
		shell = "bash"
	}
	_, scriptErr := r.lookPath("script")
	hasScript := scriptErr == nil
	name, args, recorded := shellCommand(r.goos, shell, sess.TranscriptPath(), hasScript)
	if !recorded {
		fmt.Fprintln(r.stderr, "note: script(1) is unavailable, so no transcript will be kept for this shell")
	}
	env := []string{}
	for _, kv := range r.environ() {
		if strings.HasPrefix(kv, "KUBECONFIG=") || strings.HasPrefix(kv, "KUBECACHEDIR=") {
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"KUBECONFIG="+kubeconfig,
		"KUBECACHEDIR="+filepath.Join(filepath.Dir(kubeconfig), "kube-cache"),
		"SEV_SESSION_ID="+sess.ID,
		"SEV_SCENARIO_ID="+sess.ScenarioID,
	)
	fmt.Fprintf(r.stderr, "KUBECONFIG=%s (cluster %s)\n", kubeconfig, sess.Runtime[keyCluster])
	return r.interactive(ctx, name, args, env)
}

// shellCommand decides how to launch the host shell. recorded reports
// whether a transcript will be written.
func shellCommand(goos, shell, transcript string, hasScript bool) (name string, args []string, recorded bool) {
	if hasScript {
		if cmd, ok := session.ScriptCommand(goos, []string{shell}, transcript); ok {
			return cmd[0], cmd[1:], true
		}
	}
	return shell, nil, false
}

func (r *Runtime) runInteractive(ctx context.Context, name string, args, env []string) error {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = env
	cmd.Stdin = r.stdin
	cmd.Stdout = r.stdout
	cmd.Stderr = r.stderr
	err := cmd.Run()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return nil // the user's shell exiting non-zero is not sev's problem
	}
	return err
}

// Check implements runtime.Runtime.
func (r *Runtime) Check(ctx context.Context, spec *scenario.Spec, sess *session.Session, opts runtime.CheckOptions) (runtime.CheckResult, error) {
	return runtime.RunCheck(ctx, r, spec, sess, opts)
}

// Stop implements runtime.Runtime: delete the cluster and the session's
// kubeconfig. Deleting a cluster that no longer exists is fine.
func (r *Runtime) Stop(ctx context.Context, sess *session.Session) error {
	name := sess.Runtime[keyCluster]
	if name == "" {
		name = ClusterName(sess)
	}
	kubeconfig := sess.Runtime[keyKubeconfig]
	if kubeconfig == "" {
		kubeconfig = sess.KubeconfigPath()
	}
	res, err := r.run(ctx, command{
		name: r.kind,
		args: []string{"delete", "cluster", "--name", name, "--kubeconfig", kubeconfig},
		env:  r.scriptEnv(kubeconfig, sess.Runtime[keyScenarioDir], nil),
	}, r.out)
	if err != nil {
		return fmt.Errorf("kind delete cluster: %w", err)
	}
	if res.exitCode != 0 {
		return fmt.Errorf("kind delete cluster exited %d:\n%s", res.exitCode, tail(res.stderr+res.stdout))
	}
	if err := os.Remove(kubeconfig); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("remove kubeconfig: %w", err)
	}
	_ = os.RemoveAll(filepath.Join(filepath.Dir(kubeconfig), "kube-cache"))
	return nil
}

// execRunner is the real runner.
func execRunner(ctx context.Context, c command, stream io.Writer) (result, error) {
	cmd := exec.CommandContext(ctx, c.name, c.args...)
	cmd.Env = c.env
	cmd.Dir = c.dir
	cmd.Stdin = c.stdin
	cmd.WaitDelay = 5 * time.Second
	var stdout, stderr bytes.Buffer
	if stream != nil {
		cmd.Stdout = io.MultiWriter(&stdout, stream)
		cmd.Stderr = io.MultiWriter(&stderr, stream)
	} else {
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
	}
	err := cmd.Run()
	res := result{stdout: stdout.String(), stderr: stderr.String()}
	var exit *exec.ExitError
	switch {
	case err == nil:
		return res, nil
	case ctx.Err() != nil:
		return res, ctx.Err()
	case errors.As(err, &exit):
		res.exitCode = exit.ExitCode()
		return res, nil
	default:
		return res, err
	}
}

func tail(s string) string {
	s = strings.TrimSpace(s)
	const keep = 4096
	if len(s) > keep {
		s = "..." + s[len(s)-keep:]
	}
	return s
}
