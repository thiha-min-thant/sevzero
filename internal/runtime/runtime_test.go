package runtime

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

type fakeRuntime struct {
	execFn   func(ctx context.Context, sess *session.Session, script []byte, opts ExecOptions) (ExecResult, error)
	lastOpts ExecOptions
	lastBody []byte
}

func (f *fakeRuntime) Name() string { return "fake" }
func (f *fakeRuntime) Start(context.Context, *scenario.Spec, *session.Session) error {
	return nil
}
func (f *fakeRuntime) Exec(ctx context.Context, sess *session.Session, script []byte, opts ExecOptions) (ExecResult, error) {
	f.lastBody = append([]byte(nil), script...)
	f.lastOpts = opts
	if f.execFn != nil {
		return f.execFn(ctx, sess, script, opts)
	}
	return ExecResult{}, nil
}
func (f *fakeRuntime) Shell(context.Context, *session.Session, io.Writer) error { return nil }
func (f *fakeRuntime) Check(context.Context, *scenario.Spec, *session.Session, CheckOptions) (CheckResult, error) {
	return CheckResult{}, nil
}
func (f *fakeRuntime) Stop(context.Context, *session.Session) error { return nil }

func TestExecResultOutput(t *testing.T) {
	tests := []struct {
		name   string
		res    ExecResult
		expect string
	}{
		{"empty", ExecResult{}, ""},
		{"stdout only", ExecResult{Stdout: "  ok\n"}, "ok"},
		{"stderr only", ExecResult{Stderr: "\nFAIL: bad\n"}, "FAIL: bad"},
		{"both combined", ExecResult{Stdout: "out\n", Stderr: "err\n"}, "out\nerr"},
		{"whitespace only", ExecResult{Stdout: " \t ", Stderr: "\n"}, ""},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := tc.res.Output(); got != tc.expect {
				t.Errorf("Output() = %q, want %q", got, tc.expect)
			}
		})
	}
}

func TestCheckEnv(t *testing.T) {
	sess := &session.Session{ID: "s-1", Nonce: "abc"}
	fix := &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix}
	ctf := &scenario.Spec{ID: "linux/t/ctf", Type: scenario.TypeCTF}
	tests := []struct {
		name    string
		spec    *scenario.Spec
		flag    string
		want    string // SEV_FLAG entry expected, "" for none
		wantErr string
	}{
		{"fix without flag", fix, "", "", ""},
		{"fix with flag", fix, "sev{0123456789abcdef}", "", "has no flag to submit"},
		{"ctf without flag", ctf, "", "SEV_FLAG=", ""},
		{"ctf with flag", ctf, "  sev{0123456789abcdef}\n", "SEV_FLAG=sev{0123456789abcdef}", ""},
		{"ctf with malformed flag", ctf, "SEV{0123456789ABCDEF}", "", "does not look like a flag"},
		{"ctf with a guess", ctf, "sev{}", "", "does not look like a flag"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			env, err := CheckEnv(tc.spec, sess, CheckOptions{Flag: tc.flag})
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("err = %v, want it to mention %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			var got string
			for _, kv := range env {
				if strings.HasPrefix(kv, "SEV_FLAG=") {
					got = kv
				}
			}
			if got != tc.want {
				t.Fatalf("SEV_FLAG entry = %q, want %q (env %v)", got, tc.want, env)
			}
			for _, must := range []string{"SEV_NONCE=abc", "SEV_SESSION_ID=s-1", "SEV_SCENARIO_ID=" + tc.spec.ID} {
				found := false
				for _, kv := range env {
					found = found || kv == must
				}
				if !found {
					t.Errorf("env lacks %s", must)
				}
			}
		})
	}
}

func TestRunCheck(t *testing.T) {
	dir := t.TempDir()
	checkBody := "#!/usr/bin/env bash\necho ok\n"
	if err := os.WriteFile(filepath.Join(dir, scenario.FileCheck), []byte(checkBody), 0o755); err != nil {
		t.Fatal(err)
	}

	now := time.Now()
	activeSess := &session.Session{
		ID:        "sess-1",
		Nonce:     "nonce-1",
		StartedAt: now.Add(-10 * time.Second),
		TimeLimit: session.Duration(5 * time.Minute),
	}
	expiredSess := &session.Session{
		ID:        "sess-2",
		Nonce:     "nonce-2",
		StartedAt: now.Add(-10 * time.Minute),
		TimeLimit: session.Duration(5 * time.Minute),
	}

	tests := []struct {
		name        string
		spec        *scenario.Spec
		sess        *session.Session
		opts        CheckOptions
		execRes     ExecResult
		execErr     error
		wantPassed  bool
		wantExpired bool
		wantOutput  string
		wantErr     string
	}{
		{
			name:    "missing check script",
			spec:    &scenario.Spec{ID: "linux/t/missing", Type: scenario.TypeFix, Dir: t.TempDir()},
			sess:    activeSess,
			wantErr: "check.sh",
		},
		{
			name:    "invalid check env",
			spec:    &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir},
			sess:    activeSess,
			opts:    CheckOptions{Flag: "sev{0123456789abcdef}"},
			wantErr: "has no flag to submit",
		},
		{
			name:    "exec returns error",
			spec:    &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir},
			sess:    activeSess,
			execErr: errors.New("boom"),
			wantErr: "run check.sh: boom",
		},
		{
			name:       "exit 0 passes",
			spec:       &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir},
			sess:       activeSess,
			execRes:    ExecResult{ExitCode: 0, Stdout: "  all good\n"},
			wantPassed: true,
			wantOutput: "all good",
		},
		{
			name:        "exit 1 fails and reports expired",
			spec:        &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir},
			sess:        expiredSess,
			execRes:     ExecResult{ExitCode: 1, Stderr: "FAIL: still broken\n"},
			wantPassed:  false,
			wantExpired: true,
			wantOutput:  "FAIL: still broken",
		},
		{
			name:       "unexpected exit code errors",
			spec:       &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir},
			sess:       activeSess,
			execRes:    ExecResult{ExitCode: 2, Stderr: "syntax error"},
			wantOutput: "syntax error",
			wantErr:    "check.sh exited 2 instead of 0 (pass) or 1 (fail)",
		},
		{
			name:       "ctf passes flag in env",
			spec:       &scenario.Spec{ID: "linux/t/ctf", Type: scenario.TypeCTF, Dir: dir},
			sess:       activeSess,
			opts:       CheckOptions{Flag: "sev{0123456789abcdef}"},
			execRes:    ExecResult{ExitCode: 0, Stdout: "captured"},
			wantPassed: true,
			wantOutput: "captured",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			rt := &fakeRuntime{
				execFn: func(context.Context, *session.Session, []byte, ExecOptions) (ExecResult, error) {
					return tc.execRes, tc.execErr
				},
			}
			got, err := RunCheck(context.Background(), rt, tc.spec, tc.sess, tc.opts)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("err = %v, want substring %q", err, tc.wantErr)
				}
				if tc.wantOutput != "" && got.Output != tc.wantOutput {
					t.Errorf("Output = %q, want %q", got.Output, tc.wantOutput)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got.Passed != tc.wantPassed {
				t.Errorf("Passed = %v, want %v", got.Passed, tc.wantPassed)
			}
			if got.Expired != tc.wantExpired {
				t.Errorf("Expired = %v, want %v", got.Expired, tc.wantExpired)
			}
			if got.Output != tc.wantOutput {
				t.Errorf("Output = %q, want %q", got.Output, tc.wantOutput)
			}
			if got.Elapsed <= 0 {
				t.Errorf("Elapsed = %s, want > 0", got.Elapsed)
			}
			if string(rt.lastBody) != checkBody {
				t.Errorf("script body = %q, want %q", string(rt.lastBody), checkBody)
			}
			if rt.lastOpts.Label != "check" || rt.lastOpts.Timeout != CheckTimeout {
				t.Errorf("ExecOptions = %+v, want label=check timeout=%s", rt.lastOpts, CheckTimeout)
			}
			if tc.spec.Type == scenario.TypeCTF {
				wantFlag := "SEV_FLAG=" + strings.TrimSpace(tc.opts.Flag)
				if !slices.Contains(rt.lastOpts.Env, wantFlag) {
					t.Errorf("Env %v lacks %s", rt.lastOpts.Env, wantFlag)
				}
			}
		})
	}
}

func TestRunScript(t *testing.T) {
	dir := t.TempDir()
	setupBody := "#!/usr/bin/env bash\necho setup\n"
	if err := os.WriteFile(filepath.Join(dir, scenario.FileSetup), []byte(setupBody), 0o755); err != nil {
		t.Fatal(err)
	}
	spec := &scenario.Spec{ID: "linux/t/fix", Type: scenario.TypeFix, Dir: dir}
	sess := &session.Session{ID: "s-1", Nonce: "n-1"}

	t.Run("missing script", func(t *testing.T) {
		rt := &fakeRuntime{}
		if _, err := RunScript(context.Background(), rt, spec, sess, "missing.sh", "missing", time.Second); err == nil {
			t.Fatal("expected error for missing script")
		}
	})

	t.Run("exec error wrapped", func(t *testing.T) {
		rt := &fakeRuntime{
			execFn: func(context.Context, *session.Session, []byte, ExecOptions) (ExecResult, error) {
				return ExecResult{}, errors.New("daemon down")
			},
		}
		_, err := RunScript(context.Background(), rt, spec, sess, scenario.FileSetup, "setup", 5*time.Second)
		if err == nil || !strings.Contains(err.Error(), "run setup.sh: daemon down") {
			t.Fatalf("err = %v, want wrapped exec error", err)
		}
	})

	t.Run("non-zero exit returned without error", func(t *testing.T) {
		rt := &fakeRuntime{
			execFn: func(context.Context, *session.Session, []byte, ExecOptions) (ExecResult, error) {
				return ExecResult{ExitCode: 7, Stdout: "out", Stderr: "err"}, nil
			},
		}
		res, err := RunScript(context.Background(), rt, spec, sess, scenario.FileSetup, "setup", 5*time.Second)
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.ExitCode != 7 || res.Stdout != "out" || res.Stderr != "err" {
			t.Errorf("res = %+v", res)
		}
		if string(rt.lastBody) != setupBody {
			t.Errorf("script body = %q, want %q", string(rt.lastBody), setupBody)
		}
		if rt.lastOpts.Label != "setup" || rt.lastOpts.Timeout != 5*time.Second {
			t.Errorf("ExecOptions = %+v", rt.lastOpts)
		}
		if !slices.Equal(rt.lastOpts.Env, BaseEnv(spec, sess)) {
			t.Errorf("Env = %v, want %v", rt.lastOpts.Env, BaseEnv(spec, sess))
		}
	})
}

func TestRunCheckDeclarative(t *testing.T) {
	now := time.Now()
	sess := &session.Session{
		ID:        "sess-decl",
		Nonce:     "nonce-decl",
		StartedAt: now.Add(-5 * time.Second),
		TimeLimit: session.Duration(5 * time.Minute),
	}

	t.Run("checks.yaml only passes", func(t *testing.T) {
		dir := t.TempDir()
		checksYAML := `version: 1
checks:
  - name: ready
    kind: command
    command: "echo ok"
    contains: "ok"
    message: "not ready"
`
		if err := os.WriteFile(filepath.Join(dir, scenario.FileChecks), []byte(checksYAML), 0o644); err != nil {
			t.Fatal(err)
		}
		rt := &fakeRuntime{
			execFn: func(context.Context, *session.Session, []byte, ExecOptions) (ExecResult, error) {
				return ExecResult{ExitCode: 0, Stdout: "ok\n"}, nil
			},
		}
		spec := &scenario.Spec{ID: "linux/t/decl", Type: scenario.TypeFix, Dir: dir}
		res, err := RunCheck(context.Background(), rt, spec, sess, CheckOptions{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if !res.Passed {
			t.Fatalf("expected pass, got output %q", res.Output)
		}
	})

	t.Run("checks.yaml and check.sh both run and combine failures", func(t *testing.T) {
		dir := t.TempDir()
		checksYAML := `version: 1
checks:
  - name: probe
    kind: command
    command: "echo bad"
    contains: "good"
    message: "declarative check failed"
`
		if err := os.WriteFile(filepath.Join(dir, scenario.FileChecks), []byte(checksYAML), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, scenario.FileCheck), []byte("#!/usr/bin/env bash\nexit 1\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		rt := &fakeRuntime{
			execFn: func(_ context.Context, _ *session.Session, script []byte, _ ExecOptions) (ExecResult, error) {
				if strings.Contains(string(script), "echo bad") {
					return ExecResult{ExitCode: 0, Stdout: "bad\n"}, nil
				}
				return ExecResult{ExitCode: 1, Stderr: "FAIL: script check failed\n"}, nil
			},
		}
		spec := &scenario.Spec{ID: "linux/t/both", Type: scenario.TypeFix, Dir: dir}
		res, err := RunCheck(context.Background(), rt, spec, sess, CheckOptions{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Passed {
			t.Fatal("expected failure")
		}
		if !strings.Contains(res.Output, "FAIL: declarative check failed") || !strings.Contains(res.Output, "FAIL: script check failed") {
			t.Fatalf("expected both FAIL lines in output, got %q", res.Output)
		}
	})
}
