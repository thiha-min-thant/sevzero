package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type fakeCall struct {
	name string
	args []string
}

type fakeResult struct {
	stdout string
	stderr string
	err    error
}

type fakeRunner struct {
	results map[string]fakeResult
	calls   []fakeCall
}

func (f *fakeRunner) Run(name string, args ...string) (string, string, error) {
	f.calls = append(f.calls, fakeCall{name: name, args: args})
	key := name + " " + strings.Join(args, " ")
	if res, ok := f.results[key]; ok {
		return res.stdout, res.stderr, res.err
	}
	return "", "", errors.New("unexpected command: " + key)
}

func TestConfigFromEnv(t *testing.T) {
	t.Parallel()

	t.Run("defaults", func(t *testing.T) {
		t.Parallel()
		cfg, err := configFromEnv(func(string) string { return "" })
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if cfg.SevBin != defaultSevBin || cfg.PerRunner != defaultPerRunner {
			t.Fatalf("unexpected defaults: %+v", cfg)
		}
	})

	t.Run("custom values", func(t *testing.T) {
		t.Parallel()
		env := map[string]string{
			"EVENT":               "pull_request",
			"BEFORE":              "abc123",
			"SEV":                 "/tmp/sev",
			"PER_RUNNER":          "4",
			"GITHUB_OUTPUT":       "/tmp/out",
			"GITHUB_STEP_SUMMARY": "/tmp/sum",
		}
		cfg, err := configFromEnv(func(k string) string { return env[k] })
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if cfg.SevBin != "/tmp/sev" || cfg.PerRunner != 4 || cfg.Event != "pull_request" {
			t.Fatalf("unexpected cfg: %+v", cfg)
		}
	})

	t.Run("invalid PER_RUNNER", func(t *testing.T) {
		t.Parallel()
		for _, bad := range []string{"0", "-1", "abc"} {
			_, err := configFromEnv(func(k string) string {
				if k == "PER_RUNNER" {
					return bad
				}
				return ""
			})
			if err == nil {
				t.Fatalf("expected error for PER_RUNNER=%q", bad)
			}
		}
	})
}

func TestResolveBase(t *testing.T) {
	t.Parallel()

	t.Run("pull_request merge commit", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"git rev-list --parents -n 1 HEAD": {stdout: "aaa bbb ccc\n"},
			"git rev-parse HEAD^1":             {stdout: "bbb\n"},
		}}
		base, why := resolveBase(config{Event: "pull_request"}, r)
		if base != "bbb" || why != "" {
			t.Fatalf("got base=%q why=%q, want bbb / empty", base, why)
		}
	})

	t.Run("pull_request non-merge", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"git rev-list --parents -n 1 HEAD": {stdout: "aaa bbb\n"},
		}}
		base, why := resolveBase(config{Event: "pull_request"}, r)
		if base != "" || !strings.Contains(why, "not the merge") {
			t.Fatalf("got base=%q why=%q", base, why)
		}
	})

	t.Run("push new branch", func(t *testing.T) {
		t.Parallel()
		base, why := resolveBase(config{Event: "push", Before: "0000000000000000000000000000000000000000"}, &fakeRunner{})
		if base != "" || !strings.Contains(why, "branch is new") {
			t.Fatalf("got base=%q why=%q", base, why)
		}
	})

	t.Run("push fetch ok", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"git fetch -q --no-tags --depth=1 origin deadbeef": {},
		}}
		base, why := resolveBase(config{Event: "push", Before: "deadbeef"}, r)
		if base != "deadbeef" || why != "" {
			t.Fatalf("got base=%q why=%q", base, why)
		}
	})

	t.Run("push forced", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"git fetch -q --no-tags --depth=1 origin deadbeef": {err: errors.New("missing")},
		}}
		base, why := resolveBase(config{Event: "push", Before: "deadbeef"}, r)
		if base != "" || !strings.Contains(why, "forced push") {
			t.Fatalf("got base=%q why=%q", base, why)
		}
	})

	t.Run("workflow_dispatch", func(t *testing.T) {
		t.Parallel()
		base, why := resolveBase(config{Event: "workflow_dispatch"}, &fakeRunner{})
		if base != "" || !strings.Contains(why, "started by hand") {
			t.Fatalf("got base=%q why=%q", base, why)
		}
	})
}

func TestBuildShards(t *testing.T) {
	t.Parallel()

	ids := []string{
		"k8s/a/1", "k8s/a/2", "k8s/a/3", "k8s/a/4", "k8s/a/5",
		"linux/b/1", "linux/b/2",
	}
	shards := buildShards(ids, 2)
	// 5 k8s scenarios at 2/runner => 3 shards dealt round-robin; 2 linux => 1 shard.
	want := []shard{
		{Shard: "k8s 1/3", IDs: "k8s/a/1 k8s/a/4"},
		{Shard: "k8s 2/3", IDs: "k8s/a/2 k8s/a/5"},
		{Shard: "k8s 3/3", IDs: "k8s/a/3"},
		{Shard: "linux", IDs: "linux/b/1 linux/b/2"},
	}
	if len(shards) != len(want) {
		t.Fatalf("got %d shards (%+v), want %d", len(shards), shards, len(want))
	}
	for i := range want {
		if shards[i] != want[i] {
			t.Errorf("shard[%d] = %+v, want %+v", i, shards[i], want[i])
		}
	}
}

func TestRunEndToEnd(t *testing.T) {
	t.Parallel()

	t.Run("pr affected writes files", func(t *testing.T) {
		t.Parallel()
		dir := t.TempDir()
		outFile := filepath.Join(dir, "output")
		sumFile := filepath.Join(dir, "summary")

		r := &fakeRunner{results: map[string]fakeResult{
			"git rev-list --parents -n 1 HEAD": {stdout: "h p1 p2\n"},
			"git rev-parse HEAD^1":             {stdout: "p1\n"},
			"bin/sev validate --since p1 --exclude-runtime vm --list": {
				stdout: "k8s/dns/a\nlinux/io/b\n",
				stderr: "k8s/dns/a: its own files changed\n",
			},
		}}

		var stdout, stderr bytes.Buffer
		cfg := config{
			Event:       "pull_request",
			SevBin:      "bin/sev",
			PerRunner:   8,
			OutputPath:  outFile,
			SummaryPath: sumFile,
		}
		if err := run(cfg, r, &stdout, &stderr); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}

		outBytes, err := os.ReadFile(outFile)
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(strings.TrimSpace(string(outBytes)), "\n")
		if len(lines) != 2 || lines[0] != "count=2" {
			t.Fatalf("unexpected output: %q", string(outBytes))
		}
		var payload matrixPayload
		if err := json.Unmarshal([]byte(strings.TrimPrefix(lines[1], "matrix=")), &payload); err != nil {
			t.Fatalf("invalid matrix json: %v", err)
		}
		if len(payload.Include) != 2 {
			t.Fatalf("expected 2 shards, got %+v", payload.Include)
		}

		sumBytes, err := os.ReadFile(sumFile)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(sumBytes), "2 scenario(s) on 2 runner(s).") {
			t.Fatalf("unexpected summary: %q", string(sumBytes))
		}
	})

	t.Run("zero affected scenarios", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"bin/sev validate --all --exclude-runtime vm --list": {stdout: ""},
		}}
		var stdout, stderr bytes.Buffer
		cfg := config{Event: "workflow_dispatch", SevBin: "bin/sev", PerRunner: 8}
		if err := run(cfg, r, &stdout, &stderr); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if !strings.Contains(stdout.String(), `count=0`) || !strings.Contains(stdout.String(), `matrix={"include":[]}`) {
			t.Fatalf("unexpected stdout: %q", stdout.String())
		}
		if !strings.Contains(stderr.String(), "No scenario:") {
			t.Fatalf("unexpected stderr: %q", stderr.String())
		}
	})

	t.Run("sev validate failure", func(t *testing.T) {
		t.Parallel()
		r := &fakeRunner{results: map[string]fakeResult{
			"git rev-list --parents -n 1 HEAD": {stdout: "h p1 p2\n"},
			"git rev-parse HEAD^1":             {stdout: "p1\n"},
			"bin/sev validate --since p1 --exclude-runtime vm --list": {
				stderr: "boom\n",
				err:    errors.New("exit 1"),
			},
		}}
		var stdout, stderr bytes.Buffer
		cfg := config{Event: "pull_request", SevBin: "bin/sev", PerRunner: 8}
		if err := run(cfg, r, &stdout, &stderr); err == nil {
			t.Fatal("expected error, got nil")
		}
		if !strings.Contains(stderr.String(), "boom") {
			t.Fatalf("expected notes in stderr, got %q", stderr.String())
		}
	})
}
