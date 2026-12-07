package main

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/scenario/affected"
)

// affectedSince narrows specs to the scenarios that the difference between
// a git revision and the working tree can affect, and says why on standard
// error. The rules are in internal/scenario/affected; this is the part that
// asks git.
func (a *app) affectedSince(ctx context.Context, rev string, specs []*scenario.Spec) ([]*scenario.Spec, error) {
	if strings.HasPrefix(rev, "-") {
		return nil, fmt.Errorf("--since takes a git revision, not %q", rev)
	}
	root, err := filepath.Abs(a.opts.scenariosDir)
	if err != nil {
		return nil, err
	}
	// git prints the top of the checkout with symlinks resolved (/private/var
	// for /var on macOS); the root has to be spelled the same way.
	if resolved, err := filepath.EvalSymlinks(root); err == nil {
		root = resolved
	}
	top, err := git(ctx, root, "rev-parse", "--show-toplevel")
	if err != nil {
		return nil, fmt.Errorf("--since compares with a git revision, and %s is not in a git checkout: %w", a.opts.scenariosDir, err)
	}
	top = strings.TrimRight(top, "\r\n")
	if _, err := git(ctx, top, "rev-parse", "--verify", "--quiet", rev+"^{commit}"); err != nil {
		return nil, fmt.Errorf("--since: %q is not a commit this checkout has (a shallow clone has to fetch it first)", rev)
	}
	rel, err := filepath.Rel(top, root)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return nil, fmt.Errorf("--since: %s is outside the checkout at %s", root, top)
	}

	// Tracked files that differ from the revision, staged or not, and files
	// git does not know yet: a new scenario counts before its first commit.
	differ, err := git(ctx, top, "diff", "--name-only", "--no-renames", "-z", rev, "--")
	if err != nil {
		return nil, fmt.Errorf("--since: %w", err)
	}
	untracked, err := git(ctx, top, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return nil, fmt.Errorf("--since: %w", err)
	}
	var changed []string
	for _, path := range strings.Split(differ+untracked, "\x00") {
		if path != "" {
			changed = append(changed, path)
		}
	}

	known := make([]affected.Scenario, 0, len(specs))
	byID := make(map[string]*scenario.Spec, len(specs))
	for _, spec := range specs {
		addons, err := affected.AddonsOf(spec.Dir)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", spec.ID, err)
		}
		known = append(known, affected.Scenario{ID: spec.ID, Addons: addons})
		byID[spec.ID] = spec
	}
	plan := affected.Select(changed, filepath.ToSlash(rel), known)

	fmt.Fprintf(a.err, "%d file(s) differ from %s\n", len(changed), rev)
	for _, reason := range plan.Reasons {
		fmt.Fprintf(a.err, "  %s\n", reason)
	}
	if len(plan.IDs) == 0 {
		fmt.Fprintln(a.err, "no scenario is affected: nothing to validate")
	} else {
		fmt.Fprintf(a.err, "%d of %d scenario(s) to validate\n", len(plan.IDs), len(specs))
	}
	selected := make([]*scenario.Spec, 0, len(plan.IDs))
	for _, id := range plan.IDs {
		selected = append(selected, byID[id])
	}
	return selected, nil
}

// git runs one git command in dir and returns what it printed.
func git(ctx context.Context, dir string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", dir}, args...)...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		if msg := strings.TrimSpace(stderr.String()); msg != "" {
			return "", fmt.Errorf("git %s: %s: %w", args[0], msg, err)
		}
		return "", fmt.Errorf("git %s: %w", args[0], err)
	}
	return stdout.String(), nil
}
