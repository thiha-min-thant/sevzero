package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"
)

const defaultInitRepoURL = "https://github.com/thiha-min-thant/sevzero.git"

type initRunner struct {
	lookPath func(file string) (string, error)
	run      func(ctx context.Context, name string, args ...string) (string, error)
}

func defaultInitRunner() *initRunner {
	return &initRunner{
		lookPath: exec.LookPath,
		run: func(ctx context.Context, name string, args ...string) (string, error) {
			out, err := exec.CommandContext(ctx, name, args...).CombinedOutput()
			return strings.TrimSpace(string(out)), err
		},
	}
}

type initOptions struct {
	dir  string
	ref  string
	repo string
}

func newInitCmd(a *app) *cobra.Command {
	var opts initOptions
	cmd := &cobra.Command{
		Use:     "init",
		Short:   "Download or update scenarios and quizzes into your local sev home",
		GroupID: groupTools,
		Long: `init clones the sevzero repository (shallow) into <home>/repo so sev can
find scenarios and exam question banks from any working directory.

If <dir> already contains a git checkout, init updates it in place.`,
		Example: `  sev init                      # clone or update ~/.sevzero/repo
  sev init --ref v0.2.0         # pin to a specific release tag or branch
  sev init --dir ~/sevzero-data # install into a custom directory`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			ctx, cancel := signalContext(cmd.Context())
			defer cancel()
			return a.runInit(ctx, opts)
		},
	}
	cmd.Flags().StringVar(&opts.dir, "dir", "", "target directory for the sevzero checkout (default <home>/repo)")
	cmd.Flags().StringVar(&opts.ref, "ref", "", "branch or tag to check out")
	cmd.Flags().StringVar(&opts.repo, "repo", defaultInitRepoURL, "git repository URL to clone from")
	return cmd
}

func (a *app) runInit(ctx context.Context, opts initOptions) error {
	runner := a.initRunner
	if runner == nil {
		runner = defaultInitRunner()
	}

	if _, err := runner.lookPath("git"); err != nil {
		return fmt.Errorf("git not found on PATH; install git to download scenarios and quizzes: %w", err)
	}

	repo := strings.TrimSpace(opts.repo)
	if repo == "" {
		repo = defaultInitRepoURL
	}
	if strings.HasPrefix(repo, "-") {
		return fmt.Errorf("invalid --repo value %q: must not start with '-'", repo)
	}

	ref := strings.TrimSpace(opts.ref)
	if strings.HasPrefix(ref, "-") {
		return fmt.Errorf("invalid --ref value %q: must not start with '-'", ref)
	}

	defaultDir := filepath.Join(a.opts.home, "repo")
	dir := strings.TrimSpace(opts.dir)
	if dir == "" {
		dir = defaultDir
	}

	gitDir := filepath.Join(dir, ".git")
	if _, err := os.Stat(gitDir); err == nil {
		if err := a.updateRepo(ctx, runner, dir, ref); err != nil {
			return err
		}
	} else {
		if err := a.cloneRepo(ctx, runner, repo, dir, ref); err != nil {
			return err
		}
	}

	scenariosPath := filepath.Join(dir, "scenarios")
	quizzesPath := filepath.Join(dir, "quizzes")
	fmt.Fprintf(a.out, "Ready: %s\n", dir)
	fmt.Fprintf(a.out, "  scenarios: %s\n", scenariosPath)
	fmt.Fprintf(a.out, "  quizzes:   %s\n", quizzesPath)
	if filepath.Clean(dir) != filepath.Clean(defaultDir) {
		fmt.Fprintf(a.out, "\nNote: custom --dir used; pass --scenarios %s --quizzes %s (or set SEV_SCENARIOS / SEV_QUIZZES).\n", scenariosPath, quizzesPath)
	}
	fmt.Fprintln(a.out, "\nNext: run `sev doctor` to verify your setup, or `sev list` to browse scenarios.")
	return nil
}

func (a *app) cloneRepo(ctx context.Context, runner *initRunner, repo, dir, ref string) error {
	if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
		return fmt.Errorf("create parent directory for %q: %w", dir, err)
	}
	args := []string{"clone", "--depth", "1"}
	if ref != "" {
		args = append(args, "--branch", ref)
	}
	args = append(args, repo, dir)

	fmt.Fprintf(a.err, "Cloning %s into %s...\n", repo, dir)
	out, err := runner.run(ctx, "git", args...)
	if err != nil {
		return formatGitError("git clone", out, err)
	}
	return nil
}

func (a *app) updateRepo(ctx context.Context, runner *initRunner, dir, ref string) error {
	if ref == "" {
		fmt.Fprintf(a.err, "Updating %s...\n", dir)
		out, err := runner.run(ctx, "git", "-C", dir, "pull", "--ff-only")
		if err != nil {
			return formatGitError("git pull", out, err)
		}
		return nil
	}

	fmt.Fprintf(a.err, "Updating %s to %s...\n", dir, ref)
	out, err := runner.run(ctx, "git", "-C", dir, "fetch", "--depth", "1", "origin", ref)
	if err != nil {
		return formatGitError("git fetch", out, err)
	}
	out, err = runner.run(ctx, "git", "-C", dir, "checkout", "FETCH_HEAD")
	if err != nil {
		return formatGitError("git checkout", out, err)
	}
	return nil
}

func formatGitError(op, out string, err error) error {
	if out != "" {
		return fmt.Errorf("%s failed: %w\n%s", op, err, out)
	}
	return fmt.Errorf("%s failed: %w", op, err)
}
