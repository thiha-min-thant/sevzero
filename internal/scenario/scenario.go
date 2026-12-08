// Package scenario loads and validates scenario directories and runs the
// validation loop that every scenario must pass.
package scenario

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"

	"github.com/thiha-min-thant/sevzero/internal/exam"
	"github.com/thiha-min-thant/sevzero/internal/policy"
)

// Tracks.
const (
	TrackLinux = "linux"
	TrackK8s   = "k8s"
)

// Scenario types. TypeFix grades a repair; TypeCTF grades a flag the
// trainee finds in the environment and submits with sev check --flag;
// TypeTask grades something the trainee builds from the brief in an
// environment where nothing is broken; TypeGuided walks a trainee through
// ordered steps graded individually by check.sh.
const (
	TypeFix    = "fix"
	TypeCTF    = "ctf"
	TypeTask   = "task"
	TypeGuided = "guided"
)

// Script file names inside a scenario directory.
const (
	FileSpec     = "scenario.yaml"
	FileSetup    = "setup.sh"
	FileCheck    = "check.sh"
	FileSolution = "solution.sh"
	FileDocker   = "Dockerfile"
	FileCluster  = "cluster.yaml"
	DirManifests = "manifests"
)

// MaxExamRefs bounds the exams list: a scenario that claims to be practice
// for everything is practice for nothing.
const MaxExamRefs = 6

// Time limit bounds.
const (
	MinTimeLimit = 5 * time.Minute
	MaxTimeLimit = 4 * time.Hour
)

var (
	idPattern        = regexp.MustCompile(`^(linux|k8s)/[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$`)
	topicPattern     = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)
	timeLimitPattern = regexp.MustCompile(`^[1-9][0-9]*(m|h)$`)
	levels           = []string{"beginner", "intermediate", "advanced"}
	types            = []string{TypeFix, TypeCTF, TypeTask, TypeGuided}
	implemented      = []string{TypeFix, TypeCTF, TypeTask, TypeGuided}

	// FlagPattern is the shape of a ctf flag: sev{ and 16 lowercase hex
	// digits. setup.sh derives the digits from the session nonce
	// (spec/scenario-format.md, "Flags") so every session has its own.
	FlagPattern = regexp.MustCompile(`^sev\{[0-9a-f]{16}\}$`)
)

// Step is one ordered stage in a guided scenario.
type Step struct {
	Title  string `yaml:"title" json:"title"`
	Prompt string `yaml:"prompt" json:"prompt"`
}

// Guided step bounds.
const (
	MinSteps      = 2
	MaxSteps      = 8
	MinStepTitle  = 3
	MaxStepTitle  = 80
	MinStepPrompt = 10
	MaxStepPrompt = 600
)

// Spec is the parsed scenario.yaml plus the directory it came from.
type Spec struct {
	SpecVersion int      `yaml:"spec_version"`
	ID          string   `yaml:"id"`
	Title       string   `yaml:"title"`
	Description string   `yaml:"description"`
	Track       string   `yaml:"track"`
	Topic       string   `yaml:"topic"`
	Level       string   `yaml:"level"`
	TimeLimit   string   `yaml:"time_limit"`
	Type        string   `yaml:"type"`
	Steps       []Step   `yaml:"steps,omitempty"`
	Hints       []string `yaml:"hints"`
	Privileges  []string `yaml:"privileges"`
	// Exams lists the curriculum domains this scenario is practice for, as
	// exam/domain references (internal/exam). Optional.
	Exams []string `yaml:"exams"`

	// Dir is the absolute scenario directory. Not part of the YAML.
	Dir string `yaml:"-"`

	limit time.Duration
	privs []policy.Privilege
}

// Name is the last element of the id.
func (s *Spec) Name() string {
	return s.ID[strings.LastIndexByte(s.ID, '/')+1:]
}

// Duration is the parsed time limit.
func (s *Spec) Duration() time.Duration { return s.limit }

// PrivilegeList is the parsed, validated privileges.
func (s *Spec) PrivilegeList() []policy.Privilege { return s.privs }

// PracticeFor reports whether the scenario is tagged for the exam, and with
// which of its domains.
func (s *Spec) PracticeFor(examID string) []string {
	var domains []string
	for _, ref := range s.Exams {
		if i := strings.IndexByte(ref, '/'); i > 0 && ref[:i] == examID {
			domains = append(domains, ref[i+1:])
		}
	}
	return domains
}

// Path returns the absolute path of a file inside the scenario directory.
func (s *Spec) Path(name string) string { return filepath.Join(s.Dir, name) }

// Script reads one of the scenario's scripts.
func (s *Spec) Script(name string) ([]byte, error) {
	data, err := os.ReadFile(s.Path(name))
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", name, err)
	}
	return data, nil
}

// Load reads and validates the scenario in dir.
func Load(dir string) (*Spec, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(filepath.Join(abs, FileSpec))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", dir, err)
	}
	defer f.Close()

	var spec Spec
	dec := yaml.NewDecoder(f)
	dec.KnownFields(true)
	if err := dec.Decode(&spec); err != nil {
		return nil, fmt.Errorf("%s: parse %s: %w", dir, FileSpec, err)
	}
	spec.Dir = abs
	if err := spec.validate(); err != nil {
		return nil, fmt.Errorf("%s: %w", dir, err)
	}
	return &spec, nil
}

// validate mirrors spec/scenario.schema.json and adds the checks that need
// the filesystem.
func (s *Spec) validate() error {
	var problems []string
	add := func(format string, args ...any) {
		problems = append(problems, fmt.Sprintf(format, args...))
	}

	if s.SpecVersion != 1 {
		add("spec_version must be 1, got %d", s.SpecVersion)
	}
	if !idPattern.MatchString(s.ID) {
		add("id %q must look like track/topic/name using lowercase letters, digits and dashes", s.ID)
	} else {
		parts := strings.Split(s.ID, "/")
		if s.Track != parts[0] {
			add("track %q does not match id %q", s.Track, s.ID)
		}
		if s.Topic != parts[1] {
			add("topic %q does not match id %q", s.Topic, s.ID)
		}
		if got := lastElements(s.Dir, 3); got != s.ID {
			add("id %q does not match the directory path %q", s.ID, got)
		}
	}
	if n := len(s.Title); n < 3 || n > 80 {
		add("title must be 3-80 characters, got %d", n)
	}
	if n := len(s.Description); n < 20 || n > 2000 {
		add("description must be 20-2000 characters, got %d", n)
	}
	if s.Track != TrackLinux && s.Track != TrackK8s {
		add("track must be linux or k8s, got %q", s.Track)
	}
	if !topicPattern.MatchString(s.Topic) {
		add("topic %q must use lowercase letters, digits and dashes", s.Topic)
	}
	if !contains(levels, s.Level) {
		add("level must be one of %s, got %q", strings.Join(levels, ", "), s.Level)
	}
	if !timeLimitPattern.MatchString(s.TimeLimit) {
		add("time_limit %q must be whole minutes or hours such as 20m or 1h", s.TimeLimit)
	} else {
		d, err := time.ParseDuration(s.TimeLimit)
		switch {
		case err != nil:
			add("time_limit %q: %v", s.TimeLimit, err)
		case d < MinTimeLimit || d > MaxTimeLimit:
			add("time_limit %s must be between %s and %s", s.TimeLimit, MinTimeLimit, MaxTimeLimit)
		default:
			s.limit = d
		}
	}
	switch {
	case !contains(types, s.Type):
		add("type must be one of %s, got %q", strings.Join(types, ", "), s.Type)
	case !contains(implemented, s.Type):
		add("type %q is not implemented yet; only %s scenarios run in this version", s.Type, strings.Join(implemented, ", "))
	}
	if s.Type == TypeGuided {
		if n := len(s.Steps); n < MinSteps || n > MaxSteps {
			add("steps must have %d-%d entries for guided scenarios, got %d", MinSteps, MaxSteps, n)
		}
		for i, st := range s.Steps {
			if n := len(strings.TrimSpace(st.Title)); n < MinStepTitle || n > MaxStepTitle {
				add("step %d title must be %d-%d characters, got %d", i+1, MinStepTitle, MaxStepTitle, n)
			}
			if n := len(strings.TrimSpace(st.Prompt)); n < MinStepPrompt || n > MaxStepPrompt {
				add("step %d prompt must be %d-%d characters, got %d", i+1, MinStepPrompt, MaxStepPrompt, n)
			}
		}
	} else if len(s.Steps) > 0 {
		add("steps are only allowed for guided scenarios")
	}
	if n := len(s.Hints); n < 1 || n > 10 {
		add("hints must have 1-10 entries, got %d", n)
	}
	for i, h := range s.Hints {
		if n := len(strings.TrimSpace(h)); n < 1 || n > 300 {
			add("hint %d must be 1-300 characters", i+1)
		}
	}
	privs, err := policy.ParseAll(s.Privileges)
	if err != nil {
		add("privileges: %v", err)
	} else {
		s.privs = privs
		if s.Track == TrackK8s && len(privs) > 0 {
			add("privileges are not supported on the k8s track")
		}
	}
	if len(s.Exams) > MaxExamRefs {
		add("exams must have at most %d entries, got %d", MaxExamRefs, len(s.Exams))
	}
	seenRef := map[string]bool{}
	for _, ref := range s.Exams {
		if _, _, err := exam.SplitRef(ref); err != nil {
			add("exams: %v", err)
		} else if seenRef[ref] {
			add("exams: %q is listed twice", ref)
		}
		seenRef[ref] = true
	}

	for _, name := range []string{FileSetup, FileCheck, FileSolution} {
		if err := requireFile(s.Dir, name); err != nil {
			add("%v", err)
		}
	}
	switch s.Track {
	case TrackLinux:
		if err := requireFile(s.Dir, FileDocker); err != nil {
			add("%v", err)
		}
	case TrackK8s:
		if err := requireFile(s.Dir, FileCluster); err != nil {
			add("%v", err)
		}
		if info, err := os.Stat(filepath.Join(s.Dir, DirManifests)); err != nil || !info.IsDir() {
			add("%s/ directory is missing", DirManifests)
		}
	}

	if len(problems) == 0 {
		return nil
	}
	return fmt.Errorf("invalid %s:\n  - %s", FileSpec, strings.Join(problems, "\n  - "))
}

// Discover loads every scenario under root (root/<track>/<topic>/<name>).
// Valid scenarios are returned sorted by id. Scenarios that fail to load are
// reported through the returned error, which lists all of them, while the
// valid ones are still returned so callers can list or run them.
func Discover(root string) ([]*Spec, error) {
	specs, broken := discover(root)
	if len(broken) == 0 {
		return specs, nil
	}
	return specs, errors.Join(broken...)
}

func discover(root string) ([]*Spec, []error) {
	matches, _ := filepath.Glob(filepath.Join(root, "*", "*", "*", FileSpec))
	var (
		specs  []*Spec
		broken []error
	)
	for _, m := range matches {
		spec, err := Load(filepath.Dir(m))
		if err != nil {
			broken = append(broken, err)
			continue
		}
		specs = append(specs, spec)
	}
	sort.Slice(specs, func(i, j int) bool { return specs[i].ID < specs[j].ID })
	return specs, broken
}

// Find resolves a user-supplied reference to one scenario. The reference may
// be a directory containing scenario.yaml, a full id such as
// linux/process/runaway-logger, a topic/name pair, or a bare name, as long
// as it identifies exactly one scenario under root.
func Find(root, ref string) (*Spec, error) {
	ref = strings.TrimSpace(strings.TrimSuffix(ref, "/"))
	if ref == "" {
		return nil, errors.New("scenario reference is empty")
	}
	if info, err := os.Stat(filepath.Join(ref, FileSpec)); err == nil && !info.IsDir() {
		return Load(ref)
	}
	if idPattern.MatchString(ref) {
		if _, err := os.Stat(filepath.Join(root, ref, FileSpec)); err == nil {
			return Load(filepath.Join(root, ref))
		}
	}

	specs, broken := discover(root)
	var matches []*Spec
	for _, s := range specs {
		if s.ID == ref || strings.HasSuffix(s.ID, "/"+ref) {
			matches = append(matches, s)
		}
	}
	switch len(matches) {
	case 1:
		return matches[0], nil
	case 0:
		for _, err := range broken {
			if strings.Contains(err.Error(), ref) {
				return nil, err
			}
		}
		if len(specs) == 0 {
			return nil, fmt.Errorf("scenario %q not found: no scenarios under %s", ref, root)
		}
		if suggestions := suggestScenarios(ref, specs, 5); len(suggestions) > 0 {
			return nil, fmt.Errorf("scenario %q not found; did you mean:\n  %s\nrun 'sev list' to see all scenarios", ref, strings.Join(suggestions, "\n  "))
		}
		return nil, fmt.Errorf("scenario %q not found; run 'sev list' to see all scenarios", ref)
	default:
		ids := make([]string, len(matches))
		for i, s := range matches {
			ids[i] = s.ID
		}
		return nil, fmt.Errorf("scenario %q is ambiguous: %s", ref, strings.Join(ids, ", "))
	}
}

func requireFile(dir, name string) error {
	info, err := os.Stat(filepath.Join(dir, name))
	switch {
	case err != nil:
		return fmt.Errorf("%s is missing", name)
	case !info.Mode().IsRegular():
		return fmt.Errorf("%s is not a regular file", name)
	case info.Size() == 0:
		return fmt.Errorf("%s is empty", name)
	}
	return nil
}

func lastElements(path string, n int) string {
	parts := strings.Split(filepath.ToSlash(filepath.Clean(path)), "/")
	if len(parts) < n {
		return filepath.ToSlash(path)
	}
	return strings.Join(parts[len(parts)-n:], "/")
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

type scenarioCandidate struct {
	id    string
	tier  int
	score int
}

// suggestScenarios returns up to limit scenario IDs closest to ref using
// case-insensitive substring, token overlap, and Levenshtein distance.
func suggestScenarios(ref string, specs []*Spec, limit int) []string {
	q := strings.ToLower(strings.TrimSpace(ref))
	if q == "" || limit <= 0 {
		return nil
	}
	qTokens := splitTokens(q)
	maxDist := len([]rune(q))/3 + 1
	if maxDist < 2 {
		maxDist = 2
	}

	var cands []scenarioCandidate
	for _, s := range specs {
		id := strings.ToLower(s.ID)
		name := strings.ToLower(s.Name())
		topicName := strings.ToLower(s.Topic + "/" + s.Name())

		dist := min(levenshtein(q, name), levenshtein(q, topicName), levenshtein(q, id))
		if strings.Contains(name, q) || strings.Contains(id, q) {
			cands = append(cands, scenarioCandidate{id: s.ID, tier: 0, score: dist})
			continue
		}
		if overlap := tokenOverlap(qTokens, splitTokens(id)); overlap > 0 {
			cands = append(cands, scenarioCandidate{id: s.ID, tier: 1, score: (len(qTokens)-overlap)*100 + dist})
			continue
		}
		if dist <= maxDist {
			cands = append(cands, scenarioCandidate{id: s.ID, tier: 2, score: dist})
		}
	}

	sort.Slice(cands, func(i, j int) bool {
		if cands[i].tier != cands[j].tier {
			return cands[i].tier < cands[j].tier
		}
		if cands[i].score != cands[j].score {
			return cands[i].score < cands[j].score
		}
		return cands[i].id < cands[j].id
	})
	if len(cands) > limit {
		cands = cands[:limit]
	}
	out := make([]string, len(cands))
	for i, c := range cands {
		out[i] = c.id
	}
	return out
}

func splitTokens(s string) []string {
	return strings.FieldsFunc(s, func(r rune) bool {
		return r == '/' || r == '-' || r == '_' || r == ' '
	})
}

func tokenOverlap(queryTokens, targetTokens []string) int {
	hits := 0
	for _, qt := range queryTokens {
		for _, tt := range targetTokens {
			if qt == tt || (len(qt) >= 3 && strings.Contains(tt, qt)) {
				hits++
				break
			}
		}
	}
	return hits
}

func levenshtein(a, b string) int {
	ra, rb := []rune(a), []rune(b)
	if len(ra) == 0 {
		return len(rb)
	}
	if len(rb) == 0 {
		return len(ra)
	}
	prev := make([]int, len(rb)+1)
	curr := make([]int, len(rb)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(ra); i++ {
		curr[0] = i
		for j := 1; j <= len(rb); j++ {
			cost := 1
			if ra[i-1] == rb[j-1] {
				cost = 0
			}
			curr[j] = min(prev[j]+1, curr[j-1]+1, prev[j-1]+cost)
		}
		prev, curr = curr, prev
	}
	return prev[len(rb)]
}
