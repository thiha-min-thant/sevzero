// Command scaffold generates a new Linux or Kubernetes scenario directory from
// the templates under .claude/skills/new-{linux,k8s}-scenario/assets.
//
// Usage:
//
//	go run ./hack/tools/scaffold linux <topic> <name> <service> ["Title"] [--ctf]
//	go run ./hack/tools/scaffold k8s   <topic> <name> <app> <namespace> ["Title"] [--chaos-mesh] [--ctf] [--task]
package main

import (
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

const defaultTitle = "TODO title (3-80 characters)"

var slugRe = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)

func main() {
	os.Exit(run(os.Args[1:], ".", os.Stdout, os.Stderr))
}

func usage(w io.Writer) {
	fmt.Fprintln(w, `usage:
  scaffold linux <topic> <name> <service> ["Title"] [--ctf]
  scaffold k8s   <topic> <name> <app> <namespace> ["Title"] [--chaos-mesh] [--ctf] [--task]`)
}

func run(args []string, root string, stdout, stderr io.Writer) int {
	if len(args) < 1 {
		usage(stderr)
		return 2
	}
	if _, err := os.Stat(filepath.Join(root, "spec", "scenario-format.md")); err != nil {
		fmt.Fprintln(stderr, "run this inside the sevzero repository")
		return 2
	}

	switch args[0] {
	case "linux":
		return runLinux(args[1:], root, stdout, stderr)
	case "k8s":
		return runK8s(args[1:], root, stdout, stderr)
	default:
		usage(stderr)
		return 2
	}
}

func validateSlugs(stderr io.Writer, values ...string) bool {
	for _, v := range values {
		if !slugRe.MatchString(v) {
			fmt.Fprintf(stderr, "'%s' must be lowercase letters, digits and dashes\n", v)
			return false
		}
	}
	return true
}

func runLinux(args []string, root string, stdout, stderr io.Writer) int {
	if len(args) < 3 {
		usage(stderr)
		return 2
	}
	topic, name, svc := args[0], args[1], args[2]
	title := defaultTitle
	ctf := false
	for _, arg := range args[3:] {
		if arg == "--ctf" {
			ctf = true
		} else {
			title = arg
		}
	}
	if !validateSlugs(stderr, topic, name, svc) {
		return 2
	}

	dir := filepath.Join(root, "scenarios", "linux", topic, name)
	if _, err := os.Stat(dir); err == nil {
		fmt.Fprintf(stderr, "%s already exists\n", dir)
		return 1
	}

	id := "linux/" + topic + "/" + name
	svcEnv := strings.ToUpper(strings.ReplaceAll(svc, "-", "_")) + "_INSTANCE"
	assets := filepath.Join(root, ".claude", "skills", "new-linux-scenario", "assets")
	repl := strings.NewReplacer(
		"__ID__", id,
		"__TOPIC__", topic,
		"__NAME__", name,
		"__SVC__", svc,
		"__SVC_ENV__", svcEnv,
		"__TITLE__", title,
	)

	if err := os.MkdirAll(dir, 0o755); err != nil {
		fmt.Fprintf(stderr, "scaffold: %v\n", err)
		return 1
	}

	files := []struct {
		src  string
		dst  string
		mode fs.FileMode
	}{
		{"scenario.yaml", "scenario.yaml", 0o644},
		{"Dockerfile", "Dockerfile", 0o644},
		{"service", svc, 0o755},
	}
	if ctf {
		files = append(files,
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"setup-ctf.sh", "setup.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"check-ctf.sh", "check.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"solution-ctf.sh", "solution.sh", 0o755},
		)
	} else {
		files = append(files,
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"setup.sh", "setup.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"check.sh", "check.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"solution.sh", "solution.sh", 0o755},
		)
	}

	for _, f := range files {
		if err := renderFile(filepath.Join(assets, f.src), filepath.Join(dir, f.dst), repl, f.mode); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
	}
	if ctf {
		if err := replaceInFile(filepath.Join(dir, "scenario.yaml"), "type: fix\n", "type: ctf\n"); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
	}

	printSummary(stdout, dir, id)
	return 0
}

func runK8s(args []string, root string, stdout, stderr io.Writer) int {
	if len(args) < 4 {
		usage(stderr)
		return 2
	}
	topic, name, app, ns := args[0], args[1], args[2], args[3]
	title := defaultTitle
	var chaos, ctf, task bool
	for _, arg := range args[4:] {
		switch arg {
		case "--chaos-mesh":
			chaos = true
		case "--ctf":
			ctf = true
		case "--task":
			task = true
		default:
			title = arg
		}
	}
	if ctf && task {
		fmt.Fprintln(stderr, "--ctf and --task exclude each other")
		return 2
	}
	if !validateSlugs(stderr, topic, name, app, ns) {
		return 2
	}

	dir := filepath.Join(root, "scenarios", "k8s", topic, name)
	if _, err := os.Stat(dir); err == nil {
		fmt.Fprintf(stderr, "%s already exists\n", dir)
		return 1
	}

	clusterSrc, err := findFirst(filepath.Join(root, "scenarios", "k8s"), func(p string, d fs.DirEntry) bool {
		return !d.IsDir() && d.Name() == "cluster.yaml"
	})
	if err != nil || clusterSrc == "" {
		fmt.Fprintln(stderr, "no existing k8s scenario to copy cluster.yaml from")
		return 1
	}

	id := "k8s/" + topic + "/" + name
	assets := filepath.Join(root, ".claude", "skills", "new-k8s-scenario", "assets")
	repl := strings.NewReplacer(
		"__ID__", id,
		"__TOPIC__", topic,
		"__NAME__", name,
		"__APP__", app,
		"__NS__", ns,
		"__TITLE__", title,
	)

	if err := os.MkdirAll(filepath.Join(dir, "manifests"), 0o755); err != nil {
		fmt.Fprintf(stderr, "scaffold: %v\n", err)
		return 1
	}

	files := []struct {
		src  string
		dst  string
		mode fs.FileMode
	}{
		{"scenario.yaml", "scenario.yaml", 0o644},
		{"00-namespace.yaml", filepath.Join("manifests", "00-namespace.yaml"), 0o644},
		{"10-app.yaml", filepath.Join("manifests", "10-"+app+".yaml"), 0o644},
		{"20-client.yaml", filepath.Join("manifests", "20-"+app+"-client.yaml"), 0o644},
	}
	if ctf {
		files = append(files,
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"setup-ctf.sh", "setup.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"check-ctf.sh", "check.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"solution-ctf.sh", "solution.sh", 0o755},
		)
	} else {
		files = append(files,
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"setup.sh", "setup.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"check.sh", "check.sh", 0o755},
			struct {
				src  string
				dst  string
				mode fs.FileMode
			}{"solution.sh", "solution.sh", 0o755},
		)
	}

	for _, f := range files {
		if err := renderFile(filepath.Join(assets, f.src), filepath.Join(dir, f.dst), repl, f.mode); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
	}
	if ctf {
		if err := replaceInFile(filepath.Join(dir, "scenario.yaml"), "type: fix\n", "type: ctf\n"); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
	}
	if task {
		if err := replaceInFile(filepath.Join(dir, "scenario.yaml"), "type: fix\n", "type: task\n"); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
		if err := replaceInFile(filepath.Join(dir, "scenario.yaml"), "time_limit: 20m\n", "time_limit: 12m\n"); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
		fmt.Fprintln(stdout, "type: task: rewrite the brief as a result to build, make setup.sh wait for the")
		fmt.Fprintln(stdout, "  healthy starting state, and grade behaviour (spec/scenario-format.md, 'Tasks').")
	}

	if err := copyClusterYAML(clusterSrc, filepath.Join(dir, "cluster.yaml"), id); err != nil {
		fmt.Fprintf(stderr, "scaffold: %v\n", err)
		return 1
	}

	if chaos {
		vendor, err := findFirst(filepath.Join(root, "scenarios", "k8s"), func(p string, d fs.DirEntry) bool {
			return d.IsDir() && strings.HasSuffix(filepath.ToSlash(p), "/manifests/chaos-mesh")
		})
		if err != nil || vendor == "" {
			fmt.Fprintln(stderr, "no vendored Chaos Mesh tree found to copy")
			return 1
		}
		if err := copyTree(vendor, filepath.Join(dir, "manifests", "chaos-mesh")); err != nil {
			fmt.Fprintf(stderr, "scaffold: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "copied the vendored Chaos Mesh install from %s\n", vendor)
		fmt.Fprintln(stdout, "setup.sh must install it in the documented order before any chaos object:")
		fmt.Fprintln(stdout, "  see docs/chaos-engineering.md, 'The vendored chaos tree is applied in order', and")
		fmt.Fprintf(stdout, "  %s for a working sequence.\n", filepath.Join(filepath.Dir(vendor), "..", "setup.sh"))
	}

	printSummary(stdout, dir, id)
	return 0
}

func renderFile(src, dst string, repl *strings.Replacer, mode fs.FileMode) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	return os.WriteFile(dst, []byte(repl.Replace(string(data))), mode)
}

func replaceInFile(path, oldStr, newStr string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	updated := strings.Replace(string(data), oldStr, newStr, 1)
	return os.WriteFile(path, []byte(updated), 0o644)
}

func copyClusterYAML(src, dst, id string) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	lines := strings.Split(string(data), "\n")
	for i := 0; i < len(lines) && i < 2; i++ {
		if strings.HasPrefix(lines[i], "# ") {
			lines[i] = "# Single-node kind cluster for " + id + "."
		}
	}
	return os.WriteFile(dst, []byte(strings.Join(lines, "\n")), 0o644)
}

func findFirst(root string, match func(string, fs.DirEntry) bool) (string, error) {
	var hits []string
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if match(p, d) {
			hits = append(hits, p)
		}
		return nil
	})
	if err != nil {
		return "", err
	}
	sort.Strings(hits)
	if len(hits) == 0 {
		return "", nil
	}
	return hits[0], nil
}

func copyTree(src, dst string) error {
	return filepath.WalkDir(src, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, p)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		return os.WriteFile(target, data, info.Mode().Perm())
	})
}

func printSummary(w io.Writer, dir, id string) {
	fmt.Fprintf(w, "created %s\n", dir)
	fmt.Fprintln(w, "finish the TODOs in:")
	var todoFiles []string
	_ = filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() && d.Name() == "chaos-mesh" {
			return filepath.SkipDir
		}
		if d.IsDir() {
			return nil
		}
		data, err := os.ReadFile(p)
		if err == nil && strings.Contains(string(data), "TODO") {
			if rel, err := filepath.Rel(dir, p); err == nil {
				todoFiles = append(todoFiles, filepath.ToSlash(rel))
			}
		}
		return nil
	})
	sort.Strings(todoFiles)
	for _, f := range todoFiles {
		fmt.Fprintf(w, "  %s\n", f)
	}
	fmt.Fprintf(w, "then: make lint && bin/sev validate %s\n", id)
}
