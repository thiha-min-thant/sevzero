package vm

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

func testSpec(t *testing.T, extraYAML string) *scenario.Spec {
	t.Helper()
	root := t.TempDir()
	dir := filepath.Join(root, "linux", "systemd", "unit-test")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	specBody := `spec_version: 1
id: linux/systemd/unit-test
title: Unit test VM scenario
description: A minimal VM scenario used to test internal/runtime/vm lifecycle.
track: linux
topic: systemd
level: beginner
time_limit: 15m
type: fix
runtime: vm
hints:
  - Check systemctl status.
` + extraYAML
	if err := os.WriteFile(filepath.Join(dir, scenario.FileSpec), []byte(specBody), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{scenario.FileSetup, scenario.FileCheck, scenario.FileSolution} {
		if err := os.WriteFile(filepath.Join(dir, f), []byte("#!/usr/bin/env bash\necho ok\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	spec, err := scenario.Load(dir)
	if err != nil {
		t.Fatalf("scenario.Load: %v", err)
	}
	return spec
}

func testSession(t *testing.T) *session.Session {
	t.Helper()
	dir := t.TempDir()
	return &session.Session{
		ID:         "unit-test-1234abcd",
		ScenarioID: "linux/systemd/unit-test",
		Track:      scenario.TrackLinux,
		StartedAt:  time.Now(),
		TimeLimit:  session.Duration(15 * time.Minute),
		State:      session.StateActive,
		Nonce:      "deadbeef01234567",
		Dir:        dir,
	}
}

func TestNewChecksLimactl(t *testing.T) {
	t.Parallel()
	_, err := New(context.Background(), Options{
		lookPath: func(string) (string, error) { return "", errors.New("not found") },
	})
	if err == nil || !strings.Contains(err.Error(), "limactl not found") {
		t.Fatalf("New without limactl = %v", err)
	}

	rt, err := New(context.Background(), Options{
		lookPath: func(string) (string, error) { return "/usr/local/bin/limactl", nil },
	})
	if err != nil {
		t.Fatalf("New with limactl: %v", err)
	}
	if rt.Name() != scenario.RuntimeVM {
		t.Errorf("Name() = %q, want %q", rt.Name(), scenario.RuntimeVM)
	}
}

func TestRenderTemplateIsolationAndDisks(t *testing.T) {
	t.Parallel()
	spec := testSpec(t, "vm:\n  cpus: 3\n  memory: 4GiB\n  disk: 15GiB\n  extra_disks:\n    - name: ledger-data\n      size: 2GiB\n")

	darwinYAML := RenderTemplate(ParamsForSpec(spec, "darwin", []string{"sev-s1-ledger-data"}))
	for _, want := range []string{
		`vmType: "vz"`,
		"cpus: 3",
		`memory: "4GiB"`,
		`disk: "15GiB"`,
		"mounts: []",
		"forwardAgent: false",
		"ignore: true",
		"system: false",
		`name: "sev-s1-ledger-data"`,
		"format: false",
		"sha512:",
		"useradd --create-home --shell /bin/bash sev",
	} {
		if !strings.Contains(darwinYAML, want) {
			t.Errorf("darwin template missing %q:\n%s", want, darwinYAML)
		}
	}

	linuxYAML := RenderTemplate(ParamsForSpec(nil, "linux", nil))
	if !strings.Contains(linuxYAML, `vmType: "qemu"`) {
		t.Errorf("linux template missing qemu vmType:\n%s", linuxYAML)
	}
	if strings.Contains(linuxYAML, "additionalDisks:") {
		t.Errorf("unexpected additionalDisks when none configured:\n%s", linuxYAML)
	}
}

func TestStartExecCheckStopLifecycle(t *testing.T) {
	t.Parallel()
	spec := testSpec(t, "privileges:\n  - root\nvm:\n  extra_disks:\n    - name: data\n      size: 2GiB\n")
	sess := testSession(t)

	var calls []string
	var stdinSeen []string
	rt, err := New(context.Background(), Options{
		Out:      &bytes.Buffer{},
		goos:     "darwin",
		lookPath: func(string) (string, error) { return "/opt/homebrew/bin/limactl", nil },
		environ:  func() []string { return []string{"PATH=/usr/bin"} },
		run: func(_ context.Context, c command, _ io.Writer) (result, error) {
			calls = append(calls, c.name+" "+strings.Join(c.args, " "))
			if c.stdin != nil {
				b, _ := io.ReadAll(c.stdin)
				stdinSeen = append(stdinSeen, string(b))
			}
			return result{exitCode: 0, stdout: "PASS: healthy\n"}, nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	if err := rt.Start(context.Background(), spec, sess); err != nil {
		t.Fatalf("Start: %v", err)
	}
	if sess.Runtime[keyDriver] != scenario.RuntimeVM {
		t.Errorf("driver = %q, want vm", sess.Runtime[keyDriver])
	}
	if sess.Runtime[keyVMRoot] != "true" {
		t.Errorf("vm_root = %q, want true", sess.Runtime[keyVMRoot])
	}
	if _, err := os.Stat(sess.Runtime[keyVMConfig]); err != nil {
		t.Errorf("lima.yaml not written: %v", err)
	}
	if len(stdinSeen) != 1 || !strings.Contains(stdinSeen[0], "echo ok") {
		t.Errorf("setup.sh not streamed on stdin: %v", stdinSeen)
	}

	chk, err := rt.Check(context.Background(), spec, sess, runtime.CheckOptions{})
	if err != nil {
		t.Fatalf("Check: %v", err)
	}
	if !chk.Passed || !strings.Contains(chk.Output, "PASS: healthy") {
		t.Errorf("Check = %+v", chk)
	}

	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Fatalf("Stop: %v", err)
	}

	joined := strings.Join(calls, "\n")
	for _, want := range []string{
		"limactl disk create sev-unit-test-1234abcd-data --size 2GiB",
		"limactl start --tty=false --name=sev-unit-test-1234abcd",
		"limactl shell --workdir /home/sev sev-unit-test-1234abcd -- sudo env",
		"limactl delete --force sev-unit-test-1234abcd",
		"limactl disk delete --force sev-unit-test-1234abcd-data",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("calls missing %q:\n%s", want, joined)
		}
	}
}

func TestStartFailureCleansUp(t *testing.T) {
	t.Parallel()

	t.Run("missing session dir", func(t *testing.T) {
		rt, _ := New(context.Background(), Options{lookPath: func(string) (string, error) { return "/bin/limactl", nil }})
		sess := testSession(t)
		sess.Dir = ""
		if err := rt.Start(context.Background(), testSpec(t, ""), sess); err == nil {
			t.Fatal("expected error for empty sess.Dir")
		}
	})

	t.Run("disk create fails rolls back prior disk", func(t *testing.T) {
		spec := testSpec(t, "vm:\n  extra_disks:\n    - name: d1\n      size: 1GiB\n    - name: d2\n      size: 1GiB\n")
		sess := testSession(t)
		var deleted []string
		n := 0
		rt, _ := New(context.Background(), Options{
			lookPath: func(string) (string, error) { return "/bin/limactl", nil },
			run: func(_ context.Context, c command, _ io.Writer) (result, error) {
				if len(c.args) >= 2 && c.args[0] == "disk" && c.args[1] == "create" {
					n++
					if n == 2 {
						return result{exitCode: 1, stderr: "disk full"}, nil
					}
				}
				if len(c.args) >= 2 && c.args[0] == "disk" && c.args[1] == "delete" {
					deleted = append(deleted, c.args[3])
				}
				return result{}, nil
			},
		})
		err := rt.Start(context.Background(), spec, sess)
		if err == nil || !strings.Contains(err.Error(), "disk full") {
			t.Fatalf("Start = %v, want disk full", err)
		}
		if len(deleted) != 1 || !strings.HasSuffix(deleted[0], "-d1") {
			t.Errorf("rollback deleted = %v, want d1", deleted)
		}
	})

	t.Run("limactl start fails stops instance", func(t *testing.T) {
		spec := testSpec(t, "")
		sess := testSession(t)
		stopped := false
		rt, _ := New(context.Background(), Options{
			lookPath: func(string) (string, error) { return "/bin/limactl", nil },
			run: func(_ context.Context, c command, _ io.Writer) (result, error) {
				if c.args[0] == "start" {
					return result{exitCode: 1, stderr: "boot timeout"}, nil
				}
				if c.args[0] == "delete" {
					stopped = true
				}
				return result{}, nil
			},
		})
		if err := rt.Start(context.Background(), spec, sess); err == nil || !strings.Contains(err.Error(), "boot timeout") {
			t.Fatalf("Start = %v", err)
		}
		if !stopped {
			t.Error("expected Stop cleanup after limactl start failure")
		}
	})

	t.Run("setup.sh non-zero stops instance", func(t *testing.T) {
		spec := testSpec(t, "")
		sess := testSession(t)
		stopped := false
		rt, _ := New(context.Background(), Options{
			lookPath: func(string) (string, error) { return "/bin/limactl", nil },
			run: func(_ context.Context, c command, _ io.Writer) (result, error) {
				if c.args[0] == "shell" {
					return result{exitCode: 1, stderr: "setup broke"}, nil
				}
				if c.args[0] == "delete" {
					stopped = true
				}
				return result{}, nil
			},
		})
		if err := rt.Start(context.Background(), spec, sess); err == nil || !strings.Contains(err.Error(), "setup.sh exited 1") {
			t.Fatalf("Start = %v", err)
		}
		if !stopped {
			t.Error("expected Stop cleanup after setup.sh failure")
		}
	})
}

func TestExecAndStopEdgeCases(t *testing.T) {
	t.Parallel()
	sess := testSession(t)

	rt, _ := New(context.Background(), Options{
		lookPath: func(string) (string, error) { return "/bin/limactl", nil },
		run: func(_ context.Context, c command, _ io.Writer) (result, error) {
			if c.args[0] == "shell" {
				return result{exitCode: 1, stderr: `instance "sev-x" does not exist`}, nil
			}
			if c.args[0] == "delete" {
				return result{exitCode: 1, stderr: "instance does not exist"}, nil
			}
			return result{}, nil
		},
	})

	// Empty runtime handle returns ErrNotRunning.
	if _, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{}); !errors.Is(err, runtime.ErrNotRunning) {
		t.Fatalf("Exec without instance = %v, want ErrNotRunning", err)
	}

	sess.SetRuntime(keyVMInstance, "sev-x")
	if _, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "check"}); !errors.Is(err, runtime.ErrNotRunning) {
		t.Fatalf("Exec missing instance = %v, want ErrNotRunning", err)
	}

	// Stop is idempotent when instance is already absent.
	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Fatalf("Stop idempotent = %v", err)
	}
}

func TestShellModesAndTranscript(t *testing.T) {
	t.Parallel()
	sess := testSession(t)

	var gotName string
	var gotArgs []string
	rt, _ := New(context.Background(), Options{
		goos: "darwin",
		lookPath: func(bin string) (string, error) {
			return "/usr/bin/" + bin, nil
		},
		interactive: func(_ context.Context, name string, args, _ []string) error {
			gotName = name
			gotArgs = args
			return nil
		},
	})

	if err := rt.Shell(context.Background(), sess, nil); !errors.Is(err, runtime.ErrNotRunning) {
		t.Fatalf("Shell without instance = %v", err)
	}

	sess.SetRuntime(keyVMInstance, "sev-unit")
	// Non-root with transcript wraps in script(1).
	if err := rt.Shell(context.Background(), sess, &bytes.Buffer{}); err != nil {
		t.Fatalf("Shell non-root: %v", err)
	}
	if gotName != "/usr/bin/script" || !strings.Contains(strings.Join(gotArgs, " "), "sudo -iu sev") {
		t.Errorf("non-root shell = %s %v", gotName, gotArgs)
	}

	// Root without transcript calls limactl directly with sudo -i.
	sess.SetRuntime(keyVMRoot, "true")
	if err := rt.Shell(context.Background(), sess, nil); err != nil {
		t.Fatalf("Shell root: %v", err)
	}
	if gotName != "limactl" || !strings.Contains(strings.Join(gotArgs, " "), "sudo -i") {
		t.Errorf("root shell = %s %v", gotName, gotArgs)
	}
}

func TestExecRunnerRealProcess(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	res, err := execRunner(context.Background(), command{
		name: "sh",
		args: []string{"-c", "echo hi; exit 0"},
	}, &buf)
	if err != nil || res.exitCode != 0 || strings.TrimSpace(res.stdout) != "hi" || strings.TrimSpace(buf.String()) != "hi" {
		t.Fatalf("execRunner ok = %+v, err=%v, buf=%q", res, err, buf.String())
	}

	res2, err := execRunner(context.Background(), command{
		name: "sh",
		args: []string{"-c", "echo boom >&2; exit 2"},
	}, nil)
	if err != nil || res2.exitCode != 2 || !strings.Contains(res2.stderr, "boom") {
		t.Fatalf("execRunner exit 2 = %+v, err=%v", res2, err)
	}
}
