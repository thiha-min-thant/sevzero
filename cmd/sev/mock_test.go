package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/mock"
	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

type fakeRuntime struct {
	name          string
	startDuration time.Duration
	warmCreateDur time.Duration
	warmStartDur  time.Duration
	advance       func(time.Duration)
	started       []string
	shelled       []string
	stopped       []string
	warmCreated   []string
	warmDeleted   []string
	warmStarted   []string
	warmStartedOn map[string]string // scenarioID -> clusterName
}

func (f *fakeRuntime) Name() string { return f.name }

func (f *fakeRuntime) Start(_ context.Context, spec *scenario.Spec, _ *session.Session) error {
	f.started = append(f.started, spec.ID)
	if f.advance != nil && f.startDuration > 0 {
		f.advance(f.startDuration)
	}
	return nil
}

func (f *fakeRuntime) CreateWarmCluster(_ context.Context, name, kubeconfig string) error {
	f.warmCreated = append(f.warmCreated, name)
	if err := os.MkdirAll(filepath.Dir(kubeconfig), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(kubeconfig, []byte("apiVersion: v1\nkind: Config\n"), 0o600); err != nil {
		return err
	}
	if f.advance != nil && f.warmCreateDur > 0 {
		f.advance(f.warmCreateDur)
	}
	return nil
}

func (f *fakeRuntime) DeleteWarmCluster(_ context.Context, name, kubeconfig string) error {
	f.warmDeleted = append(f.warmDeleted, name)
	if kubeconfig != "" {
		_ = os.Remove(kubeconfig)
	}
	return nil
}

func (f *fakeRuntime) StartOnWarmCluster(_ context.Context, spec *scenario.Spec, sess *session.Session, clusterName, kubeconfig string) error {
	f.warmStarted = append(f.warmStarted, spec.ID)
	if f.warmStartedOn == nil {
		f.warmStartedOn = map[string]string{}
	}
	f.warmStartedOn[spec.ID] = clusterName
	sess.SetRuntime("cluster_name", clusterName)
	sess.SetRuntime("kubeconfig", kubeconfig)
	sess.SetRuntime("shared_cluster", "true")
	if f.advance != nil && f.warmStartDur > 0 {
		f.advance(f.warmStartDur)
	}
	return nil
}

func (f *fakeRuntime) Exec(_ context.Context, _ *session.Session, _ []byte, _ runtime.ExecOptions) (runtime.ExecResult, error) {
	return runtime.ExecResult{}, nil
}

func (f *fakeRuntime) Shell(_ context.Context, sess *session.Session, _ io.Writer) error {
	f.shelled = append(f.shelled, sess.ScenarioID)
	return nil
}

func (f *fakeRuntime) Check(_ context.Context, _ *scenario.Spec, _ *session.Session, _ runtime.CheckOptions) (runtime.CheckResult, error) {
	return runtime.CheckResult{}, nil
}

func (f *fakeRuntime) Stop(_ context.Context, sess *session.Session) error {
	f.stopped = append(f.stopped, sess.ScenarioID)
	return nil
}

func writeTestScenario(t *testing.T, root, id, timeLimit string, exams []string, extraPriv bool) {
	t.Helper()
	dir := filepath.Join(root, filepath.FromSlash(id))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(id, "/")
	track, topic := parts[0], parts[1]
	var examsYAML strings.Builder
	for _, ex := range exams {
		fmt.Fprintf(&examsYAML, "  - %s\n", ex)
	}
	privYAML := ""
	if extraPriv {
		privYAML = "privileges: [root]\n"
	}
	manifest := fmt.Sprintf(`spec_version: 1
id: %s
title: Test %s
track: %s
topic: %s
type: fix
level: beginner
time_limit: %s
description: Test scenario %s.
hints:
  - Check the cluster state.
exams:
%s%s`, id, id, track, topic, timeLimit, id, examsYAML.String(), privYAML)
	if err := os.WriteFile(filepath.Join(dir, "scenario.yaml"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"setup.sh", "check.sh", "solution.sh"} {
		if err := os.WriteFile(filepath.Join(dir, f), []byte("#!/usr/bin/env bash\nexit 0\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if track == scenario.TrackK8s {
		if err := os.WriteFile(filepath.Join(dir, "cluster.yaml"), []byte("kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(dir, "manifests"), 0o755); err != nil {
			t.Fatal(err)
		}
	} else {
		if err := os.WriteFile(filepath.Join(dir, "Dockerfile"), []byte("FROM alpine:3.20\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func runMockCmd(a *app, args ...string) error {
	cmd := newMockCmd(a)
	cmd.SilenceUsage = true
	cmd.SilenceErrors = true
	cmd.SetArgs(args)
	return cmd.Execute()
}

func newTestMockEnv(t *testing.T) (*app, *fakeRuntime, *time.Time, *bytes.Buffer, *bytes.Buffer) {
	t.Helper()
	scenariosDir := t.TempDir()
	homeDir := t.TempDir()

	// Create short (10m) and long (25m) CKA scenarios across domains, plus one outside CKA.
	writeTestScenario(t, scenariosDir, "k8s/storage/short-pvc", "10m", []string{"cka/storage"}, false)
	writeTestScenario(t, scenariosDir, "k8s/storage/long-pvc", "25m", []string{"cka/storage"}, false)
	writeTestScenario(t, scenariosDir, "k8s/workloads/short-deploy", "12m", []string{"cka/workloads-and-scheduling"}, false)
	writeTestScenario(t, scenariosDir, "k8s/workloads/long-deploy", "25m", []string{"cka/workloads-and-scheduling"}, false)
	writeTestScenario(t, scenariosDir, "k8s/networking/short-net", "15m", []string{"cka/servicing-and-networking"}, false)
	writeTestScenario(t, scenariosDir, "k8s/networking/long-net", "25m", []string{"cka/servicing-and-networking"}, false)
	writeTestScenario(t, scenariosDir, "linux/io/priv-task", "10m", []string{"cka/troubleshooting"}, true)
	writeTestScenario(t, scenariosDir, "k8s/other/unrelated", "10m", []string{"ckad/application-deployment"}, false)

	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	rt := &fakeRuntime{
		name:          "fake",
		startDuration: 75 * time.Second,
		advance:       func(d time.Duration) { now = now.Add(d) },
	}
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
	return a, rt, &now, &out, &errBuf
}

func TestMockShortFlagAndBackwardCompatibility(t *testing.T) {
	a, _, _, out, _ := newTestMockEnv(t)

	// --short without an exam is rejected.
	if err := runMockCmd(a, "--short"); err == nil || !strings.Contains(err.Error(), "--short") {
		t.Fatalf("expected --short without exam to fail, got %v", err)
	}

	// --short on multiple-choice exam is rejected.
	if err := runMockCmd(a, "kcna", "--short"); err == nil || !strings.Contains(err.Error(), "hands-on") {
		t.Fatalf("expected --short on kcna to fail, got %v", err)
	}

	// Start a hands-on sitting with --short.
	out.Reset()
	if err := runMockCmd(a, "cka", "--short", "--minutes", "60", "--seed", "1"); err != nil {
		t.Fatalf("sev mock cka --short: %v", err)
	}
	sitting, err := mock.Load(a.opts.home)
	if err != nil || sitting == nil {
		t.Fatalf("Load sitting: %v, %v", sitting, err)
	}
	for _, it := range sitting.Items {
		if time.Duration(it.Limit) > mock.ShortLimit {
			t.Errorf("--short drew %s (%s > %s)", it.Scenario, time.Duration(it.Limit), mock.ShortLimit)
		}
	}

	// Backward-compatible `sev mock` status works with no arguments.
	out.Reset()
	if err := runMockCmd(a); err != nil {
		t.Fatalf("sev mock status: %v", err)
	}
	if !strings.Contains(out.String(), "CKA mock sitting") {
		t.Fatalf("unexpected status output:\n%s", out.String())
	}

	// Backward-compatible `sev mock --end` closes the sitting and keeps wording caveat.
	out.Reset()
	if err := runMockCmd(a, "--end"); err != nil {
		t.Fatalf("sev mock --end: %v", err)
	}
	if !strings.Contains(out.String(), mockCaveat) {
		t.Fatalf("expected mock caveat in --end output, got:\n%s", out.String())
	}
}

func TestMockStartupCreditOnStartAndStatus(t *testing.T) {
	a, _, now, out, _ := newTestMockEnv(t)

	// Start a 60m CKA sitting.
	if err := runMockCmd(a, "cka", "--short", "--minutes", "60", "--seed", "2"); err != nil {
		t.Fatalf("start mock: %v", err)
	}
	sitting, err := mock.Load(a.opts.home)
	if err != nil || sitting == nil || len(sitting.Items) == 0 {
		t.Fatalf("Load sitting: %v, %v", sitting, err)
	}
	first := sitting.Items[0].Scenario

	// Advance 5m before starting the scenario.
	*now = now.Add(5 * time.Minute)
	out.Reset()
	if err := a.startScenario(context.Background(), first, true, true); err != nil {
		t.Fatalf("startScenario(%s): %v", first, err)
	}
	if !strings.Contains(out.String(), "+1m15s cluster startup credited") {
		t.Fatalf("expected startup credit message in start output, got:\n%s", out.String())
	}

	// Persisted sitting has 75s StartupCredit, so remaining time is still 55m.
	sitting, err = mock.Load(a.opts.home)
	if err != nil {
		t.Fatal(err)
	}
	if time.Duration(sitting.StartupCredit) != 75*time.Second {
		t.Fatalf("StartupCredit = %s, want 1m15s", time.Duration(sitting.StartupCredit))
	}
	if got := sitting.Remaining(*now); got != 55*time.Minute {
		t.Fatalf("Remaining = %s, want 55m", got)
	}

	// Starting a scenario NOT in the sitting does not credit startup time.
	if err := a.startScenario(context.Background(), "k8s/other/unrelated", true, true); err != nil {
		t.Fatalf("startScenario(unrelated): %v", err)
	}
	sitting, err = mock.Load(a.opts.home)
	if err != nil {
		t.Fatal(err)
	}
	if time.Duration(sitting.StartupCredit) != 75*time.Second {
		t.Fatalf("unrelated scenario changed StartupCredit to %s", time.Duration(sitting.StartupCredit))
	}

	// `sev mock` status displays the credited startup time transparently.
	out.Reset()
	if err := runMockCmd(a); err != nil {
		t.Fatalf("sev mock status: %v", err)
	}
	if !strings.Contains(out.String(), "(+1m15s cluster startup credited)") {
		t.Fatalf("expected startup credit in status output, got:\n%s", out.String())
	}
}

func TestMockNextFlow(t *testing.T) {
	a, rt, now, out, _ := newTestMockEnv(t)

	// Put a deterministic 3-item sitting on file (including one with extra privileges).
	start := *now
	sitting := &mock.Sitting{
		Exam:     "cka",
		Seed:     1,
		Started:  start,
		Deadline: start.Add(60 * time.Minute),
		Items: []mock.Item{
			{Scenario: "k8s/storage/short-pvc", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "linux/io/priv-task", Domain: "troubleshooting", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "k8s/networking/short-net", Domain: "servicing-and-networking", Limit: session.Duration(15 * time.Minute)},
		},
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		t.Fatal(err)
	}

	// 1. First `sev mock next --no-shell` starts item 1 and credits startup time.
	out.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("first mock next: %v", err)
	}
	if len(rt.started) != 1 || rt.started[0] != "k8s/storage/short-pvc" {
		t.Fatalf("started = %v, want [k8s/storage/short-pvc]", rt.started)
	}
	if !strings.Contains(out.String(), "+1m15s cluster startup credited") {
		t.Fatalf("expected startup credit in mock next output, got:\n%s", out.String())
	}

	// 2. Running `sev mock next` again while item 1 is still active and unpassed refuses to duplicate.
	if err := runMockCmd(a, "next", "--no-shell"); err == nil || !strings.Contains(err.Error(), "already running") {
		t.Fatalf("expected already-running error, got %v", err)
	}

	// 3. Mark item 1 as passed in runs.jsonl (while its session is still active).
	active, err := a.store().Active()
	if err != nil || len(active) != 1 {
		t.Fatalf("active sessions = %v, %v", active, err)
	}
	sess1 := active[0]
	*now = now.Add(3 * time.Minute)
	if err := a.store().Record(session.Record{
		At: *now, Event: "check", SessionID: sess1.ID, ScenarioID: sess1.ScenarioID, Passed: boolPtr(true),
	}); err != nil {
		t.Fatal(err)
	}

	// 4. Next `sev mock next` (with shell enabled!) stops passed item 1, starts item 2
	//    (with --yes so extra privileges do not prompt), and opens the shell.
	out.Reset()
	if err := runMockCmd(a, "next"); err != nil {
		t.Fatalf("second mock next: %v", err)
	}
	if len(rt.stopped) != 1 || rt.stopped[0] != "k8s/storage/short-pvc" {
		t.Fatalf("stopped = %v, want [k8s/storage/short-pvc]", rt.stopped)
	}
	if len(rt.started) != 2 || rt.started[1] != "linux/io/priv-task" {
		t.Fatalf("started = %v, want item 2 started", rt.started)
	}
	if len(rt.shelled) != 1 || rt.shelled[0] != "linux/io/priv-task" {
		t.Fatalf("shelled = %v, want [linux/io/priv-task]", rt.shelled)
	}
	// Total credited startup time should now be 2m30s.
	loaded, err := mock.Load(a.opts.home)
	if err != nil {
		t.Fatal(err)
	}
	if time.Duration(loaded.StartupCredit) != 150*time.Second {
		t.Fatalf("StartupCredit = %s, want 2m30s", time.Duration(loaded.StartupCredit))
	}

	// 5. `--stop-previous` stops an unpassed active mock session before starting.
	if err := runMockCmd(a, "next", "--stop-previous", "--no-shell"); err != nil {
		t.Fatalf("mock next --stop-previous: %v", err)
	}
	if len(rt.stopped) != 2 || rt.stopped[1] != "linux/io/priv-task" {
		t.Fatalf("stopped = %v, want linux/io/priv-task stopped", rt.stopped)
	}

	// 6. Pass item 2 and item 3; `sev mock next` should print summary and start nothing.
	active, _ = a.store().Active()
	sess2 := active[0]
	*now = now.Add(2 * time.Minute)
	_ = a.store().Record(session.Record{At: *now, Event: "check", SessionID: sess2.ID, ScenarioID: "linux/io/priv-task", Passed: boolPtr(true)})
	_ = a.store().Record(session.Record{At: *now, Event: "start", SessionID: "s3", ScenarioID: "k8s/networking/short-net"})
	_ = a.store().Record(session.Record{At: *now, Event: "check", SessionID: "s3", ScenarioID: "k8s/networking/short-net", Passed: boolPtr(true)})

	startedBefore := len(rt.started)
	out.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("mock next after all passed: %v", err)
	}
	if len(rt.started) != startedBefore {
		t.Fatalf("started a new scenario when all were already passed: %v", rt.started)
	}
	if !strings.Contains(out.String(), "All 3 scenarios in the CKA mock sitting have passed") || !strings.Contains(out.String(), mockCaveat) {
		t.Fatalf("expected completion summary and caveat, got:\n%s", out.String())
	}
}

func TestMockNextWhenClockExpiredPrintsSummary(t *testing.T) {
	a, rt, now, out, _ := newTestMockEnv(t)

	start := *now
	sitting := &mock.Sitting{
		Exam:     "cka",
		Seed:     1,
		Started:  start,
		Deadline: start.Add(60 * time.Minute),
		Items: []mock.Item{
			{Scenario: "k8s/storage/short-pvc", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		},
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		t.Fatal(err)
	}

	// Advance past deadline.
	*now = start.Add(65 * time.Minute)
	out.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("mock next after expiry: %v", err)
	}
	if len(rt.started) != 0 {
		t.Fatalf("expected no scenario started after clock expired, got %v", rt.started)
	}
	if !strings.Contains(out.String(), "over since") || !strings.Contains(out.String(), mockCaveat) {
		t.Fatalf("expected expired sitting summary and caveat, got:\n%s", out.String())
	}
}

func runStopCmd(a *app, args ...string) error {
	cmd := newStopCmd(a)
	cmd.SilenceUsage = true
	cmd.SilenceErrors = true
	cmd.SetArgs(args)
	return cmd.Execute()
}

func TestMockWarmFlagValidation(t *testing.T) {
	a, rt, _, out, _ := newTestMockEnv(t)

	if err := runMockCmd(a, "--warm"); err == nil || !strings.Contains(err.Error(), "--warm") {
		t.Fatalf("expected --warm without exam to fail, got %v", err)
	}
	if err := runMockCmd(a, "kcna", "--warm"); err == nil || !strings.Contains(err.Error(), "hands-on") {
		t.Fatalf("expected --warm on kcna to fail, got %v", err)
	}

	out.Reset()
	if err := runMockCmd(a, "cka", "--warm", "--short", "--minutes", "60", "--seed", "1"); err != nil {
		t.Fatalf("sev mock cka --warm: %v", err)
	}
	if !strings.Contains(out.String(), "Warm cluster mode") {
		t.Fatalf("expected warm cluster note in output, got:\n%s", out.String())
	}
	sitting, err := mock.Load(a.opts.home)
	if err != nil || sitting == nil {
		t.Fatalf("Load sitting: %v, %v", sitting, err)
	}
	if !sitting.Warm {
		t.Fatal("expected sitting.Warm = true")
	}
	if len(rt.warmCreated) != 0 {
		t.Fatalf("expected warm cluster to be created lazily on first compatible scenario, got %v", rt.warmCreated)
	}
}

func TestMockWarmClusterReuseFallbackAndTeardown(t *testing.T) {
	a, rt, now, out, errBuf := newTestMockEnv(t)
	rt.warmCreateDur = 60 * time.Second
	rt.warmStartDur = 10 * time.Second

	// Add a multi-node scenario (incompatible with warm cluster) to the scenarios dir.
	writeTestScenario(t, a.opts.scenariosDir, "k8s/scheduling/multi-node", "10m", []string{"cka/workloads-and-scheduling"}, false)
	multiCluster := filepath.Join(a.opts.scenariosDir, "k8s", "scheduling", "multi-node", "cluster.yaml")
	if err := os.WriteFile(multiCluster, []byte("kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n  - role: worker\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// Put a warm sitting on file with: compatible k8s, multi-node k8s, linux, compatible k8s.
	start := *now
	sitting := &mock.Sitting{
		Exam:     "cka",
		Seed:     1,
		Started:  start,
		Deadline: start.Add(60 * time.Minute),
		Warm:     true,
		Items: []mock.Item{
			{Scenario: "k8s/storage/short-pvc", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "k8s/scheduling/multi-node", Domain: "workloads-and-scheduling", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "linux/io/priv-task", Domain: "troubleshooting", Limit: session.Duration(10 * time.Minute)},
			{Scenario: "k8s/networking/short-net", Domain: "servicing-and-networking", Limit: session.Duration(15 * time.Minute)},
		},
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		t.Fatal(err)
	}

	// 1. First compatible scenario creates the warm cluster and credits its startup time (60s + 10s = 70s).
	out.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("first warm mock next: %v", err)
	}
	if len(rt.warmCreated) != 1 || !strings.HasPrefix(rt.warmCreated[0], "sev-mock-") {
		t.Fatalf("warmCreated = %v, want 1 sev-mock-* cluster", rt.warmCreated)
	}
	warmName := rt.warmCreated[0]
	if len(rt.warmStarted) != 1 || rt.warmStarted[0] != "k8s/storage/short-pvc" {
		t.Fatalf("warmStarted = %v, want [k8s/storage/short-pvc]", rt.warmStarted)
	}
	if len(rt.started) != 0 {
		t.Fatalf("isolated started = %v, want empty", rt.started)
	}
	loaded, err := mock.Load(a.opts.home)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.WarmCluster != warmName || !strings.HasPrefix(loaded.WarmKubeconfig, filepath.Join(a.opts.home, "warm", warmName)) {
		t.Fatalf("persisted warm handles = (%q, %q)", loaded.WarmCluster, loaded.WarmKubeconfig)
	}
	if time.Duration(loaded.StartupCredit) != 70*time.Second {
		t.Fatalf("StartupCredit = %s, want 1m10s", time.Duration(loaded.StartupCredit))
	}

	// Starting a second compatible scenario while item 1 is still active on the warm cluster is refused.
	if err := a.startScenario(context.Background(), "k8s/networking/short-net", true, true); err == nil || !strings.Contains(err.Error(), "currently in use") {
		t.Fatalf("expected warm cluster in-use error, got %v", err)
	}

	// `sev mock` status displays the active warm cluster.
	out.Reset()
	if err := runMockCmd(a); err != nil {
		t.Fatalf("sev mock status: %v", err)
	}
	if !strings.Contains(out.String(), "Warm cluster: "+warmName) {
		t.Fatalf("expected active warm cluster in status output, got:\n%s", out.String())
	}

	// 2. Pass item 1 -> next stops item 1 (without deleting warm cluster) and falls back to isolated for multi-node.
	active, _ := a.store().Active()
	sess1 := active[0]
	*now = now.Add(2 * time.Minute)
	_ = a.store().Record(session.Record{At: *now, Event: "check", SessionID: sess1.ID, ScenarioID: sess1.ScenarioID, Passed: boolPtr(true)})

	errBuf.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("second warm mock next (multi-node): %v", err)
	}
	if len(rt.warmDeleted) != 0 {
		t.Fatalf("warm cluster deleted prematurely: %v", rt.warmDeleted)
	}
	if len(rt.started) != 1 || rt.started[0] != "k8s/scheduling/multi-node" {
		t.Fatalf("isolated started = %v, want [k8s/scheduling/multi-node]", rt.started)
	}
	if !strings.Contains(errBuf.String(), "Warm cluster skipped") {
		t.Fatalf("expected fallback notice in stderr, got:\n%s", errBuf.String())
	}

	// 3. Pass item 2 -> next starts Linux scenario isolated.
	active, _ = a.store().Active()
	sess2 := active[0]
	*now = now.Add(2 * time.Minute)
	_ = a.store().Record(session.Record{At: *now, Event: "check", SessionID: sess2.ID, ScenarioID: sess2.ScenarioID, Passed: boolPtr(true)})

	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("third warm mock next (linux): %v", err)
	}
	if len(rt.started) != 2 || rt.started[1] != "linux/io/priv-task" {
		t.Fatalf("isolated started = %v, want linux/io/priv-task second", rt.started)
	}

	// 4. Pass item 3 -> next REUSES the same warm cluster for item 4!
	active, _ = a.store().Active()
	sess3 := active[0]
	*now = now.Add(2 * time.Minute)
	_ = a.store().Record(session.Record{At: *now, Event: "check", SessionID: sess3.ID, ScenarioID: sess3.ScenarioID, Passed: boolPtr(true)})

	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("fourth warm mock next (reuse): %v", err)
	}
	if len(rt.warmCreated) != 1 {
		t.Fatalf("warmCreated = %v, want still only 1 warm cluster created", rt.warmCreated)
	}
	if len(rt.warmStarted) != 2 || rt.warmStarted[1] != "k8s/networking/short-net" || rt.warmStartedOn["k8s/networking/short-net"] != warmName {
		t.Fatalf("warmStarted = %v (%v), want k8s/networking/short-net on %s", rt.warmStarted, rt.warmStartedOn, warmName)
	}

	// 5. `sev mock --end` tears down the warm cluster and stops active sessions on it.
	out.Reset()
	if err := runMockCmd(a, "--end"); err != nil {
		t.Fatalf("sev mock --end: %v", err)
	}
	if len(rt.warmDeleted) != 1 || rt.warmDeleted[0] != warmName {
		t.Fatalf("warmDeleted = %v, want [%s]", rt.warmDeleted, warmName)
	}
	if !strings.Contains(out.String(), "Deleted warm mock cluster "+warmName) {
		t.Fatalf("expected warm cluster deletion message in --end output, got:\n%s", out.String())
	}
	loaded, _ = mock.Load(a.opts.home)
	if loaded.HasWarmCluster() {
		t.Fatalf("expected warm cluster handles cleared after --end, got %+v", loaded)
	}
	remainingActive, _ := a.store().Active()
	if len(remainingActive) != 0 {
		t.Fatalf("expected 0 active sessions after --end tore down warm cluster, got %v", remainingActive)
	}
}

func TestStopAllTearsDownWarmCluster(t *testing.T) {
	a, rt, now, out, _ := newTestMockEnv(t)
	rt.warmCreateDur = 30 * time.Second
	rt.warmStartDur = 5 * time.Second

	start := *now
	sitting := &mock.Sitting{
		Exam:     "cka",
		Seed:     1,
		Started:  start,
		Deadline: start.Add(60 * time.Minute),
		Warm:     true,
		Items: []mock.Item{
			{Scenario: "k8s/storage/short-pvc", Domain: "storage", Limit: session.Duration(10 * time.Minute)},
		},
	}
	if err := mock.Save(a.opts.home, sitting); err != nil {
		t.Fatal(err)
	}
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("warm mock next: %v", err)
	}
	warmName := rt.warmCreated[0]

	// Stop the scenario session individually: warm cluster must stay alive.
	if err := runStopCmd(a); err != nil {
		t.Fatalf("sev stop: %v", err)
	}
	if len(rt.warmDeleted) != 0 {
		t.Fatalf("individual sev stop should not delete warm cluster: %v", rt.warmDeleted)
	}

	// Now `sev stop --all` (even with 0 active sessions) must tear down the warm cluster.
	out.Reset()
	if err := runStopCmd(a, "--all"); err != nil {
		t.Fatalf("sev stop --all: %v", err)
	}
	if len(rt.warmDeleted) != 1 || rt.warmDeleted[0] != warmName {
		t.Fatalf("warmDeleted = %v, want [%s]", rt.warmDeleted, warmName)
	}
	loaded, _ := mock.Load(a.opts.home)
	if loaded.HasWarmCluster() {
		t.Fatalf("expected warm cluster cleared after sev stop --all, got %+v", loaded)
	}

	// Running `sev stop --all` again with nothing active prints "No active sessions."
	out.Reset()
	if err := runStopCmd(a, "--all"); err != nil {
		t.Fatalf("second sev stop --all: %v", err)
	}
	if !strings.Contains(out.String(), "No active sessions.") {
		t.Fatalf("expected 'No active sessions.', got:\n%s", out.String())
	}
}

func TestMockInterviewDrillLifecycleAndHistory(t *testing.T) {
	a, rt, now, out, _ := newTestMockEnv(t)
	// Add additional Linux scenarios so interview drills have a rich Linux + K8s mix.
	writeTestScenario(t, a.opts.scenariosDir, "linux/process/runaway-proc", "15m", nil, false)
	writeTestScenario(t, a.opts.scenariosDir, "linux/disk/full-var", "20m", nil, false)

	// --questions is rejected on interview drills.
	if err := runMockCmd(a, "interview", "--questions", "10"); err == nil || !strings.Contains(err.Error(), "--questions") {
		t.Fatalf("expected --questions on interview to fail, got %v", err)
	}

	// Default 60m clock with --short and --warm.
	out.Reset()
	if err := runMockCmd(a, "interview", "--short", "--warm", "--seed", "5"); err != nil {
		t.Fatalf("sev mock interview --short --warm: %v", err)
	}
	if !strings.Contains(out.String(), "Interview drill:") || !strings.Contains(out.String(), "60 minutes") {
		t.Fatalf("unexpected interview start output:\n%s", out.String())
	}
	sitting, err := mock.Load(a.opts.home)
	if err != nil || sitting == nil {
		t.Fatalf("Load interview sitting: %v, %v", sitting, err)
	}
	if !sitting.IsInterview() || !sitting.Warm {
		t.Fatalf("sitting = %+v, want interview + warm", sitting)
	}
	if gotLen := sitting.Deadline.Sub(sitting.Started); gotLen != 60*time.Minute {
		t.Fatalf("default interview clock = %s, want 60m", gotLen)
	}
	var hasLinux, hasK8s bool
	for _, it := range sitting.Items {
		if time.Duration(it.Limit) > mock.ShortLimit {
			t.Errorf("--short interview drew %s (%s > %s)", it.Scenario, time.Duration(it.Limit), mock.ShortLimit)
		}
		if strings.HasPrefix(it.Scenario, "linux/") {
			hasLinux = true
		} else if strings.HasPrefix(it.Scenario, "k8s/") {
			hasK8s = true
		}
	}
	if !hasLinux || !hasK8s {
		t.Fatalf("expected balanced Linux + K8s playlist, got %+v", sitting.Items)
	}

	// Status shows the active interview drill.
	out.Reset()
	if err := runMockCmd(a); err != nil {
		t.Fatalf("sev mock status: %v", err)
	}
	if !strings.Contains(out.String(), "Interview drill, started") {
		t.Fatalf("unexpected status output:\n%s", out.String())
	}

	// Advance with `sev mock next --no-shell` and pass the first scenario.
	out.Reset()
	if err := runMockCmd(a, "next", "--no-shell"); err != nil {
		t.Fatalf("sev mock next: %v", err)
	}
	if !strings.Contains(out.String(), "Next in interview drill") {
		t.Fatalf("unexpected next output:\n%s", out.String())
	}
	if len(rt.started)+len(rt.warmStarted) == 0 {
		t.Fatal("expected sev mock next to start a scenario")
	}
	active, _ := a.store().Active()
	if len(active) != 1 {
		t.Fatalf("expected 1 active session, got %d", len(active))
	}
	*now = now.Add(5 * time.Minute)
	if err := a.store().Record(session.Record{
		At: *now, Event: "check", SessionID: active[0].ID, ScenarioID: active[0].ScenarioID,
		Passed: boolPtr(true), Elapsed: session.Duration(5 * time.Minute), WithinLimit: boolPtr(true),
	}); err != nil {
		t.Fatal(err)
	}

	// Close early with `sev mock --end`: prints interview caveat, no exam pass mark, records mock/interview.
	out.Reset()
	if err := runMockCmd(a, "--end"); err != nil {
		t.Fatalf("sev mock --end: %v", err)
	}
	endOut := out.String()
	if !strings.Contains(endOut, interviewCaveat) {
		t.Fatalf("expected interview caveat in --end output:\n%s", endOut)
	}
	if strings.Contains(endOut, "Linux Foundation") {
		t.Fatalf("interview drill should not print exam pass mark line:\n%s", endOut)
	}

	// Verify `sev history` renders the recorded mock/interview drill cleanly.
	out.Reset()
	histCmd := newHistoryCmd(a)
	histCmd.SilenceUsage = true
	histCmd.SilenceErrors = true
	if err := histCmd.Execute(); err != nil {
		t.Fatalf("sev history after interview drill: %v", err)
	}
	if !strings.Contains(out.String(), "mock/interview") {
		t.Fatalf("expected mock/interview in sev history output:\n%s", out.String())
	}

	// Custom --minutes override works after the previous drill ended.
	out.Reset()
	if err := runMockCmd(a, "interview", "--minutes", "45", "--seed", "9"); err != nil {
		t.Fatalf("sev mock interview --minutes 45: %v", err)
	}
	sitting2, err := mock.Load(a.opts.home)
	if err != nil || sitting2 == nil {
		t.Fatalf("Load second interview sitting: %v, %v", sitting2, err)
	}
	if gotLen := sitting2.Deadline.Sub(sitting2.Started); gotLen != 45*time.Minute {
		t.Fatalf("custom interview clock = %s, want 45m", gotLen)
	}
}
