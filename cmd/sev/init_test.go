package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

type recordedCmd struct {
	name string
	args []string
}

func TestDefaultAssetDirDiscovery(t *testing.T) {
	t.Run("env var takes precedence over cwd and home repo", func(t *testing.T) {
		cwd := t.TempDir()
		home := t.TempDir()
		if err := os.MkdirAll(filepath.Join(cwd, "scenarios"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(home, "repo", "scenarios"), 0o755); err != nil {
			t.Fatal(err)
		}
		t.Chdir(cwd)
		t.Setenv("SEV_HOME", home)
		t.Setenv("SEV_SCENARIOS", "/custom/scenarios")
		t.Setenv("SEV_QUIZZES", "/custom/quizzes")

		if got := defaultScenariosDir(); got != "/custom/scenarios" {
			t.Errorf("defaultScenariosDir() = %q, want /custom/scenarios", got)
		}
		if got := defaultQuizzesDir(); got != "/custom/quizzes" {
			t.Errorf("defaultQuizzesDir() = %q, want /custom/quizzes", got)
		}
	})

	t.Run("cwd takes precedence over home repo", func(t *testing.T) {
		cwd := t.TempDir()
		home := t.TempDir()
		if err := os.MkdirAll(filepath.Join(cwd, "scenarios"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(cwd, "quizzes"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(home, "repo", "scenarios"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(home, "repo", "quizzes"), 0o755); err != nil {
			t.Fatal(err)
		}
		t.Chdir(cwd)
		t.Setenv("SEV_HOME", home)
		t.Setenv("SEV_SCENARIOS", "")
		t.Setenv("SEV_QUIZZES", "")

		if got := defaultScenariosDir(); got != "scenarios" {
			t.Errorf("defaultScenariosDir() = %q, want scenarios", got)
		}
		if got := defaultQuizzesDir(); got != "quizzes" {
			t.Errorf("defaultQuizzesDir() = %q, want quizzes", got)
		}
	})

	t.Run("falls back to home repo when cwd lacks directories", func(t *testing.T) {
		cwd := t.TempDir()
		home := t.TempDir()
		wantScenarios := filepath.Join(home, "repo", "scenarios")
		wantQuizzes := filepath.Join(home, "repo", "quizzes")
		if err := os.MkdirAll(wantScenarios, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(wantQuizzes, 0o755); err != nil {
			t.Fatal(err)
		}
		// A regular file named "scenarios" in cwd must not shadow home repo.
		if err := os.WriteFile(filepath.Join(cwd, "scenarios"), []byte("not a dir"), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Chdir(cwd)
		t.Setenv("SEV_HOME", home)
		t.Setenv("SEV_SCENARIOS", "")
		t.Setenv("SEV_QUIZZES", "")

		if got := defaultScenariosDir(); got != wantScenarios {
			t.Errorf("defaultScenariosDir() = %q, want %q", got, wantScenarios)
		}
		if got := defaultQuizzesDir(); got != wantQuizzes {
			t.Errorf("defaultQuizzesDir() = %q, want %q", got, wantQuizzes)
		}
	})

	t.Run("falls back to relative names when nothing exists", func(t *testing.T) {
		cwd := t.TempDir()
		home := t.TempDir()
		t.Chdir(cwd)
		t.Setenv("SEV_HOME", home)
		t.Setenv("SEV_SCENARIOS", "")
		t.Setenv("SEV_QUIZZES", "")

		if got := defaultScenariosDir(); got != "scenarios" {
			t.Errorf("defaultScenariosDir() = %q, want scenarios", got)
		}
		if got := defaultQuizzesDir(); got != "quizzes" {
			t.Errorf("defaultQuizzesDir() = %q, want quizzes", got)
		}
	})
}

func TestInitCloneDefault(t *testing.T) {
	home := t.TempDir()
	var out, errBuf bytes.Buffer
	var calls []recordedCmd

	a := &app{
		opts: &options{home: home},
		out:  &out,
		err:  &errBuf,
		initRunner: &initRunner{
			lookPath: func(file string) (string, error) { return "/usr/bin/" + file, nil },
			run: func(_ context.Context, name string, args ...string) (string, error) {
				calls = append(calls, recordedCmd{name: name, args: append([]string(nil), args...)})
				return "", nil
			},
		},
	}

	cmd := newInitCmd(a)
	cmd.SilenceUsage = true
	cmd.SilenceErrors = true
	if err := cmd.Execute(); err != nil {
		t.Fatalf("sev init failed: %v", err)
	}

	wantDir := filepath.Join(home, "repo")
	wantCalls := []recordedCmd{{
		name: "git",
		args: []string{"clone", "--depth", "1", defaultInitRepoURL, wantDir},
	}}
	if !reflect.DeepEqual(calls, wantCalls) {
		t.Fatalf("calls = %#v, want %#v", calls, wantCalls)
	}
	if !strings.Contains(out.String(), "Ready: "+wantDir) {
		t.Errorf("stdout missing Ready line:\n%s", out.String())
	}
	if strings.Contains(out.String(), "custom --dir") {
		t.Errorf("default dir should not emit custom --dir note:\n%s", out.String())
	}
	if !strings.Contains(errBuf.String(), "Cloning "+defaultInitRepoURL) {
		t.Errorf("stderr missing clone progress:\n%s", errBuf.String())
	}
}

func TestInitCloneCustomDirRefRepo(t *testing.T) {
	home := t.TempDir()
	customDir := filepath.Join(t.TempDir(), "nested", "checkout")
	var out, errBuf bytes.Buffer
	var calls []recordedCmd

	a := &app{
		opts: &options{home: home},
		out:  &out,
		err:  &errBuf,
		initRunner: &initRunner{
			lookPath: func(file string) (string, error) { return "/usr/bin/" + file, nil },
			run: func(_ context.Context, name string, args ...string) (string, error) {
				calls = append(calls, recordedCmd{name: name, args: append([]string(nil), args...)})
				return "", nil
			},
		},
	}

	cmd := newInitCmd(a)
	cmd.SilenceUsage = true
	cmd.SilenceErrors = true
	cmd.SetArgs([]string{
		"--dir", customDir,
		"--ref", "v0.2.0",
		"--repo", "https://example.com/fork/sevzero.git",
	})
	if err := cmd.Execute(); err != nil {
		t.Fatalf("sev init custom failed: %v", err)
	}

	wantCalls := []recordedCmd{{
		name: "git",
		args: []string{"clone", "--depth", "1", "--branch", "v0.2.0", "https://example.com/fork/sevzero.git", customDir},
	}}
	if !reflect.DeepEqual(calls, wantCalls) {
		t.Fatalf("calls = %#v, want %#v", calls, wantCalls)
	}
	if !strings.Contains(out.String(), "custom --dir") {
		t.Errorf("expected custom --dir note in stdout:\n%s", out.String())
	}
}

func TestInitUpdateExistingRepo(t *testing.T) {
	t.Run("pull fast-forward without ref", func(t *testing.T) {
		home := t.TempDir()
		repoDir := filepath.Join(home, "repo")
		if err := os.MkdirAll(filepath.Join(repoDir, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}

		var out, errBuf bytes.Buffer
		var calls []recordedCmd
		a := &app{
			opts: &options{home: home},
			out:  &out,
			err:  &errBuf,
			initRunner: &initRunner{
				lookPath: func(file string) (string, error) { return "/usr/bin/" + file, nil },
				run: func(_ context.Context, name string, args ...string) (string, error) {
					calls = append(calls, recordedCmd{name: name, args: append([]string(nil), args...)})
					return "Already up to date.", nil
				},
			},
		}

		if err := a.runInit(context.Background(), initOptions{}); err != nil {
			t.Fatalf("runInit update failed: %v", err)
		}

		wantCalls := []recordedCmd{{
			name: "git",
			args: []string{"-C", repoDir, "pull", "--ff-only"},
		}}
		if !reflect.DeepEqual(calls, wantCalls) {
			t.Fatalf("calls = %#v, want %#v", calls, wantCalls)
		}
	})

	t.Run("fetch and checkout with custom ref", func(t *testing.T) {
		home := t.TempDir()
		repoDir := filepath.Join(home, "repo")
		if err := os.MkdirAll(filepath.Join(repoDir, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}

		var out, errBuf bytes.Buffer
		var calls []recordedCmd
		a := &app{
			opts: &options{home: home},
			out:  &out,
			err:  &errBuf,
			initRunner: &initRunner{
				lookPath: func(file string) (string, error) { return "/usr/bin/" + file, nil },
				run: func(_ context.Context, name string, args ...string) (string, error) {
					calls = append(calls, recordedCmd{name: name, args: append([]string(nil), args...)})
					return "", nil
				},
			},
		}

		if err := a.runInit(context.Background(), initOptions{ref: "v0.2.0"}); err != nil {
			t.Fatalf("runInit update ref failed: %v", err)
		}

		wantCalls := []recordedCmd{
			{name: "git", args: []string{"-C", repoDir, "fetch", "--depth", "1", "origin", "v0.2.0"}},
			{name: "git", args: []string{"-C", repoDir, "checkout", "FETCH_HEAD"}},
		}
		if !reflect.DeepEqual(calls, wantCalls) {
			t.Fatalf("calls = %#v, want %#v", calls, wantCalls)
		}
	})
}

func TestInitErrorPaths(t *testing.T) {
	t.Run("missing git binary", func(t *testing.T) {
		a := &app{
			opts: &options{home: t.TempDir()},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "", errors.New("not found") },
			},
		}
		err := a.runInit(context.Background(), initOptions{})
		if err == nil || !strings.Contains(err.Error(), "git not found on PATH") {
			t.Fatalf("err = %v, want git not found error", err)
		}
	})

	t.Run("git clone failure surfaces output", func(t *testing.T) {
		a := &app{
			opts: &options{home: t.TempDir()},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "/usr/bin/git", nil },
				run: func(_ context.Context, _ string, _ ...string) (string, error) {
					return "fatal: repository not found", errors.New("exit status 128")
				},
			},
		}
		err := a.runInit(context.Background(), initOptions{})
		if err == nil || !strings.Contains(err.Error(), "git clone failed") || !strings.Contains(err.Error(), "repository not found") {
			t.Fatalf("err = %v, want git clone error with output", err)
		}
	})

	t.Run("git pull failure surfaces output", func(t *testing.T) {
		home := t.TempDir()
		if err := os.MkdirAll(filepath.Join(home, "repo", ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
		a := &app{
			opts: &options{home: home},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "/usr/bin/git", nil },
				run: func(_ context.Context, _ string, _ ...string) (string, error) {
					return "fatal: Not possible to fast-forward", errors.New("exit status 128")
				},
			},
		}
		err := a.runInit(context.Background(), initOptions{})
		if err == nil || !strings.Contains(err.Error(), "git pull failed") || !strings.Contains(err.Error(), "fast-forward") {
			t.Fatalf("err = %v, want git pull error with output", err)
		}
	})

	t.Run("git fetch failure surfaces output", func(t *testing.T) {
		home := t.TempDir()
		if err := os.MkdirAll(filepath.Join(home, "repo", ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
		a := &app{
			opts: &options{home: home},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "/usr/bin/git", nil },
				run: func(_ context.Context, _ string, _ ...string) (string, error) {
					return "fatal: couldn't find remote ref v9.9.9", errors.New("exit status 128")
				},
			},
		}
		err := a.runInit(context.Background(), initOptions{ref: "v9.9.9"})
		if err == nil || !strings.Contains(err.Error(), "git fetch failed") {
			t.Fatalf("err = %v, want git fetch error", err)
		}
	})

	t.Run("git checkout failure surfaces output", func(t *testing.T) {
		home := t.TempDir()
		if err := os.MkdirAll(filepath.Join(home, "repo", ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
		call := 0
		a := &app{
			opts: &options{home: home},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "/usr/bin/git", nil },
				run: func(_ context.Context, _ string, _ ...string) (string, error) {
					call++
					if call == 1 {
						return "", nil
					}
					return "error: Your local changes would be overwritten", errors.New("exit status 1")
				},
			},
		}
		err := a.runInit(context.Background(), initOptions{ref: "v0.2.0"})
		if err == nil || !strings.Contains(err.Error(), "git checkout failed") {
			t.Fatalf("err = %v, want git checkout error", err)
		}
	})

	t.Run("rejects leading dash in repo or ref", func(t *testing.T) {
		a := &app{
			opts: &options{home: t.TempDir()},
			out:  &bytes.Buffer{},
			err:  &bytes.Buffer{},
			initRunner: &initRunner{
				lookPath: func(string) (string, error) { return "/usr/bin/git", nil },
			},
		}
		if err := a.runInit(context.Background(), initOptions{repo: "--upload-pack=evil"}); err == nil {
			t.Fatal("expected error for --repo starting with '-'")
		}
		if err := a.runInit(context.Background(), initOptions{ref: "--upload-pack=evil"}); err == nil {
			t.Fatal("expected error for --ref starting with '-'")
		}
	})
}

func TestRootRegistersInitCommand(t *testing.T) {
	root := newRootCmd()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs([]string{"--help"})
	if err := root.Execute(); err != nil {
		t.Fatalf("root --help failed: %v", err)
	}
	if !strings.Contains(out.String(), "init") {
		t.Errorf("root --help missing init command:\n%s", out.String())
	}
}
