package docker

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/policy"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// testLog forwards runtime progress output to the test log.
type testLog struct{ t *testing.T }

func (l testLog) Write(p []byte) (int, error) {
	l.t.Log(strings.TrimRight(string(p), "\n"))
	return len(p), nil
}

// newIntegrationRuntime connects to Docker or skips the test. CI sets
// SEV_REQUIRE_DOCKER=1 so an unreachable daemon fails instead of skipping.
func newIntegrationRuntime(t *testing.T) *Runtime {
	t.Helper()
	rt, err := New(context.Background(), Options{Out: testLog{t}})
	if err != nil {
		if os.Getenv("SEV_REQUIRE_DOCKER") != "" {
			t.Fatalf("Docker is required (SEV_REQUIRE_DOCKER is set) but unavailable: %v", err)
		}
		t.Skipf("Docker unavailable, skipping (set SEV_REQUIRE_DOCKER=1 to make this fatal): %v", err)
	}
	t.Cleanup(func() { _ = rt.Close() })
	return rt
}

// fixtureScenario is a minimal linux scenario whose check always fails, used
// to prove the runtime's hardening independently of real scenario content.
func fixtureScenario(t *testing.T) *scenario.Spec {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "linux", "test", "hardening")
	writeFiles(t, dir, map[string]string{
		"scenario.yaml": `spec_version: 1
id: linux/test/hardening
title: Hardening fixture
description: Fixture used by the Docker runtime integration test to prove the security baseline.
track: linux
topic: test
level: beginner
time_limit: 5m
type: fix
hints:
  - There is nothing to fix here.
`,
		"Dockerfile":  "FROM debian:13-slim\nRUN useradd --create-home --uid 1000 sev\nUSER sev\n",
		"setup.sh":    "#!/usr/bin/env bash\necho \"setup ran as $(id -un) with nonce ${SEV_NONCE}\"\n",
		"check.sh":    "#!/usr/bin/env bash\necho 'FAIL: fixture always fails'\nexit 1\n",
		"solution.sh": "#!/usr/bin/env bash\necho 'this file must never enter the container'\n",
	})
	spec, err := scenario.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	return spec
}

func TestContainerIsHardened(t *testing.T) {
	rt := newIntegrationRuntime(t)
	spec := fixtureScenario(t)
	store := session.NewStore(t.TempDir())
	sess, err := store.Create(spec.ID, spec.Track, spec.Duration())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()

	if err := rt.Start(ctx, spec, sess); err != nil {
		t.Fatalf("Start: %v", err)
	}
	t.Cleanup(func() { _ = rt.Stop(context.Background(), sess) })

	run := func(script string) runtime.ExecResult {
		t.Helper()
		res, err := rt.Exec(ctx, sess, []byte(script), runtime.ExecOptions{Label: "probe", Env: runtime.BaseEnv(spec, sess), Timeout: 30 * time.Second})
		if err != nil {
			t.Fatalf("Exec(%q): %v", script, err)
		}
		return res
	}

	// Non-root.
	if uid := strings.TrimSpace(run("id -u").Stdout); uid == "0" || uid == "" {
		t.Errorf("uid = %q, want a non-root user", uid)
	}

	// No capabilities anywhere, and no way to gain any.
	status := run("cat /proc/self/status").Stdout
	for _, key := range []string{"CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"} {
		if !strings.Contains(status, key+":\t0000000000000000") {
			t.Errorf("%s is not empty:\n%s", key, grepLine(status, key))
		}
	}
	if !strings.Contains(status, "NoNewPrivs:\t1") {
		t.Errorf("NoNewPrivs is not set:\n%s", grepLine(status, "NoNewPrivs"))
	}

	// No network: only the loopback interface exists.
	if ifaces := strings.Fields(run("ls /sys/class/net").Stdout); len(ifaces) != 1 || ifaces[0] != "lo" {
		t.Errorf("network interfaces = %v, want [lo]", ifaces)
	}

	// solution.sh never reaches the environment.
	if found := strings.TrimSpace(run("find / -name solution.sh 2>/dev/null; true").Stdout); found != "" {
		t.Errorf("solution.sh is present in the container at %s", found)
	}

	// Scripts get the SEV_* environment, split streams and real exit codes.
	res := run(`echo "nonce=$SEV_NONCE scenario=$SEV_SCENARIO_ID"; echo oops >&2; exit 3`)
	if res.ExitCode != 3 || !strings.Contains(res.Stdout, "nonce="+sess.Nonce) || !strings.Contains(res.Stdout, "scenario="+spec.ID) || strings.TrimSpace(res.Stderr) != "oops" {
		t.Errorf("exec result = %+v", res)
	}

	// A script that overruns its timeout is killed inside the container.
	slow, err := rt.Exec(ctx, sess, []byte("sleep 30; echo late"), runtime.ExecOptions{Label: "slow", Timeout: 2 * time.Second})
	if err != nil {
		t.Fatalf("slow exec: %v", err)
	}
	if slow.ExitCode != 124 || strings.Contains(slow.Stdout, "late") {
		t.Errorf("timed-out exec = %+v, want exit 124", slow)
	}

	// The daemon's own view of the container matches the policy.
	ins, err := rt.Inspect(ctx, sess)
	if err != nil {
		t.Fatalf("Inspect: %v", err)
	}
	if err := policy.CheckHostConfig(ins.HostConfig, spec.PrivilegeList()); err != nil {
		t.Errorf("daemon host config: %v", err)
	}
	if ins.Config == nil || ins.Config.User != "sev" {
		t.Errorf("container user = %v, want sev", ins.Config)
	}
	if ins.State == nil || !ins.State.Running {
		t.Error("container is not running")
	}
	if ins.HostConfig == nil || len(ins.HostConfig.Binds) != 0 || len(ins.HostConfig.Mounts) != 0 {
		t.Error("container has mounts")
	}

	// Check maps exit 1 to a failed verdict with the script's output.
	verdict, err := rt.Check(ctx, spec, sess, runtime.CheckOptions{})
	if err != nil {
		t.Fatalf("Check: %v", err)
	}
	if verdict.Passed || !strings.Contains(verdict.Output, "FAIL: fixture always fails") {
		t.Errorf("Check = %+v", verdict)
	}

	// Stop removes the container and is idempotent.
	if err := rt.Stop(ctx, sess); err != nil {
		t.Fatalf("Stop: %v", err)
	}
	if err := rt.Stop(ctx, sess); err != nil {
		t.Errorf("second Stop: %v", err)
	}
	if _, err := rt.Inspect(ctx, sess); err == nil {
		t.Error("container still exists after Stop")
	}
}

func TestStartRefusesRootImage(t *testing.T) {
	rt := newIntegrationRuntime(t)
	spec := fixtureScenario(t)
	writeFiles(t, spec.Dir, map[string]string{"Dockerfile": "FROM debian:13-slim\n"})
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()

	err := rt.Start(ctx, spec, sess)
	t.Cleanup(func() { _ = rt.Stop(context.Background(), sess) })
	if err == nil || !strings.Contains(err.Error(), "non-root") {
		t.Fatalf("Start of a root image = %v, want refusal", err)
	}
	if _, err := rt.Inspect(ctx, sess); err == nil {
		t.Error("a container was left behind after the refusal")
	}
}

func grepLine(text, prefix string) string {
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(line, prefix) {
			return line
		}
	}
	return "(line missing)"
}
