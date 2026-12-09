// Package affected answers one question, for CI and for a contributor about
// to push: which scenarios can behave differently because of a set of
// changed files?
//
// Validating a scenario takes a container or a cluster and up to a few
// minutes, so a change to one scenario should cost one validation and only
// a change to what runs every scenario should cost all of them.
//
// The rules are one-sided on purpose. A path either is known to be unable
// to change what a scenario does when it runs, or it selects something;
// a path nobody thought of selects everything.
package affected

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// AddonsDir is the directory of a track that holds software several of its
// scenarios install ("Add-ons" in spec/scenario-format.md).
const AddonsDir = "_addons"

// Scenario is what Select has to know about one scenario.
type Scenario struct {
	// ID is track/topic/name, which is also the scenario's directory under
	// the scenarios root.
	ID string
	// Addons names the add-ons of its track that the scenario installs.
	Addons []string
}

// Plan is what a change costs.
type Plan struct {
	// All is true when the change can affect every scenario.
	All bool
	// IDs are the scenarios to validate, sorted; every id when All is true.
	IDs []string
	// Reasons explains the plan, one line per scenario or rule, in the order
	// a reader wants: the widest first.
	Reasons []string
}

// inertDirs and inertFiles are read by people, by the linters, by the quiz
// command or by an author's own tools, and never by a scenario that runs or
// by the code that runs it. The Go code of this module is not listed,
// whatever it is for: it is compiled into the binary that runs every
// scenario, and saying which of it validation can reach is a proof nobody
// would keep up to date. hack/ is listed although it holds Go: that code is
// a module of its own, which the binary cannot import without a change to
// go.mod, and go.mod selects everything.
var (
	inertDirs  = []string{"docs/", "quizzes/", "spec/", ".claude/", ".factory/", "hack/"}
	inertFiles = map[string]bool{"LICENSE": true, ".gitignore": true, "Makefile": true}
)

// inert reports whether a path outside the scenarios root cannot change
// what a scenario does when it runs.
func inert(path string) bool {
	if strings.HasSuffix(path, ".md") || inertFiles[path] {
		return true
	}
	for _, dir := range inertDirs {
		if strings.HasPrefix(path, dir) {
			return true
		}
	}
	return false
}

// Select decides what the changed files cost. Paths are relative to the
// top of the repository and use forward slashes, as git prints them; root
// is the scenarios directory in the same form ("scenarios").
//
//   - A file in a scenario's directory selects that scenario. A directory
//     that is not a scenario any more (it was removed or renamed) selects
//     nothing.
//   - A file of an add-on selects the scenarios of the track that install
//     it. Its Markdown is documentation and selects nothing.
//   - Any other file under a track is shared by the track in a way these
//     rules do not know, and selects the whole track; directly under the
//     root it selects everything.
//   - Outside the root, documentation, question banks, the format
//     specification, the authoring skills, the authors' tools under hack/
//     and the Makefile select nothing.
//     Everything else (Go code, go.mod, the workflow, a path these rules
//     have never seen) selects everything.
func Select(changed []string, root string, scenarios []Scenario) Plan {
	root = strings.Trim(root, "/") + "/"
	known := make(map[string]bool, len(scenarios))
	for _, s := range scenarios {
		known[s.ID] = true
	}

	var (
		everything []string              // paths that select every scenario
		tracks     = map[string]string{} // track -> first path that selects it
		addons     = map[string]bool{}   // track/addon
		own        = map[string]bool{}   // scenario ids whose own files changed
		removed    = map[string]bool{}   // directories that are no scenario
	)
	for _, path := range changed {
		path = strings.TrimPrefix(filepath.ToSlash(path), "./")
		if path == "" {
			continue
		}
		if !strings.HasPrefix(path, root) {
			if !inert(path) {
				everything = append(everything, path)
			}
			continue
		}
		parts := strings.Split(strings.TrimPrefix(path, root), "/")
		switch {
		case len(parts) >= 4 && parts[1] == AddonsDir:
			if !strings.HasSuffix(path, ".md") {
				addons[parts[0]+"/"+parts[2]] = true
			}
		case len(parts) >= 4 && !strings.HasPrefix(parts[1], "_"):
			id := strings.Join(parts[:3], "/")
			if known[id] {
				own[id] = true
			} else {
				removed[id] = true
			}
		case strings.HasSuffix(path, ".md"):
			// A note beside the scenarios; nothing reads it.
		case len(parts) >= 2:
			if _, seen := tracks[parts[0]]; !seen {
				tracks[parts[0]] = path
			}
		default:
			everything = append(everything, path)
		}
	}

	var plan Plan
	why := map[string]string{}
	if len(everything) > 0 {
		plan.All = true
		line := fmt.Sprintf("every scenario: %s can change how every scenario runs", everything[0])
		if n := len(everything) - 1; n > 0 {
			line += fmt.Sprintf(" (and %d more such paths)", n)
		}
		plan.Reasons = append(plan.Reasons, line)
	}
	for _, track := range sortedKeys(tracks) {
		plan.Reasons = append(plan.Reasons, fmt.Sprintf("every %s scenario: %s is not inside one scenario or add-on", track, tracks[track]))
	}
	for _, s := range scenarios {
		track := s.ID[:strings.IndexByte(s.ID+"/", '/')]
		switch {
		case own[s.ID]:
			why[s.ID] = "its own files changed"
		case usesChanged(track, s.Addons, addons) != "":
			why[s.ID] = fmt.Sprintf("it installs the add-on %s, which changed", usesChanged(track, s.Addons, addons))
		case tracks[track] != "" || plan.All:
			why[s.ID] = ""
		default:
			continue
		}
		plan.IDs = append(plan.IDs, s.ID)
	}
	sort.Strings(plan.IDs)
	for _, id := range plan.IDs {
		if why[id] != "" {
			plan.Reasons = append(plan.Reasons, id+": "+why[id])
		}
	}
	for _, id := range sortedKeys(removed) {
		plan.Reasons = append(plan.Reasons, id+": no longer a scenario, nothing to validate")
	}
	return plan
}

// usesChanged names the first changed add-on the scenario installs, or "".
func usesChanged(track string, uses []string, changed map[string]bool) string {
	for _, name := range uses {
		if changed[track+"/"+name] {
			return name
		}
	}
	return ""
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

var addonRef = regexp.MustCompile(`\b` + AddonsDir + `/([a-z0-9]+(?:-[a-z0-9]+)*)`)

// AddonsOf names the add-ons a scenario installs: the ones its scripts
// refer to as _addons/<name>, which is how setup.sh finds an add-on's
// install.sh. The names are sorted.
func AddonsOf(dir string) ([]string, error) {
	scripts, err := filepath.Glob(filepath.Join(dir, "*.sh"))
	if err != nil {
		return nil, err
	}
	found := map[string]bool{}
	for _, script := range scripts {
		data, err := os.ReadFile(script)
		if err != nil {
			return nil, err
		}
		for _, m := range addonRef.FindAllSubmatch(data, -1) {
			found[string(m[1])] = true
		}
	}
	return sortedKeys(found), nil
}
