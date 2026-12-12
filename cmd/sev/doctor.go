package main

import (
	"context"
	"fmt"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/thiha-min-thant/sevzero/internal/quiz"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

type doctorStatus string

const (
	doctorOK   doctorStatus = "OK"
	doctorWarn doctorStatus = "WARN"
	doctorFail doctorStatus = "FAIL"

	minK8sMemBytes     int64 = 4 * 1024 * 1024 * 1024 // 4 GiB
	doctorProbeTimeout       = 5 * time.Second
)

type doctorCheck struct {
	name   string
	status doctorStatus
	detail string
	hint   string
}

type doctorProber struct {
	lookPath func(file string) (string, error)
	run      func(ctx context.Context, name string, args ...string) (string, error)
}

func defaultDoctorProber() *doctorProber {
	return &doctorProber{
		lookPath: exec.LookPath,
		run: func(ctx context.Context, name string, args ...string) (string, error) {
			cmdCtx, cancel := context.WithTimeout(ctx, doctorProbeTimeout)
			defer cancel()
			out, err := exec.CommandContext(cmdCtx, name, args...).CombinedOutput()
			return strings.TrimSpace(string(out)), err
		},
	}
}

func newDoctorCmd(a *app) *cobra.Command {
	return &cobra.Command{
		Use:     "doctor",
		Short:   "Check local prerequisites for running scenarios and exams",
		GroupID: groupTools,
		Long: `doctor checks whether sev can find its scenario and quiz assets and whether
Docker and the optional Kubernetes and helper tools are ready on this machine.

It exits 0 when core requirements (assets and Docker) pass and 1 when a
required check fails.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.runDoctor(ctx)
		},
	}
}

func (a *app) runDoctor(ctx context.Context) error {
	probe := a.doctorProbe
	if probe == nil {
		probe = defaultDoctorProber()
	}

	checks := []doctorCheck{
		a.checkScenariosDir(),
		a.checkQuizzesDir(),
	}
	dockerCheck, hasDocker := checkDocker(ctx, probe)
	checks = append(checks, dockerCheck)
	checks = append(checks, checkBuildx(ctx, probe, hasDocker))
	checks = append(checks,
		checkBinary(probe, "kind", "install kind (https://kind.sigs.k8s.io) for Kubernetes scenarios"),
		checkBinary(probe, "kubectl", "install kubectl (https://kubernetes.io/docs/tasks/tools/) for Kubernetes scenarios"),
		checkBinary(probe, "bash", "install bash (required for Kubernetes scenario scripts)"),
		checkBinary(probe, "script", "optional; used by sev shell to record session transcripts"),
		checkBinary(probe, "openssl", "optional; used by TLS scenarios"),
		checkBinary(probe, "helm", "optional; used by k8s/workloads/install-with-helm"),
		checkBinary(probe, "limactl", "optional; install Lima (https://lima-vm.io) for VM scenarios"),
	)

	var failed, warned int
	for _, c := range checks {
		switch c.status {
		case doctorFail:
			failed++
		case doctorWarn:
			warned++
		}
		fmt.Fprintf(a.out, "[%-4s] %-10s %s\n", c.status, c.name, c.detail)
		if c.hint != "" {
			fmt.Fprintf(a.out, "                  hint: %s\n", c.hint)
		}
	}

	fmt.Fprintln(a.out)
	if failed > 0 {
		fmt.Fprintf(a.out, "Doctor found %d failure(s) and %d warning(s).\n", failed, warned)
		return &exitError{code: exitCodeFail}
	}
	if warned > 0 {
		fmt.Fprintf(a.out, "All core checks passed (%d warning(s)).\n", warned)
		return nil
	}
	fmt.Fprintln(a.out, "All checks passed.")
	return nil
}

func (a *app) checkScenariosDir() doctorCheck {
	if err := a.requireScenariosDir(); err != nil {
		return doctorCheck{
			name:   "scenarios",
			status: doctorFail,
			detail: fmt.Sprintf("%q not available", a.opts.scenariosDir),
			hint:   err.Error(),
		}
	}
	specs, err := scenario.Discover(a.opts.scenariosDir)
	var linuxCount, k8sCount int
	for _, s := range specs {
		switch s.Track {
		case scenario.TrackLinux:
			linuxCount++
		case scenario.TrackK8s:
			k8sCount++
		}
	}
	if len(specs) == 0 {
		detail := fmt.Sprintf("0 scenarios found in %s", a.opts.scenariosDir)
		hint := "check --scenarios or SEV_SCENARIOS points at a sevzero scenarios directory"
		if err != nil {
			detail += "; some failed to load"
			hint = "run 'sev list' to inspect scenario load warnings"
		}
		return doctorCheck{
			name:   "scenarios",
			status: doctorWarn,
			detail: detail,
			hint:   hint,
		}
	}
	summary := fmt.Sprintf("%d scenarios (%d linux, %d k8s) in %s", len(specs), linuxCount, k8sCount, a.opts.scenariosDir)
	if err != nil {
		return doctorCheck{
			name:   "scenarios",
			status: doctorWarn,
			detail: summary + "; some failed to load",
			hint:   "run 'sev list' to inspect scenario load warnings",
		}
	}
	return doctorCheck{
		name:   "scenarios",
		status: doctorOK,
		detail: summary,
	}
}

func (a *app) checkQuizzesDir() doctorCheck {
	if err := a.requireQuizzesDir(); err != nil {
		return doctorCheck{
			name:   "quizzes",
			status: doctorFail,
			detail: fmt.Sprintf("%q not available", a.opts.quizzesDir),
			hint:   err.Error(),
		}
	}
	banks, err := quiz.Discover(a.opts.quizzesDir)
	totalQ := 0
	for _, b := range banks {
		totalQ += len(b.Questions)
	}
	if len(banks) == 0 {
		detail := fmt.Sprintf("0 question banks found in %s", a.opts.quizzesDir)
		hint := "check --quizzes or SEV_QUIZZES points at a sevzero quizzes directory"
		if err != nil {
			detail += "; some failed to load"
			hint = "inspect invalid quiz bank YAML files under quizzes/"
		}
		return doctorCheck{
			name:   "quizzes",
			status: doctorWarn,
			detail: detail,
			hint:   hint,
		}
	}
	summary := fmt.Sprintf("%d banks (%d questions) in %s", len(banks), totalQ, a.opts.quizzesDir)
	if err != nil {
		return doctorCheck{
			name:   "quizzes",
			status: doctorWarn,
			detail: summary + "; some failed to load",
			hint:   "inspect invalid quiz bank YAML files under quizzes/",
		}
	}
	return doctorCheck{
		name:   "quizzes",
		status: doctorOK,
		detail: summary,
	}
}

func checkDocker(ctx context.Context, probe *doctorProber) (doctorCheck, bool) {
	if _, err := probe.lookPath("docker"); err != nil {
		return doctorCheck{
			name:   "docker",
			status: doctorFail,
			detail: "not found on PATH",
			hint:   "install Docker Engine, Docker Desktop, Colima, or OrbStack",
		}, false
	}
	out, err := probe.run(ctx, "docker", "info", "--format", "{{.NCPU}} {{.MemTotal}}")
	if err != nil {
		return doctorCheck{
			name:   "docker",
			status: doctorFail,
			detail: fmt.Sprintf("daemon not reachable (%s)", firstNonEmptyLine(out, err)),
			hint:   "start the Docker daemon (Docker Desktop / Colima / dockerd) and verify DOCKER_HOST",
		}, true
	}
	ncpu, memBytes, ok := parseDockerInfo(out)
	if !ok {
		return doctorCheck{
			name:   "docker",
			status: doctorOK,
			detail: "daemon reachable",
		}, true
	}
	memGiB := float64(memBytes) / (1024 * 1024 * 1024)
	detail := fmt.Sprintf("daemon reachable (%d CPUs, %.1f GiB RAM)", ncpu, memGiB)
	if memBytes > 0 && memBytes < minK8sMemBytes {
		return doctorCheck{
			name:   "docker",
			status: doctorWarn,
			detail: detail,
			hint:   "allocate at least 4 GiB RAM to Docker for Kubernetes (kind) scenarios",
		}, true
	}
	return doctorCheck{
		name:   "docker",
		status: doctorOK,
		detail: detail,
	}, true
}

func checkBuildx(ctx context.Context, probe *doctorProber, hasDocker bool) doctorCheck {
	if !hasDocker {
		return doctorCheck{
			name:   "buildx",
			status: doctorWarn,
			detail: "skipped (docker not found)",
			hint:   "install Docker with the buildx plugin",
		}
	}
	out, err := probe.run(ctx, "docker", "buildx", "version")
	if err != nil {
		return doctorCheck{
			name:   "buildx",
			status: doctorWarn,
			detail: fmt.Sprintf("not available (%s)", firstNonEmptyLine(out, err)),
			hint:   "install the Docker buildx plugin (docker-buildx) for image builds",
		}
	}
	return doctorCheck{
		name:   "buildx",
		status: doctorOK,
		detail: firstNonEmptyLine(out, nil),
	}
}

func checkBinary(probe *doctorProber, name, missingHint string) doctorCheck {
	path, err := probe.lookPath(name)
	if err != nil {
		return doctorCheck{
			name:   name,
			status: doctorWarn,
			detail: "not found on PATH",
			hint:   missingHint,
		}
	}
	return doctorCheck{
		name:   name,
		status: doctorOK,
		detail: path,
	}
}

func parseDockerInfo(out string) (ncpu int, memBytes int64, ok bool) {
	fields := strings.Fields(out)
	if len(fields) < 2 {
		return 0, 0, false
	}
	c, err1 := strconv.Atoi(fields[0])
	m, err2 := strconv.ParseInt(fields[1], 10, 64)
	if err1 != nil || err2 != nil {
		return 0, 0, false
	}
	return c, m, true
}

func firstNonEmptyLine(out string, err error) string {
	for _, line := range strings.Split(out, "\n") {
		if t := strings.TrimSpace(line); t != "" {
			return t
		}
	}
	if err != nil {
		return err.Error()
	}
	return "ok"
}
