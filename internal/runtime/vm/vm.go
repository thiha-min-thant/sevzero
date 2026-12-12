package vm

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

	"github.com/thiha-min-thant/sevzero/internal/policy"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Keys stored in session.Runtime.
const (
	keyDriver     = "driver"
	keyVMInstance = "vm_instance"
	keyVMConfig   = "vm_config"
	keyVMDisks    = "vm_disks"
	keyVMRoot     = "vm_root"
)

const (
	instancePrefix     = "sev-"
	startTimeout       = 8 * time.Minute
	defaultExecTimeout = 2 * time.Minute
	teardownTimeout    = 2 * time.Minute
)

// Options configures a VM Runtime.
type Options struct {
	Out        io.Writer
	Stdin      io.Reader
	Stdout     io.Writer
	Stderr     io.Writer
	LimaBinary string

	// Testing hooks. nil means the real thing.
	run         runner
	lookPath    func(string) (string, error)
	interactive func(ctx context.Context, name string, args, env []string) error
	goos        string
	environ     func() []string
}

// Runtime is the Lima VM implementation of runtime.Runtime.
type Runtime struct {
	out         io.Writer
	stdin       io.Reader
	stdout      io.Writer
	stderr      io.Writer
	lima        string
	run         runner
	lookPath    func(string) (string, error)
	interactive func(ctx context.Context, name string, args, env []string) error
	goos        string
	environ     func() []string
}

var _ runtime.Runtime = (*Runtime)(nil)

// New checks that limactl is available and returns a VM Runtime.
func New(_ context.Context, opts Options) (*Runtime, error) {
	r := &Runtime{
		out:         opts.Out,
		stdin:       opts.Stdin,
		stdout:      opts.Stdout,
		stderr:      opts.Stderr,
		lima:        opts.LimaBinary,
		run:         opts.run,
		lookPath:    opts.lookPath,
		interactive: opts.interactive,
		goos:        opts.goos,
		environ:     opts.environ,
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
	if r.lima == "" {
		r.lima = "limactl"
	}
	if r.run == nil {
		r.run = execRunner
	}
	if r.lookPath == nil {
		r.lookPath = exec.LookPath
	}
	if r.goos == "" {
		r.goos = goruntime.GOOS
	}
	if r.environ == nil {
		r.environ = os.Environ
	}
	if r.interactive == nil {
		r.interactive = r.execInteractive
	}
	if _, err := r.lookPath(r.lima); err != nil {
		return nil, fmt.Errorf("limactl not found on PATH (install Lima from https://lima-vm.io for VM scenarios): %w", err)
	}
	return r, nil
}

// Name identifies this runtime.
func (r *Runtime) Name() string { return scenario.RuntimeVM }

// Start provisions a disposable Lima VM for spec and runs setup.sh over stdin.
func (r *Runtime) Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error {
	if sess.Dir == "" {
		return errors.New("session directory is not set")
	}
	instance := instancePrefix + sess.ID
	configPath := filepath.Join(sess.Dir, "lima.yaml")

	var diskNames []string
	if spec.VM != nil {
		for _, d := range spec.VM.ExtraDisks {
			diskName := instance + "-" + d.Name
			fmt.Fprintf(r.out, "creating VM disk %s (%s)\n", diskName, d.Size)
			res, err := r.run(ctx, command{
				name: r.lima,
				args: []string{"disk", "create", diskName, "--size", d.Size},
				env:  r.environ(),
			}, nil)
			if err != nil || res.exitCode != 0 {
				r.cleanupDisks(context.Background(), diskNames)
				if err != nil {
					return fmt.Errorf("create VM disk %s: %w", diskName, err)
				}
				return fmt.Errorf("create VM disk %s failed (exit %d): %s", diskName, res.exitCode, strings.TrimSpace(res.stderr+res.stdout))
			}
			diskNames = append(diskNames, diskName)
		}
	}

	params := ParamsForSpec(spec, r.goos, diskNames)
	yamlBody := RenderTemplate(params)
	if err := os.WriteFile(configPath, []byte(yamlBody), 0o600); err != nil {
		r.cleanupDisks(context.Background(), diskNames)
		return fmt.Errorf("write %s: %w", configPath, err)
	}

	sess.SetRuntime(keyDriver, scenario.RuntimeVM)
	sess.SetRuntime(keyVMInstance, instance)
	sess.SetRuntime(keyVMConfig, configPath)
	if len(diskNames) > 0 {
		sess.SetRuntime(keyVMDisks, strings.Join(diskNames, ","))
	}
	if hasPrivilege(spec.PrivilegeList(), policy.PrivilegeRoot) {
		sess.SetRuntime(keyVMRoot, "true")
	}

	fmt.Fprintf(r.out, "starting Lima VM %s (this may take a minute on first run)\n", instance)
	startCtx, cancel := context.WithTimeout(ctx, startTimeout)
	defer cancel()
	res, err := r.run(startCtx, command{
		name: r.lima,
		args: []string{"start", "--tty=false", "--name=" + instance, configPath},
		env:  r.environ(),
	}, r.out)
	if err != nil || res.exitCode != 0 {
		_ = r.Stop(context.Background(), sess)
		if err != nil {
			return fmt.Errorf("start VM %s: %w", instance, err)
		}
		return fmt.Errorf("start VM %s failed (exit %d): %s", instance, res.exitCode, strings.TrimSpace(res.stderr+res.stdout))
	}

	fmt.Fprintln(r.out, "running setup.sh")
	setupRes, err := runtime.RunScript(ctx, r, spec, sess, scenario.FileSetup, "setup", runtime.SetupTimeoutVM)
	if err != nil {
		_ = r.Stop(context.Background(), sess)
		return fmt.Errorf("run setup.sh: %w", err)
	}
	if setupRes.ExitCode != 0 {
		_ = r.Stop(context.Background(), sess)
		return fmt.Errorf("setup.sh exited %d:\n%s", setupRes.ExitCode, setupRes.Output())
	}
	return nil
}

// Exec streams script over stdin into the running VM via limactl shell.
func (r *Runtime) Exec(ctx context.Context, sess *session.Session, script []byte, opts runtime.ExecOptions) (runtime.ExecResult, error) {
	instance := sess.Runtime[keyVMInstance]
	if instance == "" {
		return runtime.ExecResult{}, runtime.ErrNotRunning
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = defaultExecTimeout
	}
	execCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	args := []string{"shell", "--workdir", "/home/sev", instance, "--", "sudo", "env"}
	args = append(args, opts.Env...)
	args = append(args, "bash", "-s")

	res, err := r.run(execCtx, command{
		name:  r.lima,
		args:  args,
		env:   r.environ(),
		stdin: bytes.NewReader(script),
	}, nil)
	if err != nil {
		return runtime.ExecResult{}, fmt.Errorf("limactl shell (%s): %w", opts.Label, err)
	}
	if res.exitCode != 0 && isInstanceMissing(res.stderr) {
		return runtime.ExecResult{}, runtime.ErrNotRunning
	}
	return runtime.ExecResult{
		ExitCode: res.exitCode,
		Stdout:   res.stdout,
		Stderr:   res.stderr,
	}, nil
}

// Shell attaches an interactive bash session to the VM, recording the
// transcript via script(1) when available.
func (r *Runtime) Shell(ctx context.Context, sess *session.Session, transcript io.Writer) error {
	instance := sess.Runtime[keyVMInstance]
	if instance == "" {
		return runtime.ErrNotRunning
	}

	var shellArgs []string
	if sess.Runtime[keyVMRoot] == "true" {
		shellArgs = []string{"shell", "--workdir", "/root", instance, "--", "sudo", "-i"}
	} else {
		shellArgs = []string{"shell", "--workdir", "/home/sev", instance, "--", "sudo", "-iu", "sev"}
	}

	name := r.lima
	args := shellArgs
	if transcript != nil && sess.Dir != "" {
		if scriptBin, err := r.lookPath("script"); err == nil {
			if wrapped, ok := session.ScriptCommand(r.goos, append([]string{r.lima}, shellArgs...), sess.TranscriptPath()); ok && len(wrapped) > 0 {
				name = scriptBin
				args = wrapped[1:]
			}
		}
	}
	return r.interactive(ctx, name, args, r.environ())
}

// Check runs check.sh inside the VM and maps its exit code to a verdict.
func (r *Runtime) Check(ctx context.Context, spec *scenario.Spec, sess *session.Session, opts runtime.CheckOptions) (runtime.CheckResult, error) {
	return runtime.RunCheck(ctx, r, spec, sess, opts)
}

// Stop tears down the Lima VM instance and deletes any per-session extra disks.
// It is safe to call more than once.
func (r *Runtime) Stop(ctx context.Context, sess *session.Session) error {
	stopCtx, cancel := context.WithTimeout(ctx, teardownTimeout)
	defer cancel()

	var errs []error
	if instance := sess.Runtime[keyVMInstance]; instance != "" {
		res, err := r.run(stopCtx, command{
			name: r.lima,
			args: []string{"delete", "--force", instance},
			env:  r.environ(),
		}, nil)
		if err != nil {
			errs = append(errs, fmt.Errorf("delete VM %s: %w", instance, err))
		} else if res.exitCode != 0 && !isInstanceMissing(res.stderr+res.stdout) {
			errs = append(errs, fmt.Errorf("delete VM %s (exit %d): %s", instance, res.exitCode, strings.TrimSpace(res.stderr+res.stdout)))
		}
	}

	if rawDisks := sess.Runtime[keyVMDisks]; rawDisks != "" {
		r.cleanupDisks(stopCtx, strings.Split(rawDisks, ","))
	}
	return errors.Join(errs...)
}

func (r *Runtime) cleanupDisks(ctx context.Context, diskNames []string) {
	for _, diskName := range diskNames {
		if diskName == "" {
			continue
		}
		_, _ = r.run(ctx, command{
			name: r.lima,
			args: []string{"disk", "delete", "--force", diskName},
			env:  r.environ(),
		}, nil)
	}
}

func (r *Runtime) execInteractive(ctx context.Context, name string, args, env []string) error {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdin = r.stdin
	cmd.Stdout = r.stdout
	cmd.Stderr = r.stderr
	cmd.Env = env
	return cmd.Run()
}

func hasPrivilege(privs []policy.Privilege, target policy.Privilege) bool {
	for _, p := range privs {
		if p == target {
			return true
		}
	}
	return false
}

func isInstanceMissing(msg string) bool {
	low := strings.ToLower(msg)
	return strings.Contains(low, "does not exist") ||
		strings.Contains(low, "not found") ||
		strings.Contains(low, "not running")
}
