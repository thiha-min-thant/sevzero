package grader

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type fakeExec struct {
	fn func(ctx context.Context, script string, env []string) (int, string, string, error)
}

func (f fakeExec) Exec(ctx context.Context, script []byte, env []string) (int, string, string, error) {
	return f.fn(ctx, string(script), env)
}

func TestParseAndValidateErrors(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name string
		yaml string
	}{
		{"invalid yaml", "checks: ["},
		{"unsupported version", "version: 2\nchecks:\n  - name: a\n    kind: command\n    command: true\n    message: m\n"},
		{"no checks", "version: 1\nchecks: []\n"},
		{"missing name", "checks:\n  - kind: command\n    command: true\n    message: m\n"},
		{"missing message", "checks:\n  - name: a\n    kind: command\n    command: true\n"},
		{"negative step", "checks:\n  - name: a\n    kind: command\n    step: -1\n    command: true\n    message: m\n"},
		{"invalid regex", "checks:\n  - name: a\n    kind: command\n    command: true\n    regex: '(['\n    message: m\n"},
		{"command missing command", "checks:\n  - name: a\n    kind: command\n    message: m\n"},
		{"json_path missing command", "checks:\n  - name: a\n    kind: json_path\n    path: spec.replicas\n    message: m\n"},
		{"json_path invalid path", "checks:\n  - name: a\n    kind: json_path\n    command: echo '{}'\n    path: 'items[abc]'\n    message: m\n"},
		{"json_path unclosed bracket", "checks:\n  - name: a\n    kind: json_path\n    command: echo '{}'\n    path: 'items[0'\n    message: m\n"},
		{"file missing file_path", "checks:\n  - name: a\n    kind: file\n    message: m\n"},
		{"http missing url", "checks:\n  - name: a\n    kind: http\n    message: m\n"},
		{"unknown kind", "checks:\n  - name: a\n    kind: dns\n    message: m\n"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if _, err := Parse([]byte(tc.yaml)); err == nil {
				t.Fatalf("expected validation error for %s", tc.name)
			}
		})
	}
}

func TestLoadFromFile(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	path := filepath.Join(dir, "checks.yaml")
	content := `version: 1
checks:
  - name: ping
    kind: command
    command: "echo pong"
    contains: "pong"
    message: "service did not reply pong"
`
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	suite, err := Load(path)
	if err != nil {
		t.Fatalf("Load failed: %v", err)
	}
	if len(suite.Checks) != 1 || suite.Checks[0].Name != "ping" {
		t.Fatalf("unexpected suite: %+v", suite)
	}
	if _, err := Load(filepath.Join(dir, "missing.yaml")); err == nil {
		t.Fatal("expected error for missing file")
	}
}

func TestRunAllCheckKindsPass(t *testing.T) {
	t.Parallel()

	suite, err := Parse([]byte(`version: 1
checks:
  - name: cmd-ok
    kind: command
    step: 1
    command: "echo ready-${SEV_NONCE}"
    equals: "ready-${SEV_NONCE}"
    not_equals: "broken"
    contains: "ready-"
    not_contains: "error"
    regex: "^ready-[a-z0-9]+$"
    message: "command check failed"

  - name: k8s-deploy-replicas
    kind: json_path
    step: 2
    command: "kubectl -n ledger get deploy phoenix-api -o json"
    path: 'status.availableReplicas'
    gte: 2
    lte: 4
    gt: 1
    lt: 5
    message: "phoenix-api needs at least 2 available replicas"

  - name: k8s-deploy-nonce
    kind: json_path
    command: "kubectl -n ledger get deploy phoenix-api -o json"
    path: 'metadata.annotations["sevzero.dev/nonce"]'
    equals: "${SEV_NONCE}"
    not_empty: true
    message: "deployment nonce annotation was replaced"

  - name: k8s-container-image
    kind: json_path
    command: "kubectl -n ledger get deploy phoenix-api -o json"
    path: '$.spec.template.spec.containers[0].image'
    contains: "phoenix-api"
    message: "container image changed"

  - name: k8s-missing-is-empty
    kind: json_path
    command: "kubectl -n ledger get deploy phoenix-api -o json"
    path: 'spec.paused'
    empty: true
    message: "deployment must not be paused"

  - name: config-file
    kind: file
    file_path: "/etc/ledger/app.conf"
    contains: "mode=prod"
    not_contains: "debug=true"
    message: "config file not fixed"

  - name: lockfile-removed
    kind: file
    file_path: "/var/run/ledger.lock"
    not_exists: true
    message: "stale lockfile still exists"

  - name: health-endpoint
    kind: http
    url: "http://127.0.0.1:8080/healthz"
    status_code: 200
    contains: "ok"
    timeout_seconds: 3
    message: "health endpoint not returning 200 ok"
`))
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}

	deployJSON := `{
  "metadata": {
    "annotations": {
      "sevzero.dev/nonce": "abc123"
    }
  },
  "spec": {
    "template": {
      "spec": {
        "containers": [{"image": "ledger/phoenix-api:1.2"}]
      }
    }
  },
  "status": {
    "availableReplicas": 2
  }
}`

	exec := fakeExec{fn: func(_ context.Context, script string, _ []string) (int, string, string, error) {
		switch {
		case strings.Contains(script, "echo ready-"):
			return 0, "ready-abc123\n", "", nil
		case strings.Contains(script, "kubectl -n ledger get deploy"):
			return 0, deployJSON, "", nil
		case strings.Contains(script, "/etc/ledger/app.conf"):
			return 0, "mode=prod\nworkers=4\n", "", nil
		case strings.Contains(script, "/var/run/ledger.lock"):
			return 44, "", "", nil
		case strings.Contains(script, "http://127.0.0.1:8080/healthz"):
			return 0, "ok\n200\n", "", nil
		default:
			return 1, "", "unexpected script: " + script, nil
		}
	}}

	res, err := suite.Run(context.Background(), exec, []string{"SEV_NONCE=abc123"})
	if err != nil {
		t.Fatalf("Run returned error: %v", err)
	}
	if !res.Passed {
		t.Fatalf("expected pass, got failures: %v\noutput:\n%s", res.Failures, res.Output)
	}
	if !strings.Contains(res.Output, "STEP 1: PASS") || !strings.Contains(res.Output, "STEP 2: PASS") {
		t.Fatalf("expected guided step markers in output: %q", res.Output)
	}
}

func TestRunFailuresAndExecutorError(t *testing.T) {
	t.Parallel()

	suite, err := Parse([]byte(`version: 1
checks:
  - name: bad-exit
    kind: command
    step: 1
    command: "false"
    message: "command exited non-zero"
  - name: bad-json-threshold
    kind: json_path
    command: "echo json"
    path: "status.ready"
    gte: 3
    message: "need 3 ready pods"
  - name: missing-file
    kind: file
    file_path: "/etc/missing.conf"
    message: "missing.conf must exist"
  - name: bad-http-status
    kind: http
    url: "http://127.0.0.1:8080/healthz"
    status_code: 200
    message: "healthz must return 200"
`))
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}

	exec := fakeExec{fn: func(_ context.Context, script string, _ []string) (int, string, string, error) {
		switch {
		case strings.Contains(script, "false"):
			return 1, "", "", nil
		case strings.Contains(script, "echo json"):
			return 0, `{"status":{"ready":1}}`, "", nil
		case strings.Contains(script, "/etc/missing.conf"):
			return 44, "", "", nil
		case strings.Contains(script, "curl"):
			return 0, "unavailable\n503\n", "", nil
		default:
			return 1, "", "", nil
		}
	}}

	res, err := suite.Run(context.Background(), exec, nil)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if res.Passed {
		t.Fatal("expected failure")
	}
	if len(res.Failures) != 4 {
		t.Fatalf("expected 4 failures, got %d: %v", len(res.Failures), res.Failures)
	}
	if !strings.Contains(res.Output, "STEP 1: FAIL") {
		t.Fatalf("expected STEP 1: FAIL in output: %q", res.Output)
	}

	errExec := fakeExec{fn: func(_ context.Context, _ string, _ []string) (int, string, string, error) {
		return 0, "", "", errors.New("transport down")
	}}
	if _, err := suite.Run(context.Background(), errExec, nil); err == nil {
		t.Fatal("expected executor error to propagate")
	}
}
