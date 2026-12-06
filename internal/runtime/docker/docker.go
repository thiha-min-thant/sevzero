// Package docker runs Linux scenarios in a hardened container.
//
// Images are built with the Docker CLI (BuildKit) from a tar context that
// sev assembles itself, so solution.sh never reaches the daemon. Everything
// else goes through the Docker Engine API so the security configuration is
// explicit in code and verifiable in tests.
package docker

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/moby/moby/api/pkg/stdcopy"
	"github.com/moby/moby/api/types/container"
	"github.com/moby/moby/client"

	"github.com/thiha-min-thant/sevzero/internal/policy"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Keys stored in session.Runtime.
const (
	keyContainerID = "container_id"
	keyImage       = "image"
	keyExecUser    = "exec_user"
)

// Labels put on every container sev creates.
const (
	labelManaged  = "dev.sevzero.managed"
	labelSession  = "dev.sevzero.session"
	labelScenario = "dev.sevzero.scenario"
)

const (
	defaultExecTimeout = 2 * time.Minute
	teardownTimeout    = 30 * time.Second
	stopTimeoutSeconds = 10
)

// Options configures a Runtime.
type Options struct {
	// Out receives progress messages such as build output. nil discards them.
	Out io.Writer
	// Stdin, Stdout and Stderr are the user's terminal for Shell. nil means
	// the process's own.
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
	// DockerBinary is the CLI used for builds. Empty means "docker".
	DockerBinary string
	// Host overrides endpoint resolution. Empty means DOCKER_HOST, then the
	// Docker CLI context, then the SDK default.
	Host string
}

// Runtime is the Docker implementation of runtime.Runtime.
type Runtime struct {
	cli    *client.Client
	out    io.Writer
	stdin  io.Reader
	stdout io.Writer
	stderr io.Writer
	docker string
	host   string
}

var _ runtime.Runtime = (*Runtime)(nil)

// New connects to Docker and verifies the daemon answers.
func New(ctx context.Context, opts Options) (*Runtime, error) {
	host := opts.Host
	if host == "" {
		host = defaultHost(ctx)
	}
	clientOpts := []client.Opt{client.FromEnv}
	if host != "" {
		clientOpts = append(clientOpts, client.WithHost(host))
	}
	clientOpts = append(clientOpts, client.WithAPIVersionNegotiation())
	cli, err := client.New(clientOpts...)
	if err != nil {
		return nil, fmt.Errorf("configure Docker client: %w", err)
	}
	r := &Runtime{
		cli:    cli,
		out:    opts.Out,
		stdin:  opts.Stdin,
		stdout: opts.Stdout,
		stderr: opts.Stderr,
		docker: opts.DockerBinary,
		host:   host,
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
	if r.docker == "" {
		r.docker = "docker"
	}
	pingCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if _, err := cli.Ping(pingCtx, client.PingOptions{}); err != nil {
		cli.Close()
		where := host
		if where == "" {
			where = "the default socket"
		}
		return nil, fmt.Errorf("Docker is not reachable at %s: %w\nStart Docker (for example `colima start`, or open Docker Desktop) and try again", where, err)
	}
	return r, nil
}

// Close releases the API client.
func (r *Runtime) Close() error { return r.cli.Close() }

// Name implements runtime.Runtime.
func (r *Runtime) Name() string { return "docker" }

// Start implements runtime.Runtime: build the image if needed, create and
// start the hardened container, then run setup.sh. On any failure after the
// container exists it is removed again, so a failed Start leaves nothing
// behind.
func (r *Runtime) Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error {
	if spec.Track != scenario.TrackLinux {
		return fmt.Errorf("docker runtime cannot run %s scenarios", spec.Track)
	}
	privs := spec.PrivilegeList()

	archive, hash, err := BuildContext(spec.Dir)
	if err != nil {
		return err
	}
	tag := ImageTag(spec, hash)
	if err := r.ensureImage(ctx, tag, archive); err != nil {
		return err
	}

	img, err := r.cli.ImageInspect(ctx, tag)
	if err != nil {
		return fmt.Errorf("inspect image %s: %w", tag, err)
	}
	user := ""
	if img.Config != nil {
		user = img.Config.User
	}
	if err := policy.CheckImageUser(user, privs); err != nil {
		return fmt.Errorf("image %s: %w", tag, err)
	}

	hc := policy.HostConfig(privs)
	if err := policy.CheckHostConfig(hc, privs); err != nil {
		return err
	}
	cfg := &container.Config{
		Image:      tag,
		Hostname:   spec.Name(),
		Entrypoint: []string{"sleep"},
		Cmd:        []string{"2147483647"},
		Env:        []string{"SEV_SCENARIO_ID=" + spec.ID},
		Labels: map[string]string{
			labelManaged:  "true",
			labelSession:  sess.ID,
			labelScenario: spec.ID,
		},
	}
	created, err := r.cli.ContainerCreate(ctx, client.ContainerCreateOptions{
		Config:     cfg,
		HostConfig: hc,
		Name:       "sev-" + sess.ID,
	})
	if err != nil {
		return fmt.Errorf("create container: %w", err)
	}
	sess.SetRuntime(keyContainerID, created.ID)
	sess.SetRuntime(keyImage, tag)
	if policy.Has(privs, policy.PrivilegeRoot) {
		sess.SetRuntime(keyExecUser, "0")
	}
	for _, w := range created.Warnings {
		fmt.Fprintln(r.out, "docker:", w)
	}

	if _, err := r.cli.ContainerStart(ctx, created.ID, client.ContainerStartOptions{}); err != nil {
		r.stopTeardown(ctx, sess)
		return fmt.Errorf("start container: %w", err)
	}

	fmt.Fprintln(r.out, "running setup.sh")
	res, err := runtime.RunScript(ctx, r, spec, sess, scenario.FileSetup, "setup", runtime.SetupTimeoutLinux)
	if err != nil {
		r.stopTeardown(ctx, sess)
		return err
	}
	if res.ExitCode != 0 {
		r.stopTeardown(ctx, sess)
		return fmt.Errorf("setup.sh exited %d:\n%s", res.ExitCode, res.Output())
	}
	return nil
}

func (r *Runtime) stopTeardown(ctx context.Context, sess *session.Session) {
	tctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), teardownTimeout)
	defer cancel()
	_ = r.Stop(tctx, sess)
}

// ensureImage builds tag from archive unless it already exists locally.
func (r *Runtime) ensureImage(ctx context.Context, tag string, archive []byte) error {
	if _, err := r.cli.ImageInspect(ctx, tag); err == nil {
		return nil
	}
	fmt.Fprintf(r.out, "building image %s\n", tag)
	cmd := exec.CommandContext(ctx, r.docker, "build", "--tag", tag, "--progress", "plain", "-")
	cmd.Stdin = bytes.NewReader(archive)
	var tail tailBuffer
	out := &lockedWriter{w: r.out}
	cmd.Stdout = io.MultiWriter(out, &tail)
	cmd.Stderr = io.MultiWriter(out, &tail)
	cmd.Env = append(os.Environ(), "DOCKER_BUILDKIT=1")
	if r.host != "" && os.Getenv("DOCKER_HOST") == "" {
		cmd.Env = append(cmd.Env, "DOCKER_HOST="+r.host)
	}
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("docker build failed: %w\n%s", err, tail.String())
	}
	if _, err := r.cli.ImageInspect(ctx, tag); err != nil {
		return fmt.Errorf("image %s missing after build: %w", tag, err)
	}
	return nil
}

// execCommand wraps bash -s in a timeout inside the container so a stuck
// script cannot outlive the request. GNU and busybox timeout both accept
// this form.
func execCommand(timeout time.Duration) []string {
	secs := int(timeout.Round(time.Second) / time.Second)
	if secs < 1 {
		secs = 1
	}
	return []string{"timeout", strconv.Itoa(secs), "bash", "-s"}
}

// Exec implements runtime.Runtime. The script is written to the exec's
// stdin and never touches the container filesystem.
func (r *Runtime) Exec(ctx context.Context, sess *session.Session, script []byte, opts runtime.ExecOptions) (runtime.ExecResult, error) {
	id := sess.Runtime[keyContainerID]
	if id == "" {
		return runtime.ExecResult{}, runtime.ErrNotRunning
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = defaultExecTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout+15*time.Second)
	defer cancel()

	created, err := r.cli.ExecCreate(ctx, id, client.ExecCreateOptions{
		User:         sess.Runtime[keyExecUser],
		AttachStdin:  true,
		AttachStdout: true,
		AttachStderr: true,
		Env:          opts.Env,
		Cmd:          execCommand(timeout),
	})
	if err != nil {
		return runtime.ExecResult{}, fmt.Errorf("%s: create exec: %w", opts.Label, err)
	}
	att, err := r.cli.ExecAttach(ctx, created.ID, client.ExecAttachOptions{})
	if err != nil {
		return runtime.ExecResult{}, fmt.Errorf("%s: attach exec: %w", opts.Label, err)
	}
	defer att.Close()

	go func() {
		_, _ = att.Conn.Write(script)
		_ = att.CloseWrite()
	}()

	var stdout, stderr bytes.Buffer
	if _, err := stdcopy.StdCopy(&stdout, &stderr, att.Reader); err != nil {
		if cerr := ctx.Err(); cerr != nil {
			if errors.Is(cerr, context.Canceled) {
				return runtime.ExecResult{}, fmt.Errorf("%s: cancelled: %w", opts.Label, cerr)
			}
			return runtime.ExecResult{}, fmt.Errorf("%s: timed out after %s: %w", opts.Label, timeout, cerr)
		}
		return runtime.ExecResult{}, fmt.Errorf("%s: read output: %w", opts.Label, err)
	}

	code, err := r.waitExec(ctx, created.ID)
	if err != nil {
		return runtime.ExecResult{}, fmt.Errorf("%s: %w", opts.Label, err)
	}
	return runtime.ExecResult{ExitCode: code, Stdout: stdout.String(), Stderr: stderr.String()}, nil
}

func (r *Runtime) waitExec(ctx context.Context, execID string) (int, error) {
	for {
		ins, err := r.cli.ExecInspect(ctx, execID, client.ExecInspectOptions{})
		if err != nil {
			return 0, fmt.Errorf("inspect exec: %w", err)
		}
		if !ins.Running {
			return ins.ExitCode, nil
		}
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

// Shell implements runtime.Runtime. With a terminal on stdin it runs an
// interactive login shell on a TTY, in raw mode, propagating resizes. When
// stdin is a pipe (scripts, tests) it runs the same shell without a TTY so
// the piped commands execute and their output comes back intact.
func (r *Runtime) Shell(ctx context.Context, sess *session.Session, transcript io.Writer) error {
	id := sess.Runtime[keyContainerID]
	if id == "" {
		return runtime.ErrNotRunning
	}
	termType := os.Getenv("TERM")
	if termType == "" {
		termType = "xterm"
	}
	tty := newTerminal(r.stdin)
	interactive := tty.isTTY
	size := tty.size()
	created, err := r.cli.ExecCreate(ctx, id, client.ExecCreateOptions{
		User:         sess.Runtime[keyExecUser],
		TTY:          interactive,
		ConsoleSize:  size,
		AttachStdin:  true,
		AttachStdout: true,
		AttachStderr: true,
		Env:          []string{"TERM=" + termType, "SEV_SESSION_ID=" + sess.ID},
		Cmd:          []string{"bash", "-l"},
	})
	if err != nil {
		return fmt.Errorf("create shell: %w", err)
	}
	att, err := r.cli.ExecAttach(ctx, created.ID, client.ExecAttachOptions{TTY: interactive, ConsoleSize: size})
	if err != nil {
		return fmt.Errorf("attach shell: %w", err)
	}
	defer att.Close()

	if interactive {
		restore, err := tty.makeRaw()
		if err == nil {
			defer restore()
		}
		stopResize := tty.onResize(func(h, w uint) {
			_, _ = r.cli.ExecResize(ctx, created.ID, client.ExecResizeOptions{Height: h, Width: w})
		})
		defer stopResize()
	}

	go func() {
		_, _ = io.Copy(att.Conn, r.stdin)
		_ = att.CloseWrite()
	}()

	stdout, stderr := r.stdout, r.stderr
	if transcript != nil {
		stdout = io.MultiWriter(r.stdout, transcript)
		stderr = io.MultiWriter(r.stderr, transcript)
	}
	if interactive {
		_, err = io.Copy(stdout, att.Reader)
	} else {
		_, err = stdcopy.StdCopy(stdout, stderr, att.Reader)
	}
	if err != nil && !errors.Is(err, io.EOF) && ctx.Err() == nil {
		return fmt.Errorf("shell: %w", err)
	}
	return nil
}

// Check implements runtime.Runtime.
func (r *Runtime) Check(ctx context.Context, spec *scenario.Spec, sess *session.Session, opts runtime.CheckOptions) (runtime.CheckResult, error) {
	return runtime.RunCheck(ctx, r, spec, sess, opts)
}

// Stop implements runtime.Runtime: stop and remove the container. Calling it
// for a container that is already gone is not an error.
func (r *Runtime) Stop(ctx context.Context, sess *session.Session) error {
	id := sess.Runtime[keyContainerID]
	if id == "" {
		found, err := r.findContainer(ctx, sess.ID)
		if err != nil || found == "" {
			return err
		}
		id = found
	}
	timeout := stopTimeoutSeconds
	if _, err := r.cli.ContainerStop(ctx, id, client.ContainerStopOptions{Timeout: &timeout}); err != nil && !isNotFound(err) {
		fmt.Fprintf(r.out, "docker: stop %s: %v (removing anyway)\n", shortID(id), err)
	}
	if _, err := r.cli.ContainerRemove(ctx, id, client.ContainerRemoveOptions{Force: true, RemoveVolumes: true}); err != nil && !isNotFound(err) {
		return fmt.Errorf("remove container %s: %w", shortID(id), err)
	}
	return nil
}

// Inspect returns the daemon's view of the session container.
func (r *Runtime) Inspect(ctx context.Context, sess *session.Session) (container.InspectResponse, error) {
	id := sess.Runtime[keyContainerID]
	if id == "" {
		return container.InspectResponse{}, runtime.ErrNotRunning
	}
	res, err := r.cli.ContainerInspect(ctx, id, client.ContainerInspectOptions{})
	if err != nil {
		return container.InspectResponse{}, err
	}
	return res.Container, nil
}

func (r *Runtime) findContainer(ctx context.Context, sessionID string) (string, error) {
	list, err := r.cli.ContainerList(ctx, client.ContainerListOptions{
		All:     true,
		Filters: client.Filters{}.Add("label", labelSession+"="+sessionID),
	})
	if err != nil {
		return "", fmt.Errorf("list containers: %w", err)
	}
	for _, c := range list.Items {
		return c.ID, nil
	}
	return "", nil
}

// isNotFound reports whether err is the daemon saying the object is gone.
// The SDK's own not-found errors expose a NotFound method; errors built
// from HTTP 404 responses only carry the daemon's "No such ..." message, so
// both forms are recognised here without importing the errdefs module.
func isNotFound(err error) bool {
	var nf interface{ NotFound() }
	if errors.As(err, &nf) {
		return true
	}
	return strings.Contains(strings.ToLower(err.Error()), "no such ")
}

func shortID(id string) string {
	if len(id) > 12 {
		return id[:12]
	}
	return id
}

// lockedWriter serializes concurrent Write calls to an underlying io.Writer.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

// tailBuffer keeps the last few KiB written to it, for error messages.
type tailBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (t *tailBuffer) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.buf.Write(p)
	const keep = 4096
	if t.buf.Len() > keep {
		data := t.buf.Bytes()
		rest := make([]byte, keep)
		copy(rest, data[len(data)-keep:])
		t.buf.Reset()
		t.buf.Write(rest)
	}
	return len(p), nil
}

func (t *tailBuffer) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return strings.TrimSpace(t.buf.String())
}
