package kind

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// fakeRunner records commands and scripts their results.
type fakeRunner struct {
	commands []command
	scripts  []string // stdin of each bash -s call
	// results keyed by "kind create", "kind delete", "kind get", "bash"
	exit   map[string]int
	err    map[string]error
	stdout map[string]string
}

func (f *fakeRunner) key(c command) string {
	if c.name == "bash" {
		return "bash"
	}
	return c.name + " " + c.args[0]
}

func (f *fakeRunner) run(ctx context.Context, c command, stream io.Writer) (result, error) {
	f.commands = append(f.commands, c)
	if c.stdin != nil {
		data, _ := io.ReadAll(c.stdin)
		f.scripts = append(f.scripts, string(data))
	}
	k := f.key(c)
	if err := f.err[k]; err != nil {
		return result{}, err
	}
	if k == "kind create" {
		// kind writes the kubeconfig named by --kubeconfig.
		for i, a := range c.args {
			if a == "--kubeconfig" {
				_ = os.WriteFile(c.args[i+1], []byte("apiVersion: v1\nkind: Config\n"), 0o644)
			}
		}
	}
	if stream != nil {
		_, _ = io.WriteString(stream, "fake "+k+"\n")
	}
	out := "out:" + k + "\n"
	if s, ok := f.stdout[k]; ok {
		out = s
	}
	return result{exitCode: f.exit[k], stdout: out}, nil
}

func fixture(t *testing.T) *scenario.Spec {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "k8s", "test", "fixture")
	if err := os.MkdirAll(filepath.Join(dir, "manifests"), 0o755); err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"scenario.yaml": "spec_version: 1\nid: k8s/test/fixture\ntitle: Fixture\ndescription: A fixture scenario for the kind runtime tests.\ntrack: k8s\ntopic: test\nlevel: beginner\ntime_limit: 5m\ntype: fix\nhints: [one]\n",
		"cluster.yaml":  "kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n",
		"setup.sh":      "#!/bin/bash\nkubectl apply -f manifests/\n",
		"check.sh":      "#!/bin/bash\nexit 1\n",
		"solution.sh":   "#!/bin/bash\necho solution\n",
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	spec, err := scenario.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	return spec
}

func newTestRuntime(t *testing.T, fr *fakeRunner, environ []string) *Runtime {
	t.Helper()
	rt, err := New(context.Background(), Options{
		Out:      io.Discard,
		Stderr:   io.Discard,
		run:      fr.run,
		lookPath: func(string) (string, error) { return "/usr/bin/x", nil },
		goos:     "linux",
		environ:  func() []string { return environ },
	})
	if err != nil {
		t.Fatal(err)
	}
	return rt
}

func envValue(env []string, key string) (string, bool) { return lookupEnv(env, key) }

func TestNewRequiresBinaries(t *testing.T) {
	_, err := New(context.Background(), Options{lookPath: func(name string) (string, error) {
		if name == "kubectl" {
			return "", errors.New("missing")
		}
		return "/usr/bin/" + name, nil
	}})
	if err == nil || !strings.Contains(err.Error(), "kubectl") {
		t.Errorf("New without kubectl = %v", err)
	}
}

func TestStartCreatesPrivateClusterAndRunsSetup(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	home := t.TempDir()
	userKube := filepath.Join(home, ".kube", "config")
	fr := &fakeRunner{}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin", "HOME=" + home, "KUBECONFIG=" + userKube, "SECRET_TOKEN=abc"})

	if err := rt.Start(context.Background(), spec, sess); err != nil {
		t.Fatalf("Start: %v", err)
	}
	if len(fr.commands) != 2 {
		t.Fatalf("commands = %d, want kind create + setup", len(fr.commands))
	}

	create := fr.commands[0]
	want := "kind create cluster --name sev-" + sess.ID + " --config " + spec.Path("cluster.yaml") + " --kubeconfig " + sess.KubeconfigPath() + " --wait 120s"
	if got := create.name + " " + strings.Join(create.args, " "); got != want {
		t.Errorf("create command:\n got %s\nwant %s", got, want)
	}
	if v, _ := envValue(create.env, "KUBECONFIG"); v != sess.KubeconfigPath() {
		t.Errorf("kind KUBECONFIG = %q, want the session file", v)
	}
	if v, _ := envValue(create.env, "SEV_CLUSTER"); v != "sev-"+sess.ID {
		t.Errorf("kind SEV_CLUSTER = %q, want sev-%s", v, sess.ID)
	}
	for _, c := range fr.commands {
		for _, kv := range c.env {
			if strings.Contains(kv, userKube) || strings.HasPrefix(kv, "SECRET_TOKEN=") {
				t.Errorf("leaked environment entry %q into %s", kv, c.name)
			}
		}
	}

	setup := fr.commands[1]
	if setup.name != "bash" || strings.Join(setup.args, " ") != "-s" {
		t.Errorf("setup command = %s %v", setup.name, setup.args)
	}
	if setup.dir != spec.Dir {
		t.Errorf("setup dir = %q, want %q", setup.dir, spec.Dir)
	}
	if !strings.Contains(fr.scripts[0], "kubectl apply") {
		t.Errorf("setup script = %q", fr.scripts[0])
	}
	for key, want := range map[string]string{
		"KUBECONFIG":       sess.KubeconfigPath(),
		"SEV_SCENARIO_DIR": spec.Dir,
		"SEV_CLUSTER":      "sev-" + sess.ID,
		"SEV_NONCE":        sess.Nonce,
		"SEV_SESSION_ID":   sess.ID,
		"SEV_SCENARIO_ID":  spec.ID,
		"PATH":             "/usr/bin",
		"HOME":             home,
	} {
		if v, ok := envValue(setup.env, key); !ok || v != want {
			t.Errorf("setup env %s = %q (present %v), want %q", key, v, ok, want)
		}
	}
	if v, _ := envValue(setup.env, "KUBECACHEDIR"); !strings.HasPrefix(v, sess.Dir) {
		t.Errorf("KUBECACHEDIR = %q, want it under the session dir", v)
	}
	if sess.Runtime[keyCluster] != "sev-"+sess.ID || sess.Runtime[keyKubeconfig] != sess.KubeconfigPath() {
		t.Errorf("session runtime = %v", sess.Runtime)
	}
	info, err := os.Stat(sess.KubeconfigPath())
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("kubeconfig mode = %v, %v; want 0600", info, err)
	}
}

func TestClusterWithoutDefaultCNIIsNotWaitedFor(t *testing.T) {
	dir := t.TempDir()
	write := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		return path
	}
	tests := map[string]struct{ yaml, want string }{
		"default CNI":      {"kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n", "120s"},
		"explicitly false": {"kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnetworking:\n  disableDefaultCNI: false\n", "120s"},
		"own CNI":          {"kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnetworking:\n  disableDefaultCNI: true\nnodes:\n  - role: control-plane\n", "0s"},
		"not yaml":         {"\t: [", "120s"},
	}
	for name, tc := range tests {
		if got := waitFor(write(strings.ReplaceAll(name, " ", "-")+".yaml", tc.yaml)); got != tc.want {
			t.Errorf("%s: --wait %s, want %s", name, got, tc.want)
		}
	}
	if got := waitFor(filepath.Join(dir, "missing.yaml")); got != "120s" {
		t.Errorf("missing file: --wait %s, want 120s", got)
	}
}

func TestStartCleansUpOnFailure(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())

	t.Run("kind create fails", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		fr := &fakeRunner{exit: map[string]int{"kind create": 1}}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		if err := rt.Start(context.Background(), spec, sess); err == nil || !strings.Contains(err.Error(), "kind create cluster exited 1") {
			t.Errorf("Start = %v", err)
		}
		if n := len(fr.commands); n != 2 || fr.commands[1].args[0] != "delete" {
			t.Errorf("expected create then delete, got %d commands", n)
		}
	})
	t.Run("setup fails", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		fr := &fakeRunner{exit: map[string]int{"bash": 3}}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		if err := rt.Start(context.Background(), spec, sess); err == nil || !strings.Contains(err.Error(), "setup.sh exited 3") {
			t.Errorf("Start = %v", err)
		}
		if n := len(fr.commands); n != 3 || fr.commands[2].args[0] != "delete" {
			t.Errorf("expected create, setup, delete; got %d commands", n)
		}
		if _, err := os.Stat(sess.KubeconfigPath()); err == nil {
			t.Error("kubeconfig left behind after cleanup")
		}
	})
}

func TestExecAndCheck(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	fr := &fakeRunner{exit: map[string]int{"bash": 1}}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})

	if _, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{}); !errors.Is(err, runtime.ErrNotRunning) {
		t.Errorf("Exec before Start = %v, want ErrNotRunning", err)
	}
	sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
	sess.SetRuntime(keyScenarioDir, spec.Dir)

	res, err := rt.Check(context.Background(), spec, sess, runtime.CheckOptions{})
	if err != nil || res.Passed || !strings.Contains(res.Output, "out:bash") {
		t.Errorf("Check = %+v, %v", res, err)
	}
	if !strings.Contains(fr.scripts[0], "exit 1") {
		t.Errorf("check script = %q", fr.scripts[0])
	}

	fr.err = map[string]error{"bash": errors.New("bash: not found")}
	if _, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "probe"}); err == nil || !strings.Contains(err.Error(), "probe") {
		t.Errorf("Exec error = %v", err)
	}
}

func TestStopIsIdempotentAndPrivate(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	fr := &fakeRunner{}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin", "KUBECONFIG=/home/u/.kube/config"})

	// Before Start the cluster name is derived, so a half-created session
	// can still be cleaned up.
	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Fatal(err)
	}
	del := fr.commands[0]
	want := "kind delete cluster --name sev-" + sess.ID + " --kubeconfig " + sess.KubeconfigPath()
	if got := del.name + " " + strings.Join(del.args, " "); got != want {
		t.Errorf("delete command:\n got %s\nwant %s", got, want)
	}
	if v, _ := envValue(del.env, "KUBECONFIG"); v != sess.KubeconfigPath() {
		t.Errorf("delete KUBECONFIG = %q", v)
	}
	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Errorf("second Stop: %v", err)
	}
	fr.exit = map[string]int{"kind delete": 1}
	if err := rt.Stop(context.Background(), sess); err == nil {
		t.Error("Stop ignored a failing kind delete")
	}
}

func TestShellUsesSessionKubeconfig(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
	sess.SetRuntime(keyCluster, "sev-x")
	if err := os.WriteFile(sess.KubeconfigPath(), []byte("kind: Config\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var gotName string
	var gotArgs, gotEnv []string
	rt, err := New(context.Background(), Options{
		Stderr:   io.Discard,
		run:      (&fakeRunner{}).run,
		lookPath: func(string) (string, error) { return "/usr/bin/x", nil },
		goos:     "darwin",
		environ: func() []string {
			return []string{"PATH=/usr/bin", "SHELL=/bin/zsh", "KUBECONFIG=/home/u/.kube/config", "SEV_CLUSTER=leaked", "EDITOR=vim"}
		},
		interactive: func(ctx context.Context, name string, args, env []string) error {
			gotName, gotArgs, gotEnv = name, args, env
			return nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := rt.Shell(context.Background(), sess, nil); err != nil {
		t.Fatal(err)
	}
	if gotName != "script" || strings.Join(gotArgs, " ") != "-q -a "+sess.TranscriptPath()+" /bin/zsh" {
		t.Errorf("shell command = %s %v", gotName, gotArgs)
	}
	if v, _ := envValue(gotEnv, "KUBECONFIG"); v != sess.KubeconfigPath() {
		t.Errorf("shell KUBECONFIG = %q", v)
	}
	if v, _ := envValue(gotEnv, "SEV_CLUSTER"); v != "sev-x" {
		t.Errorf("shell SEV_CLUSTER = %q, want sev-x", v)
	}
	if v, _ := envValue(gotEnv, "EDITOR"); v != "vim" {
		t.Error("the user's environment was not preserved for the shell")
	}
	for _, kv := range gotEnv {
		if strings.Contains(kv, "/home/u/.kube/config") {
			t.Errorf("user kubeconfig leaked: %s", kv)
		}
	}

	name, args, recorded := shellCommand("linux", "/bin/bash", "/t.log", false)
	if recorded || name != "/bin/bash" || len(args) != 0 {
		t.Errorf("shellCommand without script = %s %v %v", name, args, recorded)
	}
	name, _, recorded = shellCommand("windows", "pwsh", "/t.log", true)
	if recorded || name != "pwsh" {
		t.Errorf("shellCommand on windows = %s %v", name, recorded)
	}
}

func TestResolveNode(t *testing.T) {
	haNodes := []string{
		"sev-ha-control-plane",
		"sev-ha-control-plane2",
		"sev-ha-control-plane3",
		"sev-ha-worker",
	}
	tests := []struct {
		name    string
		cluster string
		nodes   []string
		target  string
		want    string
		wantErr string
	}{
		{
			name:    "exact container name",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "sev-ha-worker",
			want:    "sev-ha-worker",
		},
		{
			name:    "role suffix worker",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "worker",
			want:    "sev-ha-worker",
		},
		{
			name:    "role suffix control-plane",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "control-plane",
			want:    "sev-ha-control-plane",
		},
		{
			name:    "role suffix control-plane3",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "control-plane3",
			want:    "sev-ha-control-plane3",
		},
		{
			name:    "reject arbitrary host container",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "canarybird-control-plane",
			wantErr: "is not part of cluster sev-ha",
		},
		{
			name:    "reject unknown suffix",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "worker99",
			wantErr: "valid nodes:",
		},
		{
			name:    "reject empty target",
			cluster: "sev-ha",
			nodes:   haNodes,
			target:  "  ",
			wantErr: "node name is empty",
		},
		{
			name:    "reject ambiguous suffix",
			cluster: "sev-ha",
			nodes:   []string{"sev-ha-a-worker", "sev-ha-b-worker"},
			target:  "worker",
			wantErr: "is ambiguous",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := resolveNode(tc.cluster, tc.nodes, tc.target)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("resolveNode(%q) = (%q, %v), want error containing %q", tc.target, got, err, tc.wantErr)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Fatalf("resolveNode(%q) = (%q, %v), want (%q, nil)", tc.target, got, err, tc.want)
			}
		})
	}
}

func TestNodeShell(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())

	t.Run("not running before start", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		rt := newTestRuntime(t, &fakeRunner{}, []string{"PATH=/usr/bin"})
		if err := rt.NodeShell(context.Background(), sess, "worker", nil); !errors.Is(err, runtime.ErrNotRunning) {
			t.Fatalf("NodeShell before Start = %v, want ErrNotRunning", err)
		}
	})

	t.Run("attaches via docker exec wrapped in script", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		sess.SetRuntime(keyCluster, "sev-bk")
		sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
		sess.SetRuntime(keyScenarioDir, spec.Dir)
		if err := os.WriteFile(sess.KubeconfigPath(), []byte("kind: Config\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		fr := &fakeRunner{
			stdout: map[string]string{
				"kind get": "sev-bk-control-plane\nsev-bk-worker\n",
			},
		}
		var gotName string
		var gotArgs, gotEnv []string
		rt, err := New(context.Background(), Options{
			Stderr:   io.Discard,
			run:      fr.run,
			lookPath: func(string) (string, error) { return "/usr/bin/x", nil },
			goos:     "darwin",
			environ:  func() []string { return []string{"PATH=/usr/bin", "TERM=xterm-256color"} },
			interactive: func(ctx context.Context, name string, args, env []string) error {
				gotName, gotArgs, gotEnv = name, args, env
				return nil
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := rt.NodeShell(context.Background(), sess, "worker", nil); err != nil {
			t.Fatalf("NodeShell: %v", err)
		}
		if len(fr.commands) != 1 || strings.Join(fr.commands[0].args, " ") != "get nodes --name sev-bk" {
			t.Fatalf("expected kind get nodes --name sev-bk, got %+v", fr.commands)
		}
		wantArgs := "-q -a " + sess.TranscriptPath() + " docker exec -it sev-bk-worker bash"
		if gotName != "script" || strings.Join(gotArgs, " ") != wantArgs {
			t.Errorf("interactive command:\n got %s %s\nwant script %s", gotName, strings.Join(gotArgs, " "), wantArgs)
		}
		if v, _ := envValue(gotEnv, "SEV_CLUSTER"); v != "sev-bk" {
			t.Errorf("NodeShell SEV_CLUSTER = %q, want sev-bk", v)
		}
	})

	t.Run("rejects container outside session cluster without invoking docker", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		sess.SetRuntime(keyCluster, "sev-bk")
		sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
		if err := os.WriteFile(sess.KubeconfigPath(), []byte("kind: Config\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		fr := &fakeRunner{
			stdout: map[string]string{
				"kind get": "sev-bk-control-plane\nsev-bk-worker\n",
			},
		}
		called := false
		rt, err := New(context.Background(), Options{
			Stderr:   io.Discard,
			run:      fr.run,
			lookPath: func(string) (string, error) { return "/usr/bin/x", nil },
			goos:     "linux",
			environ:  func() []string { return []string{"PATH=/usr/bin"} },
			interactive: func(ctx context.Context, name string, args, env []string) error {
				called = true
				return nil
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		err = rt.NodeShell(context.Background(), sess, "canarybird-control-plane", nil)
		if err == nil || !strings.Contains(err.Error(), "not part of cluster sev-bk") {
			t.Fatalf("NodeShell with foreign container = %v", err)
		}
		if called {
			t.Fatal("interactive shell was invoked for a container outside the session cluster")
		}
	})

	t.Run("falls back to direct docker exec without script(1)", func(t *testing.T) {
		sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
		sess.SetRuntime(keyCluster, "sev-bk")
		sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
		if err := os.WriteFile(sess.KubeconfigPath(), []byte("kind: Config\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		fr := &fakeRunner{
			stdout: map[string]string{
				"kind get": "sev-bk-control-plane\n",
			},
		}
		var gotName string
		var gotArgs []string
		rt, err := New(context.Background(), Options{
			Stderr: io.Discard,
			run:    fr.run,
			lookPath: func(name string) (string, error) {
				if name == "script" {
					return "", errors.New("not found")
				}
				return "/usr/bin/" + name, nil
			},
			goos:    "linux",
			environ: func() []string { return []string{"PATH=/usr/bin"} },
			interactive: func(ctx context.Context, name string, args, env []string) error {
				gotName, gotArgs = name, args
				return nil
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := rt.NodeShell(context.Background(), sess, "control-plane", nil); err != nil {
			t.Fatalf("NodeShell: %v", err)
		}
		if gotName != "docker" || strings.Join(gotArgs, " ") != "exec -it sev-bk-control-plane bash" {
			t.Errorf("got %s %v, want docker exec -it sev-bk-control-plane bash", gotName, gotArgs)
		}
	})
}

func TestExecRunnerConcurrentStream(t *testing.T) {
	var stream bytes.Buffer
	res, err := execRunner(context.Background(), command{
		name: "sh",
		args: []string{"-c", "for i in $(seq 1 50); do echo out-$i; echo err-$i >&2; done"},
	}, &stream)
	if err != nil {
		t.Fatalf("execRunner: %v", err)
	}
	if res.exitCode != 0 {
		t.Fatalf("exitCode = %d, want 0", res.exitCode)
	}
	if !strings.Contains(stream.String(), "out-50") || !strings.Contains(stream.String(), "err-50") {
		t.Errorf("stream missing expected stdout/stderr lines: %q", stream.String())
	}
}

func TestExecContextCancellationAndTimeout(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	sess.SetRuntime(keyKubeconfig, sess.KubeconfigPath())
	sess.SetRuntime(keyScenarioDir, spec.Dir)

	t.Run("cancelled", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		fr := &fakeRunner{err: map[string]error{"bash": context.Canceled}}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		_, err := rt.Exec(ctx, sess, []byte("true"), runtime.ExecOptions{Label: "check", Timeout: 5 * time.Second})
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("Exec cancelled error = %v, want errors.Is(context.Canceled)", err)
		}
		if !strings.Contains(err.Error(), "cancelled") {
			t.Errorf("Exec cancelled error = %q, want 'cancelled'", err.Error())
		}
	})

	t.Run("timed out", func(t *testing.T) {
		ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
		defer cancel()
		fr := &fakeRunner{err: map[string]error{"bash": context.DeadlineExceeded}}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		_, err := rt.Exec(ctx, sess, []byte("true"), runtime.ExecOptions{Label: "check", Timeout: 5 * time.Second})
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("Exec timeout error = %v, want errors.Is(context.DeadlineExceeded)", err)
		}
		if !strings.Contains(err.Error(), "timed out after") {
			t.Errorf("Exec timeout error = %q, want 'timed out after'", err.Error())
		}
	})
}
