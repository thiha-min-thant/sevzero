// Command ciplan decides what one CI run validates and deals scenarios across
// GitHub Actions matrix runners.
//
// Reads:
//   - EVENT: github.event_name
//   - BEFORE: github.event.before (for push events)
//   - SEV: path to the built sev binary (default bin/sev)
//   - PER_RUNNER: k8s scenarios per runner (default 8)
//   - GITHUB_OUTPUT: output file for count and matrix (default stdout)
//   - GITHUB_STEP_SUMMARY: markdown summary file (default stderr)
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
)

const (
	defaultSevBin    = "bin/sev"
	defaultPerRunner = 8
	defaultLinuxPer  = 60
)

type runner interface {
	Run(name string, args ...string) (stdout, stderr string, err error)
}

type execRunner struct{}

func (execRunner) Run(name string, args ...string) (string, string, error) {
	cmd := exec.Command(name, args...)
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	err := cmd.Run()
	return outBuf.String(), errBuf.String(), err
}

type config struct {
	Event       string
	Before      string
	SevBin      string
	PerRunner   int
	OutputPath  string
	SummaryPath string
}

type shard struct {
	Shard string `json:"shard"`
	IDs   string `json:"ids"`
}

type matrixPayload struct {
	Include []shard `json:"include"`
}

func main() {
	cfg, err := configFromEnv(os.Getenv)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ciplan: %v\n", err)
		os.Exit(1)
	}
	if err := run(cfg, execRunner{}, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintf(os.Stderr, "ciplan: %v\n", err)
		os.Exit(1)
	}
}

func configFromEnv(getenv func(string) string) (config, error) {
	sevBin := getenv("SEV")
	if sevBin == "" {
		sevBin = defaultSevBin
	}
	perRunner := defaultPerRunner
	if raw := getenv("PER_RUNNER"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 {
			return config{}, fmt.Errorf("invalid PER_RUNNER %q: must be a positive integer", raw)
		}
		perRunner = n
	}
	return config{
		Event:       getenv("EVENT"),
		Before:      getenv("BEFORE"),
		SevBin:      sevBin,
		PerRunner:   perRunner,
		OutputPath:  getenv("GITHUB_OUTPUT"),
		SummaryPath: getenv("GITHUB_STEP_SUMMARY"),
	}, nil
}

func resolveBase(cfg config, r runner) (base, why string) {
	switch cfg.Event {
	case "pull_request":
		out, _, err := r.Run("git", "rev-list", "--parents", "-n", "1", "HEAD")
		if err == nil && len(strings.Fields(out)) == 3 {
			rev, _, err := r.Run("git", "rev-parse", "HEAD^1")
			if err == nil && strings.TrimSpace(rev) != "" {
				return strings.TrimSpace(rev), ""
			}
		}
		return "", "the checkout is not the merge of a pull request into its base"
	case "push":
		if cfg.Before == "" || strings.Trim(cfg.Before, "0") == "" {
			return "", "the branch is new, there is no commit to compare with"
		}
		if _, _, err := r.Run("git", "fetch", "-q", "--no-tags", "--depth=1", "origin", cfg.Before); err == nil {
			return cfg.Before, ""
		}
		return "", "the commit before this push cannot be fetched (a forced push)"
	default:
		return "", "a run that was started by hand validates everything"
	}
}

func buildShards(ids []string, perK8s int) []shard {
	byTrack := make(map[string][]string)
	for _, id := range ids {
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		track, _, _ := strings.Cut(id, "/")
		byTrack[track] = append(byTrack[track], id)
	}

	shards := make([]shard, 0)
	for track, trackIDs := range byTrack {
		per := defaultLinuxPer
		if track == "k8s" {
			per = perK8s
		}
		parts := (len(trackIDs) + per - 1) / per
		for p := 1; p <= parts; p++ {
			var assigned []string
			for i := p - 1; i < len(trackIDs); i += parts {
				assigned = append(assigned, trackIDs[i])
			}
			name := track
			if parts > 1 {
				name = fmt.Sprintf("%s %d/%d", track, p, parts)
			}
			shards = append(shards, shard{
				Shard: name,
				IDs:   strings.Join(assigned, " "),
			})
		}
	}
	sort.Slice(shards, func(i, j int) bool {
		return shards[i].Shard < shards[j].Shard
	})
	return shards
}

func parseIDs(raw string) []string {
	var ids []string
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line != "" {
			ids = append(ids, line)
		}
	}
	return ids
}

func formatSummary(count int, notes string, shards []shard) string {
	var b strings.Builder
	b.WriteString("### What this run validates\n\n")
	if count == 0 {
		b.WriteString("No scenario: nothing this change touches can alter what a scenario does when it runs.\n")
	} else {
		fmt.Fprintf(&b, "%d scenario(s) on %d runner(s).\n", count, len(shards))
	}
	b.WriteString("\n```\n")
	if notes != "" {
		b.WriteString(strings.TrimRight(notes, "\n"))
		b.WriteByte('\n')
	}
	for _, s := range shards {
		fmt.Fprintf(&b, "%s: %s\n", s.Shard, s.IDs)
	}
	b.WriteString("```\n")
	return b.String()
}

func appendOrWrite(path, content string, fallback io.Writer) error {
	if path == "" {
		_, err := io.WriteString(fallback, content)
		return err
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = io.WriteString(f, content)
	return err
}

func run(cfg config, r runner, stdout, stderr io.Writer) error {
	base, why := resolveBase(cfg, r)
	var (
		rawIDs string
		notes  string
		err    error
	)
	if base != "" {
		rawIDs, notes, err = r.Run(cfg.SevBin, "validate", "--since", base, "--exclude-runtime", "vm", "--list")
		if err != nil {
			if notes != "" {
				_, _ = io.WriteString(stderr, notes)
			}
			return errors.New("the scenarios to validate could not be listed")
		}
	} else {
		notes = fmt.Sprintf("every scenario: %s\n", why)
		rawIDs, _, err = r.Run(cfg.SevBin, "validate", "--all", "--exclude-runtime", "vm", "--list")
		if err != nil {
			return fmt.Errorf("listing all scenarios failed: %w", err)
		}
	}
	if notes != "" {
		_, _ = io.WriteString(stderr, notes)
	}

	ids := parseIDs(rawIDs)
	shards := buildShards(ids, cfg.PerRunner)
	matrixJSON, err := json.Marshal(matrixPayload{Include: shards})
	if err != nil {
		return fmt.Errorf("marshal matrix: %w", err)
	}

	output := fmt.Sprintf("count=%d\nmatrix=%s\n", len(ids), matrixJSON)
	if err := appendOrWrite(cfg.OutputPath, output, stdout); err != nil {
		return fmt.Errorf("write outputs: %w", err)
	}

	summary := formatSummary(len(ids), notes, shards)
	if err := appendOrWrite(cfg.SummaryPath, summary, stderr); err != nil {
		return fmt.Errorf("write summary: %w", err)
	}
	return nil
}
