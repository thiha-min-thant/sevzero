package validate

import (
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

// fakeRuntime scripts the outcome of each call.
type fakeRuntime struct {
	startErr     error
	checkPassed  []bool // consumed in order by successive Check calls
	checkErr     error
	solutionExit int
	solutionOut  string // stdout of solution.sh; "applied\n" when empty
	execErr      error
	stopErr      error

	calls []string
	flags []string // the flag each Check call received
}

func (f *fakeRuntime) Name() string { return "fake" }

func (f *fakeRuntime) Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error {
	f.calls = append(f.calls, "start")
	sess.SetRuntime("handle", "h1")
	return f.startErr
}

func (f *fakeRuntime) Exec(ctx context.Context, sess *session.Session, script []byte, opts runtime.ExecOptions) (runtime.ExecResult, error) {
	f.calls = append(f.calls, "exec:"+opts.Label)
	if f.execErr != nil {
		return runtime.ExecResult{}, f.execErr
	}
	if !strings.Contains(string(script), "solution") {
		return runtime.ExecResult{}, errors.New("fake received the wrong script")
	}
	stdout := "applied\n"
	if f.solutionOut != "" {
		stdout = f.solutionOut
	}
	return runtime.ExecResult{ExitCode: f.solutionExit, Stdout: stdout}, nil
}

func (f *fakeRuntime) Shell(ctx context.Context, sess *session.Session, transcript io.Writer) error {
	return errors.New("not implemented")
}

func (f *fakeRuntime) Check(ctx context.Context, spec *scenario.Spec, sess *session.Session, opts runtime.CheckOptions) (runtime.CheckResult, error) {
	f.calls = append(f.calls, "check")
	f.flags = append(f.flags, opts.Flag)
	if f.checkErr != nil {
		return runtime.CheckResult{}, f.checkErr
	}
	if len(f.checkPassed) == 0 {
		return runtime.CheckResult{}, errors.New("unexpected Check call")
	}
	passed := f.checkPassed[0]
	f.checkPassed = f.checkPassed[1:]
	out := "FAIL: still broken"
	if passed {
		out = "PASS"
	}
	return runtime.CheckResult{Passed: passed, Output: out}, nil
}

func (f *fakeRuntime) Stop(ctx context.Context, sess *session.Session) error {
	f.calls = append(f.calls, "stop")
	return f.stopErr
}

func fixture(t *testing.T) *scenario.Spec {
	t.Helper()
	return fixtureOfType(t, "fix")
}

func fixtureOfType(t *testing.T, typ string) *scenario.Spec {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "linux", "test", "fixture")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"scenario.yaml": "spec_version: 1\nid: linux/test/fixture\ntitle: Fixture\ndescription: A fixture scenario for the validation loop tests.\ntrack: linux\ntopic: test\nlevel: beginner\ntime_limit: 5m\ntype: " + typ + "\nhints: [one]\n",
		"Dockerfile":    "FROM scratch\n",
		"setup.sh":      "#!/bin/bash\necho setup\n",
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

func stepNames(rep *Report) string {
	var parts []string
	for _, s := range rep.Steps {
		mark := "ok"
		if !s.OK {
			mark = "FAIL"
		}
		parts = append(parts, s.Name+"="+mark)
	}
	return strings.Join(parts, " ")
}

func TestRunHappyPath(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	rt := &fakeRuntime{checkPassed: []bool{false, true}}
	var out strings.Builder

	rep, err := Run(context.Background(), rt, store, spec, Options{Out: &out})
	if err != nil {
		t.Fatalf("Run: %v\n%s", err, out.String())
	}
	if !rep.Passed {
		t.Error("report not passed")
	}
	if got := stepNames(rep); got != "start=ok check-before=ok solution=ok check-after=ok stop=ok" {
		t.Errorf("steps = %s", got)
	}
	if got := strings.Join(rt.calls, ","); got != "start,check,exec:solution,check,stop" {
		t.Errorf("calls = %s", got)
	}
	sess, err := store.Load(rep.SessionID)
	if err != nil || sess.State != session.StateStopped {
		t.Errorf("session after run = %+v, %v", sess, err)
	}
	recs, _ := store.Records()
	if len(recs) != 1 || recs[0].Event != "validate" || recs[0].Passed == nil || !*recs[0].Passed {
		t.Errorf("records = %+v", recs)
	}
	for _, want := range []string{"start", "check-before", "solution", "check-after", "stop"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("progress output lacks %s:\n%s", want, out.String())
		}
	}
}

func TestRunDeviations(t *testing.T) {
	tests := []struct {
		name      string
		rt        *fakeRuntime
		wantStep  string
		wantCalls string
		wantMsg   string
	}{
		{"start fails", &fakeRuntime{startErr: errors.New("no image")}, "start", "start,stop", "no image"},
		{"check passes before fix", &fakeRuntime{checkPassed: []bool{true}}, "check-before", "start,check,stop", "passed before the fix"},
		{"check errors", &fakeRuntime{checkErr: errors.New("exit 2")}, "check-before", "start,check,stop", "could not run"},
		{"solution exits non-zero", &fakeRuntime{checkPassed: []bool{false}, solutionExit: 1}, "solution", "start,check,exec:solution,stop", "exited 1"},
		{"solution cannot run", &fakeRuntime{checkPassed: []bool{false}, execErr: errors.New("boom")}, "solution", "start,check,exec:solution,stop", "boom"},
		{"check fails after fix", &fakeRuntime{checkPassed: []bool{false, false}}, "check-after", "start,check,exec:solution,check,stop", "still fails"},
		{"stop fails", &fakeRuntime{checkPassed: []bool{false, true}, stopErr: errors.New("daemon gone")}, "stop", "start,check,exec:solution,check,stop", "daemon gone"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			spec := fixture(t)
			store := session.NewStore(t.TempDir())
			rep, err := Run(context.Background(), tc.rt, store, spec, Options{})
			if err == nil {
				t.Fatalf("Run succeeded; steps %s", stepNames(rep))
			}
			if !errors.Is(err, ErrFailed) {
				t.Errorf("error does not wrap ErrFailed: %v", err)
			}
			if !strings.Contains(err.Error(), tc.wantMsg) {
				t.Errorf("error %q lacks %q", err, tc.wantMsg)
			}
			if rep.Passed {
				t.Error("report marked passed")
			}
			var failed string
			for _, s := range rep.Steps {
				if !s.OK {
					failed = s.Name
					break
				}
			}
			if failed != tc.wantStep {
				t.Errorf("failed step = %q, want %q (%s)", failed, tc.wantStep, stepNames(rep))
			}
			if got := strings.Join(tc.rt.calls, ","); got != tc.wantCalls {
				t.Errorf("calls = %s, want %s", got, tc.wantCalls)
			}
			recs, _ := store.Records()
			if len(recs) != 1 || recs[0].Passed == nil || *recs[0].Passed {
				t.Errorf("records = %+v", recs)
			}
		})
	}
}

func TestRunKeepLeavesEnvironment(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	rt := &fakeRuntime{checkPassed: []bool{true}}
	rep, err := Run(context.Background(), rt, store, spec, Options{Keep: true})
	if err == nil {
		t.Fatal("Run succeeded")
	}
	if strings.Join(rt.calls, ",") != "start,check" {
		t.Errorf("calls = %v, stop should not run with Keep", rt.calls)
	}
	sess, _ := store.Load(rep.SessionID)
	if sess.State != session.StateActive {
		t.Errorf("session state = %s, want active", sess.State)
	}

	// Success never keeps the environment.
	rt = &fakeRuntime{checkPassed: []bool{false, true}}
	if _, err := Run(context.Background(), rt, store, spec, Options{Keep: true}); err != nil {
		t.Fatal(err)
	}
	if rt.calls[len(rt.calls)-1] != "stop" {
		t.Errorf("calls = %v, success must stop", rt.calls)
	}
}

func TestRunRespectsContext(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	ctx, cancel := context.WithTimeout(context.Background(), time.Millisecond)
	defer cancel()
	time.Sleep(2 * time.Millisecond)
	rt := &fakeRuntime{startErr: ctx.Err()}
	_, err := Run(ctx, rt, store, spec, Options{})
	if err == nil {
		t.Fatal("Run succeeded with a dead context")
	}
	if !errors.Is(err, ErrFailed) || !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("Run error = %v, want both ErrFailed and context.DeadlineExceeded", err)
	}
}

func TestRunCTFFeedsTheFlagToTheFinalCheck(t *testing.T) {
	spec := fixtureOfType(t, "ctf")
	store := session.NewStore(t.TempDir())
	rt := &fakeRuntime{checkPassed: []bool{false, true}, solutionOut: "looking in /proc\nsev{0123456789abcdef}\n\n"}
	rep, err := Run(context.Background(), rt, store, spec, Options{})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !rep.Passed {
		t.Fatalf("expected pass, steps: %s", stepNames(rep))
	}
	if got, want := strings.Join(rt.flags, ","), ",sev{0123456789abcdef}"; got != want {
		t.Fatalf("flags handed to Check = %q, want %q (empty before the solution, the printed flag after)", got, want)
	}
}

func TestRunCTFSolutionMustPrintAFlag(t *testing.T) {
	spec := fixtureOfType(t, "ctf")
	store := session.NewStore(t.TempDir())
	rt := &fakeRuntime{checkPassed: []bool{false, true}, solutionOut: "found it somewhere\n"}
	rep, err := Run(context.Background(), rt, store, spec, Options{})
	if !errors.Is(err, ErrFailed) {
		t.Fatalf("expected ErrFailed, got %v", err)
	}
	if !strings.Contains(err.Error(), "must print the flag") {
		t.Fatalf("error does not explain the contract: %v", err)
	}
	if got, want := stepNames(rep), "start=ok check-before=ok solution=FAIL stop=ok"; got != want {
		t.Fatalf("steps = %q, want %q", got, want)
	}
	if len(rt.flags) != 1 {
		t.Fatalf("check-after must not run without a flag; Check calls: %d", len(rt.flags))
	}
}

func TestLastLine(t *testing.T) {
	for in, want := range map[string]string{
		"":                      "",
		"\n\n":                  "",
		"a\nb\n":                "b",
		"a\n  sev{x}  \n\n\t\n": "sev{x}",
		"only":                  "only",
	} {
		if got := LastLine(in); got != want {
			t.Errorf("LastLine(%q) = %q, want %q", in, got, want)
		}
	}
}
