package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeTestQuizBank(t *testing.T, root, examID string) {
	t.Helper()
	const bankYAML = `spec_version: 1
exam: kcna
questions:
  - id: kcna-pod-basics
    domain: kubernetes-fundamentals
    question: What is the smallest deployable unit in Kubernetes?
    options:
      - Pod
      - Node
      - Deployment
      - Service
    answer: 1
    explanation: A Pod is the smallest deployable unit of computing that you can create and manage in Kubernetes.
    reference: https://kubernetes.io/docs/concepts/workloads/pods/
`
	if err := os.WriteFile(filepath.Join(root, examID+".yaml"), []byte(bankYAML), 0o644); err != nil {
		t.Fatal(err)
	}
}

func fakeDoctorProbe(bins map[string]string, cmds map[string]struct {
	out string
	err error
}) *doctorProber {
	return &doctorProber{
		lookPath: func(file string) (string, error) {
			if p, ok := bins[file]; ok {
				return p, nil
			}
			return "", errors.New("executable file not found in $PATH")
		},
		run: func(_ context.Context, name string, args ...string) (string, error) {
			key := name + " " + strings.Join(args, " ")
			if res, ok := cmds[key]; ok {
				return res.out, res.err
			}
			return "", errors.New("unexpected command: " + key)
		},
	}
}

func TestDoctorAllChecksPass(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
	writeTestScenario(t, scenariosDir, "k8s/rbac/forbidden-settings", "15m", []string{"cka/troubleshooting"}, false)
	writeTestQuizBank(t, quizzesDir, "kcna")

	var out bytes.Buffer
	a := &app{
		opts: &options{scenariosDir: scenariosDir, quizzesDir: quizzesDir, home: t.TempDir()},
		out:  &out,
		err:  &out,
		doctorProbe: fakeDoctorProbe(
			map[string]string{
				"docker":  "/usr/local/bin/docker",
				"kind":    "/usr/local/bin/kind",
				"kubectl": "/usr/local/bin/kubectl",
				"bash":    "/bin/bash",
				"script":  "/usr/bin/script",
				"openssl": "/usr/bin/openssl",
				"helm":    "/usr/local/bin/helm",
				"limactl": "/usr/local/bin/limactl",
			},
			map[string]struct {
				out string
				err error
			}{
				"docker info --format {{.NCPU}} {{.MemTotal}}": {out: "8 8589934592"},
				"docker buildx version":                        {out: "github.com/docker/buildx v0.17.1"},
			},
		),
	}

	if err := a.runDoctor(context.Background()); err != nil {
		t.Fatalf("runDoctor() unexpected error: %v\noutput:\n%s", err, out.String())
	}
	got := out.String()
	for _, want := range []string{
		"[OK  ] scenarios  2 scenarios (1 linux, 1 k8s)",
		"[OK  ] quizzes    1 banks (1 questions)",
		"[OK  ] docker     daemon reachable (8 CPUs, 8.0 GiB RAM)",
		"[OK  ] buildx     github.com/docker/buildx v0.17.1",
		"[OK  ] kind       /usr/local/bin/kind",
		"[OK  ] kubectl    /usr/local/bin/kubectl",
		"[OK  ] limactl    /usr/local/bin/limactl",
		"All checks passed.",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("doctor output missing %q\ngot:\n%s", want, got)
		}
	}
}

func TestDoctorWarnsLowMemoryAndMissingOptionalTools(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
	writeTestQuizBank(t, quizzesDir, "kcna")

	var out bytes.Buffer
	a := &app{
		opts: &options{scenariosDir: scenariosDir, quizzesDir: quizzesDir, home: t.TempDir()},
		out:  &out,
		err:  &out,
		doctorProbe: fakeDoctorProbe(
			map[string]string{
				"docker": "/usr/local/bin/docker",
				"bash":   "/bin/bash",
			},
			map[string]struct {
				out string
				err error
			}{
				"docker info --format {{.NCPU}} {{.MemTotal}}": {out: "2 2147483648"}, // 2 GiB
				"docker buildx version":                        {out: "unknown flag", err: errors.New("exit status 1")},
			},
		),
	}

	// Core checks pass (assets + Docker reachable), so doctor exits 0 despite warnings.
	if err := a.runDoctor(context.Background()); err != nil {
		t.Fatalf("runDoctor() = %v, want nil (exit 0 on warnings only)\noutput:\n%s", err, out.String())
	}
	got := out.String()
	for _, want := range []string{
		"[WARN] docker     daemon reachable (2 CPUs, 2.0 GiB RAM)",
		"at least 4 GiB RAM",
		"[WARN] buildx",
		"[WARN] kind       not found on PATH",
		"[WARN] kubectl    not found on PATH",
		"[WARN] script     not found on PATH",
		"[WARN] openssl    not found on PATH",
		"[WARN] helm       not found on PATH",
		"All core checks passed",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("doctor output missing %q\ngot:\n%s", want, got)
		}
	}
}

func TestDoctorFailsWhenCorePrerequisitesMissing(t *testing.T) {
	missingRoot := filepath.Join(t.TempDir(), "does-not-exist")

	var out bytes.Buffer
	a := &app{
		opts: &options{
			scenariosDir: filepath.Join(missingRoot, "scenarios"),
			quizzesDir:   filepath.Join(missingRoot, "quizzes"),
			home:         t.TempDir(),
		},
		out: &out,
		err: &out,
		doctorProbe: fakeDoctorProbe(
			map[string]string{
				"docker": "/usr/local/bin/docker",
			},
			map[string]struct {
				out string
				err error
			}{
				"docker info --format {{.NCPU}} {{.MemTotal}}": {out: "Cannot connect to the Docker daemon", err: errors.New("exit status 1")},
				"docker buildx version":                        {out: "github.com/docker/buildx v0.17.1"},
			},
		),
	}

	err := a.runDoctor(context.Background())
	var ee *exitError
	if !errors.As(err, &ee) || ee.code != exitCodeFail {
		t.Fatalf("runDoctor() = %v, want exitError code %d\noutput:\n%s", err, exitCodeFail, out.String())
	}
	got := out.String()
	for _, want := range []string{
		"[FAIL] scenarios",
		"--scenarios / SEV_SCENARIOS",
		"[FAIL] quizzes",
		"--quizzes / SEV_QUIZZES",
		"[FAIL] docker     daemon not reachable (Cannot connect to the Docker daemon)",
		"Doctor found 3 failure(s)",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("doctor output missing %q\ngot:\n%s", want, got)
		}
	}
}

func TestDoctorFailsWhenDockerBinaryMissing(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
	writeTestQuizBank(t, quizzesDir, "kcna")

	var out bytes.Buffer
	a := &app{
		opts:        &options{scenariosDir: scenariosDir, quizzesDir: quizzesDir, home: t.TempDir()},
		out:         &out,
		err:         &out,
		doctorProbe: fakeDoctorProbe(map[string]string{}, nil),
	}

	err := a.runDoctor(context.Background())
	var ee *exitError
	if !errors.As(err, &ee) || ee.code != exitCodeFail {
		t.Fatalf("runDoctor() = %v, want exitError code %d", err, exitCodeFail)
	}
	got := out.String()
	if !strings.Contains(got, "[FAIL] docker     not found on PATH") {
		t.Errorf("expected docker missing FAIL, got:\n%s", got)
	}
	if !strings.Contains(got, "[WARN] buildx     skipped (docker not found)") {
		t.Errorf("expected buildx skipped WARN, got:\n%s", got)
	}
}
