// Package grader evaluates declarative scenario checks (checks.yaml) in Go
// across any sevzero runtime (docker, kind, vm).
//
// Each check runs a read-only probe inside the scenario environment via the
// Executor interface and evaluates assertions natively in Go, producing one
// actionable "FAIL: ..." line per failed check.
package grader

import (
	"context"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v3"
)

// Check kinds supported in checks.yaml.
const (
	KindCommand  = "command"
	KindJSONPath = "json_path"
	KindFile     = "file"
	KindHTTP     = "http"
)

// Executor runs a read-only shell probe inside a scenario environment.
// internal/runtime wires this to Runtime.Exec so the same grader works across
// docker, kind, and vm runtimes.
type Executor interface {
	Exec(ctx context.Context, script []byte, env []string) (exitCode int, stdout, stderr string, err error)
}

// Suite is the top-level structure of a scenario's checks.yaml.
type Suite struct {
	Version int     `yaml:"version"`
	Checks  []Check `yaml:"checks"`
}

// Check defines a single declarative grading assertion.
type Check struct {
	Name    string `yaml:"name"`
	Kind    string `yaml:"kind"`
	Step    int    `yaml:"step,omitempty"` // optional 1-based guided step number
	Message string `yaml:"message"`        // actionable FAIL message

	// Command / JSONPath fields.
	Command  string `yaml:"command,omitempty"`
	ExitCode *int   `yaml:"exit_code,omitempty"`

	// JSONPath assertion fields.
	Path      string   `yaml:"path,omitempty"`
	Equals    *string  `yaml:"equals,omitempty"`
	NotEquals *string  `yaml:"not_equals,omitempty"`
	NotEmpty  bool     `yaml:"not_empty,omitempty"`
	Empty     bool     `yaml:"empty,omitempty"`
	GTE       *float64 `yaml:"gte,omitempty"`
	LTE       *float64 `yaml:"lte,omitempty"`
	GT        *float64 `yaml:"gt,omitempty"`
	LT        *float64 `yaml:"lt,omitempty"`

	// Shared string-matching assertions (command stdout, json_path string, file content, http body).
	Contains    string `yaml:"contains,omitempty"`
	NotContains string `yaml:"not_contains,omitempty"`
	Regex       string `yaml:"regex,omitempty"`

	// File check fields.
	FilePath  string `yaml:"file_path,omitempty"`
	Exists    *bool  `yaml:"exists,omitempty"`
	NotExists bool   `yaml:"not_exists,omitempty"`

	// HTTP check fields.
	URL        string `yaml:"url,omitempty"`
	StatusCode int    `yaml:"status_code,omitempty"`
	TimeoutSec int    `yaml:"timeout_seconds,omitempty"`
}

// Result is the outcome of running a Suite.
type Result struct {
	Passed   bool
	Failures []string
	Output   string
}

// Load reads, parses, and validates a checks.yaml file.
func Load(path string) (*Suite, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	return Parse(data)
}

// Parse decodes and validates YAML bytes into a Suite.
func Parse(data []byte) (*Suite, error) {
	var s Suite
	if err := yaml.Unmarshal(data, &s); err != nil {
		return nil, fmt.Errorf("parse checks.yaml: %w", err)
	}
	if err := s.Validate(); err != nil {
		return nil, err
	}
	return &s, nil
}

// Validate verifies that all checks in the suite are well-formed.
func (s *Suite) Validate() error {
	if s.Version != 0 && s.Version != 1 {
		return fmt.Errorf("unsupported checks.yaml version %d (expected 1)", s.Version)
	}
	if len(s.Checks) == 0 {
		return fmt.Errorf("checks.yaml must define at least one check")
	}
	for i, c := range s.Checks {
		prefix := fmt.Sprintf("check[%d]", i)
		if c.Name != "" {
			prefix = fmt.Sprintf("check %q", c.Name)
		}
		if strings.TrimSpace(c.Name) == "" {
			return fmt.Errorf("%s: name is required", prefix)
		}
		if strings.TrimSpace(c.Message) == "" {
			return fmt.Errorf("%s: message is required", prefix)
		}
		if c.Step < 0 {
			return fmt.Errorf("%s: step must be >= 0", prefix)
		}
		if c.Regex != "" {
			if _, err := regexp.Compile(c.Regex); err != nil {
				return fmt.Errorf("%s: invalid regex %q: %w", prefix, c.Regex, err)
			}
		}
		switch c.Kind {
		case KindCommand:
			if strings.TrimSpace(c.Command) == "" {
				return fmt.Errorf("%s: command is required for kind %q", prefix, c.Kind)
			}
		case KindJSONPath:
			if strings.TrimSpace(c.Command) == "" {
				return fmt.Errorf("%s: command is required for kind %q", prefix, c.Kind)
			}
			if _, err := parsePath(c.Path); err != nil {
				return fmt.Errorf("%s: invalid path: %w", prefix, err)
			}
		case KindFile:
			if strings.TrimSpace(c.FilePath) == "" {
				return fmt.Errorf("%s: file_path is required for kind %q", prefix, c.Kind)
			}
		case KindHTTP:
			if strings.TrimSpace(c.URL) == "" {
				return fmt.Errorf("%s: url is required for kind %q", prefix, c.Kind)
			}
		default:
			return fmt.Errorf("%s: unsupported kind %q (expected command, json_path, file, or http)", prefix, c.Kind)
		}
	}
	return nil
}

// Run evaluates every check in the suite using exec and env (KEY=VALUE pairs).
// It returns a non-nil error only when the underlying executor itself fails.
func (s *Suite) Run(ctx context.Context, exec Executor, env []string) (Result, error) {
	envMap := envToMap(env)
	var (
		lines    []string
		failures []string
	)
	for _, c := range s.Checks {
		passed, detail, err := evalCheck(ctx, exec, env, envMap, c)
		if err != nil {
			return Result{}, fmt.Errorf("check %q: %w", c.Name, err)
		}
		if c.Step > 0 {
			if passed {
				lines = append(lines, fmt.Sprintf("STEP %d: PASS", c.Step))
			} else {
				lines = append(lines, fmt.Sprintf("STEP %d: FAIL", c.Step))
			}
		}
		if !passed {
			msg := expandVars(c.Message, envMap)
			if detail != "" {
				msg = fmt.Sprintf("%s (%s)", msg, detail)
			}
			failLine := "FAIL: " + msg
			failures = append(failures, failLine)
			lines = append(lines, failLine)
		}
	}
	return Result{
		Passed:   len(failures) == 0,
		Failures: failures,
		Output:   strings.Join(lines, "\n"),
	}, nil
}

func evalCheck(ctx context.Context, exec Executor, env []string, envMap map[string]string, c Check) (bool, string, error) {
	switch c.Kind {
	case KindCommand:
		return evalCommand(ctx, exec, env, envMap, c)
	case KindJSONPath:
		return evalJSONPath(ctx, exec, env, envMap, c)
	case KindFile:
		return evalFile(ctx, exec, env, envMap, c)
	case KindHTTP:
		return evalHTTP(ctx, exec, env, envMap, c)
	default:
		return false, "", fmt.Errorf("unsupported kind %q", c.Kind)
	}
}

func evalCommand(ctx context.Context, exec Executor, env []string, envMap map[string]string, c Check) (bool, string, error) {
	code, stdout, _, err := exec.Exec(ctx, []byte(c.Command+"\n"), env)
	if err != nil {
		return false, "", err
	}
	wantCode := 0
	if c.ExitCode != nil {
		wantCode = *c.ExitCode
	}
	if code != wantCode {
		return false, fmt.Sprintf("exit code %d, want %d", code, wantCode), nil
	}
	return matchStringAssertions(strings.TrimSpace(stdout), c, envMap), "", nil
}

func evalJSONPath(ctx context.Context, exec Executor, env []string, envMap map[string]string, c Check) (bool, string, error) {
	code, stdout, _, err := exec.Exec(ctx, []byte(c.Command+"\n"), env)
	if err != nil {
		return false, "", err
	}
	if code != 0 {
		return false, fmt.Sprintf("probe exited %d", code), nil
	}
	val, found, err := queryJSON([]byte(stdout), c.Path)
	if err != nil {
		return false, err.Error(), nil
	}
	if !found {
		if c.Empty {
			return true, "", nil
		}
		return false, fmt.Sprintf("path %s not found", c.Path), nil
	}

	strVal := stringifyJSONValue(val)
	if c.NotEmpty && strings.TrimSpace(strVal) == "" {
		return false, fmt.Sprintf("path %s is empty", c.Path), nil
	}
	if c.Empty && strings.TrimSpace(strVal) != "" {
		return false, fmt.Sprintf("path %s = %q, want empty", c.Path, strVal), nil
	}
	if !matchStringAssertions(strVal, c, envMap) {
		return false, fmt.Sprintf("path %s = %q", c.Path, strVal), nil
	}
	if c.GTE != nil || c.LTE != nil || c.GT != nil || c.LT != nil {
		num, ok := asFloat64(val)
		if !ok {
			return false, fmt.Sprintf("path %s = %q is not numeric", c.Path, strVal), nil
		}
		if c.GTE != nil && num < *c.GTE {
			return false, fmt.Sprintf("path %s = %v < %v", c.Path, num, *c.GTE), nil
		}
		if c.LTE != nil && num > *c.LTE {
			return false, fmt.Sprintf("path %s = %v > %v", c.Path, num, *c.LTE), nil
		}
		if c.GT != nil && num <= *c.GT {
			return false, fmt.Sprintf("path %s = %v <= %v", c.Path, num, *c.GT), nil
		}
		if c.LT != nil && num >= *c.LT {
			return false, fmt.Sprintf("path %s = %v >= %v", c.Path, num, *c.LT), nil
		}
	}
	return true, "", nil
}

func evalFile(ctx context.Context, exec Executor, env []string, envMap map[string]string, c Check) (bool, string, error) {
	filePath := expandVars(c.FilePath, envMap)
	quoted := shellQuote(filePath)
	script := fmt.Sprintf("if [ -e %s ]; then cat %s; else exit 44; fi\n", quoted, quoted)
	code, stdout, _, err := exec.Exec(ctx, []byte(script), env)
	if err != nil {
		return false, "", err
	}
	exists := code != 44
	if c.NotExists {
		if exists {
			return false, fmt.Sprintf("%s still exists", filePath), nil
		}
		return true, "", nil
	}
	if c.Exists != nil && !*c.Exists {
		if exists {
			return false, fmt.Sprintf("%s still exists", filePath), nil
		}
		return true, "", nil
	}
	if !exists {
		return false, fmt.Sprintf("%s does not exist", filePath), nil
	}
	if code != 0 {
		return false, fmt.Sprintf("could not read %s (exit %d)", filePath, code), nil
	}
	if !matchStringAssertions(stdout, c, envMap) {
		return false, "", nil
	}
	return true, "", nil
}

func evalHTTP(ctx context.Context, exec Executor, env []string, envMap map[string]string, c Check) (bool, string, error) {
	url := expandVars(c.URL, envMap)
	timeout := c.TimeoutSec
	if timeout <= 0 {
		timeout = 5
	}
	script := fmt.Sprintf("curl -sS --max-time %d -w '\\n%%{http_code}' %s\n", timeout, shellQuote(url))
	code, stdout, _, err := exec.Exec(ctx, []byte(script), env)
	if err != nil {
		return false, "", err
	}
	if code != 0 {
		return false, fmt.Sprintf("curl exited %d", code), nil
	}
	trimmed := strings.TrimRight(stdout, "\r\n")
	idx := strings.LastIndexByte(trimmed, '\n')
	var body, statusStr string
	if idx < 0 {
		statusStr = strings.TrimSpace(trimmed)
	} else {
		body = trimmed[:idx]
		statusStr = strings.TrimSpace(trimmed[idx+1:])
	}
	statusCode, err := strconv.Atoi(statusStr)
	if err != nil {
		return false, fmt.Sprintf("invalid HTTP status %q", statusStr), nil
	}
	wantStatus := c.StatusCode
	if wantStatus == 0 {
		wantStatus = 200
	}
	if statusCode != wantStatus {
		return false, fmt.Sprintf("HTTP %d, want %d", statusCode, wantStatus), nil
	}
	if !matchStringAssertions(body, c, envMap) {
		return false, "", nil
	}
	return true, "", nil
}

func matchStringAssertions(got string, c Check, envMap map[string]string) bool {
	if c.Equals != nil && got != expandVars(*c.Equals, envMap) {
		return false
	}
	if c.NotEquals != nil && got == expandVars(*c.NotEquals, envMap) {
		return false
	}
	if c.Contains != "" && !strings.Contains(got, expandVars(c.Contains, envMap)) {
		return false
	}
	if c.NotContains != "" && strings.Contains(got, expandVars(c.NotContains, envMap)) {
		return false
	}
	if c.Regex != "" {
		re, err := regexp.Compile(expandVars(c.Regex, envMap))
		if err != nil || !re.MatchString(got) {
			return false
		}
	}
	return true
}

func envToMap(env []string) map[string]string {
	m := make(map[string]string, len(env))
	for _, kv := range env {
		if k, v, ok := strings.Cut(kv, "="); ok {
			m[k] = v
		}
	}
	return m
}

func expandVars(s string, env map[string]string) string {
	return os.Expand(s, func(key string) string {
		if v, ok := env[key]; ok {
			return v
		}
		return "${" + key + "}"
	})
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\"'\"'") + "'"
}
