package main

import (
	"bytes"
	"context"
	"encoding/json"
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

type guidedFakeRuntime struct {
	checkRes runtime.CheckResult
}

func (g *guidedFakeRuntime) Name() string { return "fake" }
func (g *guidedFakeRuntime) Start(_ context.Context, _ *scenario.Spec, _ *session.Session) error {
	return nil
}
func (g *guidedFakeRuntime) Exec(_ context.Context, _ *session.Session, _ []byte, _ runtime.ExecOptions) (runtime.ExecResult, error) {
	return runtime.ExecResult{}, nil
}
func (g *guidedFakeRuntime) Shell(_ context.Context, _ *session.Session, _ io.Writer) error {
	return nil
}
func (g *guidedFakeRuntime) Check(_ context.Context, _ *scenario.Spec, _ *session.Session, _ runtime.CheckOptions) (runtime.CheckResult, error) {
	return g.checkRes, nil
}
func (g *guidedFakeRuntime) Stop(_ context.Context, _ *session.Session) error { return nil }

func writeGuidedTestScenario(t *testing.T, root string) string {
	t.Helper()
	id := "linux/process/guided-sample"
	dir := filepath.Join(root, filepath.FromSlash(id))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{scenario.FileSetup, scenario.FileCheck, scenario.FileSolution, scenario.FileDocker} {
		if err := os.WriteFile(filepath.Join(dir, f), []byte("#!/usr/bin/env bash\nexit 0\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	spec := `spec_version: 1
id: linux/process/guided-sample
title: Guided sample walkthrough
description: Walk through a three-step triage exercise on a Linux host.
track: linux
topic: process
level: beginner
time_limit: 15m
type: guided
steps:
  - title: Inspect the runaway worker
    prompt: Find the runaway process and save its PID to /tmp/runaway.pid.
  - title: Stop the runaway worker
    prompt: Terminate the runaway process without stopping the healthy service.
  - title: Verify the healthy service
    prompt: Confirm the healthy service is still responding on its status file.
hints:
  - Use ps aux to inspect processes.
`
	if err := os.WriteFile(filepath.Join(dir, scenario.FileSpec), []byte(spec), 0o644); err != nil {
		t.Fatal(err)
	}
	return id
}

func TestParseGuidedSteps(t *testing.T) {
	out := strings.Join([]string{
		"STEP 1: PASS - found runaway PID",
		"STEP 2: FAIL - runaway worker is still running",
		"STEP 3: PASS",
		"STEP 99: PASS - out of range ignored",
		"FAIL: stop the runaway worker",
	}, "\n")
	got := parseGuidedSteps(out, 3)
	want := []bool{true, false, true}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("step %d: got %v, want %v", i+1, got[i], want[i])
		}
	}
}

func TestGuidedStartCheckAndList(t *testing.T) {
	scenariosDir := t.TempDir()
	homeDir := t.TempDir()
	id := writeGuidedTestScenario(t, scenariosDir)

	rt := &guidedFakeRuntime{}
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	newTestApp := func() (*app, *bytes.Buffer, *bytes.Buffer) {
		var out, errBuf bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: scenariosDir, home: homeDir},
			out:   &out,
			err:   &errBuf,
			in:    strings.NewReader(""),
			clock: func() time.Time { return now },
			runtimeFactory: func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
				return rt, func() {}, nil
			},
		}
		return a, &out, &errBuf
	}

	t.Run("start prints step 1", func(t *testing.T) {
		a, out, _ := newTestApp()
		cmd := newStartCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{id, "--no-shell"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("start failed: %v", err)
		}
		got := out.String()
		for _, want := range []string{
			"guided walkthrough (3 steps)",
			"Step 1/3: Inspect the runaway worker",
			"Find the runaway process and save its PID",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("start output missing %q\ngot:\n%s", want, got)
			}
		}
	})

	t.Run("check shows partial progress and next step prompt", func(t *testing.T) {
		rt.checkRes = runtime.CheckResult{
			Passed:  false,
			Output:  "STEP 1: PASS\nSTEP 2: FAIL\nFAIL: worker still running\nSTEP 3: FAIL",
			Elapsed: 2 * time.Minute,
		}
		a, out, _ := newTestApp()
		cmd := newCheckCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		err := cmd.Execute()
		var exitErr *exitError
		if !errors.As(err, &exitErr) || exitErr.code != exitCodeFail {
			t.Fatalf("expected exitCodeFail, got %v", err)
		}
		got := out.String()
		for _, want := range []string{
			"Progress (1/3 steps):",
			"[x] Step 1: Inspect the runaway worker",
			"[ ] Step 2: Stop the runaway worker",
			"[ ] Step 3: Verify the healthy service",
			"Next — Step 2/3: Stop the runaway worker",
			"Terminate the runaway process without stopping the healthy service.",
			"NOT YET",
		} {
			if !strings.Contains(got, want) {
				t.Errorf("check output missing %q\ngot:\n%s", want, got)
			}
		}
	})

	t.Run("check shows all passed without next prompt", func(t *testing.T) {
		rt.checkRes = runtime.CheckResult{
			Passed:  true,
			Output:  "STEP 1: PASS\nSTEP 2: PASS\nSTEP 3: PASS\nPASS",
			Elapsed: 3 * time.Minute,
		}
		a, out, _ := newTestApp()
		cmd := newCheckCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		if err := cmd.Execute(); err != nil {
			t.Fatalf("check failed: %v", err)
		}
		got := out.String()
		if !strings.Contains(got, "Progress (3/3 steps):") || !strings.Contains(got, "PASSED") {
			t.Errorf("unexpected pass output:\n%s", got)
		}
		if strings.Contains(got, "Next —") {
			t.Errorf("should not print Next prompt when passed:\n%s", got)
		}
	})

	t.Run("list json includes steps for guided", func(t *testing.T) {
		a, out, _ := newTestApp()
		cmd := newListCmd(a)
		cmd.SetArgs([]string{"--json"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("list --json failed: %v", err)
		}
		var items []scenarioJSON
		if err := json.Unmarshal(out.Bytes(), &items); err != nil {
			t.Fatalf("unmarshal list json: %v", err)
		}
		if len(items) != 1 || items[0].Type != scenario.TypeGuided || len(items[0].Steps) != 3 {
			t.Fatalf("unexpected list json: %+v", items)
		}
	})
}
