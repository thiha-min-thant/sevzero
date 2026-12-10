package offlinechecks

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const Nonce = "n0nce"

var (
	Here string
	Repo string
)

func init() {
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		panic("offlinechecks: could not determine harness path")
	}
	abs, err := filepath.EvalSymlinks(filepath.Dir(file))
	if err != nil {
		abs = filepath.Dir(file)
	}
	Here = abs
	Repo = filepath.Clean(filepath.Join(Here, "..", ".."))
}

func TestMain(m *testing.M) {
	jp := filepath.Join(Here, "jp", "jp")
	info, err := os.Stat(jp)
	if err != nil || info.IsDir() || info.Mode()&0o111 == 0 {
		cmd := exec.Command(filepath.Join(Here, "build-jp.sh"))
		cmd.Stdout = os.Stderr
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "offlinechecks: failed to build jp/jp: %v\n", err)
			os.Exit(2)
		}
	}
	os.Exit(m.Run())
}

// Obj represents a single Kubernetes fixture object serialized as JSON.
type Obj map[string]any

// Objs maps "ns/kind/name" to a fixture object. Cluster-scoped objects use "_" for ns.
type Objs map[string]Obj

// Logs maps "ns/target" to log text written under state/<ns>/_logs/<target_with_underscores>.log.
type Logs map[string]string

// MetaOpts configures object metadata produced by Meta.
type MetaOpts struct {
	NS          string
	NoNonce     bool
	Generation  *int
	Labels      map[string]string
	Annotations map[string]string
	UID         string
}

// MetaOpt modifies MetaOpts.
type MetaOpt func(*MetaOpts)

func WithNS(ns string) MetaOpt {
	return func(o *MetaOpts) { o.NS = ns }
}

func WithoutNonce() MetaOpt {
	return func(o *MetaOpts) { o.NoNonce = true }
}

func WithGen(g int) MetaOpt {
	return func(o *MetaOpts) { o.Generation = &g }
}

func WithLabels(labels map[string]string) MetaOpt {
	return func(o *MetaOpts) { o.Labels = labels }
}

func WithAnnotations(annotations map[string]string) MetaOpt {
	return func(o *MetaOpts) { o.Annotations = annotations }
}

func WithUID(uid string) MetaOpt {
	return func(o *MetaOpts) { o.UID = uid }
}

// Meta builds a Kubernetes metadata map matching lib.py's meta() helper.
func Meta(name string, opts ...MetaOpt) Obj {
	var cfg MetaOpts
	for _, opt := range opts {
		opt(&cfg)
	}
	m := Obj{"name": name}
	if cfg.NS != "" {
		m["namespace"] = cfg.NS
	}
	ann := make(map[string]string, len(cfg.Annotations)+1)
	maps.Copy(ann, cfg.Annotations)
	if !cfg.NoNonce {
		ann["ledger.internal/instance"] = Nonce
	}
	if len(ann) > 0 {
		m["annotations"] = ann
	}
	if cfg.Generation != nil {
		m["generation"] = *cfg.Generation
	}
	if len(cfg.Labels) > 0 {
		m["labels"] = maps.Clone(cfg.Labels)
	}
	if cfg.UID != "" {
		m["uid"] = cfg.UID
	}
	return m
}

// CaseOpts configures optional parameters for RunCase.
type CaseOpts struct {
	Table   string
	Script  string
	NotText []string
	Env     map[string]string
}

// CaseOpt modifies CaseOpts.
type CaseOpt func(*CaseOpts)

func WithTable(table string) CaseOpt {
	return func(o *CaseOpts) { o.Table = table }
}

func WithScript(script string) CaseOpt {
	return func(o *CaseOpts) { o.Script = script }
}

func WithNotText(notText ...string) CaseOpt {
	return func(o *CaseOpts) { o.NotText = append(o.NotText, notText...) }
}

func WithEnv(env map[string]string) CaseOpt {
	return func(o *CaseOpts) {
		if o.Env == nil {
			o.Env = make(map[string]string, len(env))
		}
		maps.Copy(o.Env, env)
	}
}

// RunCase runs a scenario's check script against an isolated temp fixture state and asserts the result.
func RunCase(t *testing.T, scenario, name string, wantRC int, wantText []string, objs Objs, logs Logs, opts ...CaseOpt) string {
	t.Helper()

	var cfg CaseOpts
	for _, opt := range opts {
		opt(&cfg)
	}
	if cfg.Script == "" {
		cfg.Script = "check.sh"
	}

	workDir := t.TempDir()
	stateDir := filepath.Join(workDir, "state")
	if err := writeState(stateDir, objs, logs); err != nil {
		t.Fatalf("%s (%s): write state: %v", scenario, name, err)
	}

	tablePath := filepath.Join(workDir, "table.txt")
	if err := os.WriteFile(tablePath, []byte(cfg.Table), 0o600); err != nil {
		t.Fatalf("%s (%s): write table: %v", scenario, name, err)
	}

	envMap := environMap()
	envMap["PATH"] = filepath.Join(Here, "bin") + string(os.PathListSeparator) + envMap["PATH"]
	envMap["KUBECONFIG"] = "/dev/null"
	envMap["SEV_NONCE"] = Nonce
	envMap["FAKE_STATE"] = stateDir
	envMap["STUB_TABLE"] = tablePath
	envMap["SEV_SCENARIO_DIR"] = filepath.Join(Repo, "scenarios", scenario)
	maps.Copy(envMap, cfg.Env)

	envList := make([]string, 0, len(envMap))
	for k, v := range envMap {
		envList = append(envList, k+"="+v)
	}

	scriptPath := filepath.Join(Repo, "scenarios", scenario, cfg.Script)
	cmd := exec.Command("bash", scriptPath)
	cmd.Env = envList
	outBytes, err := cmd.CombinedOutput()
	out := string(outBytes)

	rc := 0
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			rc = exitErr.ExitCode()
		} else {
			t.Fatalf("%s (%s): exec bash %s: %v", scenario, name, scriptPath, err)
		}
	}

	var problems []string
	if rc != wantRC {
		problems = append(problems, fmt.Sprintf("exit code %d, want %d", rc, wantRC))
	}
	for _, want := range wantText {
		if !strings.Contains(out, want) {
			problems = append(problems, fmt.Sprintf("missing expected text %q", want))
		}
	}
	for _, forbid := range cfg.NotText {
		if strings.Contains(out, forbid) {
			problems = append(problems, fmt.Sprintf("unexpected forbidden text %q", forbid))
		}
	}
	if strings.Contains(out, "fake kubectl: unexpected") || strings.Contains(out, "stub kubectl: unexpected") {
		problems = append(problems, "unexpected kubectl stub call")
	}

	if len(problems) > 0 {
		t.Errorf("%s: %s: %s\noutput:\n%s", scenario, name, strings.Join(problems, "; "), out)
	}
	return out
}

func writeState(stateDir string, objs Objs, logs Logs) error {
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		return err
	}
	for key, obj := range objs {
		if obj == nil {
			continue
		}
		parts := strings.SplitN(key, "/", 3)
		if len(parts) != 3 {
			return fmt.Errorf("invalid object key %q (want ns/kind/name)", key)
		}
		dir := filepath.Join(stateDir, parts[0], parts[1])
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
		data, err := json.Marshal(obj)
		if err != nil {
			return fmt.Errorf("marshal %s: %w", key, err)
		}
		if err := os.WriteFile(filepath.Join(dir, parts[2]+".json"), data, 0o600); err != nil {
			return err
		}
	}
	for key, text := range logs {
		parts := strings.SplitN(key, "/", 2)
		if len(parts) != 2 {
			return fmt.Errorf("invalid log key %q (want ns/target)", key)
		}
		dir := filepath.Join(stateDir, parts[0], "_logs")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
		fname := strings.ReplaceAll(parts[1], "/", "_") + ".log"
		if err := os.WriteFile(filepath.Join(dir, fname), []byte(text), 0o600); err != nil {
			return err
		}
	}
	return nil
}

func environMap() map[string]string {
	env := os.Environ()
	m := make(map[string]string, len(env))
	for _, kv := range env {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			m[k] = v
		}
	}
	return m
}

// Changed returns a deep copy of objs with edits applied.
// Each edit value may be nil (delete key), an Obj or map[string]any (replace key),
// or func(Obj) (mutate existing object in place).
func Changed(objs Objs, edits map[string]any) Objs {
	raw, err := json.Marshal(objs)
	if err != nil {
		panic(fmt.Sprintf("offlinechecks.Changed: marshal: %v", err))
	}
	var out Objs
	if err := json.Unmarshal(raw, &out); err != nil {
		panic(fmt.Sprintf("offlinechecks.Changed: unmarshal: %v", err))
	}
	if out == nil {
		out = make(Objs)
	}
	for k, v := range edits {
		switch val := v.(type) {
		case nil:
			delete(out, k)
		case Obj:
			out[k] = deepCopyObj(val)
		case map[string]any:
			out[k] = deepCopyObj(Obj(val))
		case func(Obj):
			target, ok := out[k]
			if !ok {
				panic(fmt.Sprintf("offlinechecks.Changed: key %q not found for mutator", k))
			}
			val(target)
		default:
			panic(fmt.Sprintf("offlinechecks.Changed: unsupported edit type %T for key %q", v, k))
		}
	}
	return out
}

func deepCopyObj(o Obj) Obj {
	if o == nil {
		return nil
	}
	raw, err := json.Marshal(o)
	if err != nil {
		panic(fmt.Sprintf("offlinechecks.deepCopyObj: marshal: %v", err))
	}
	var cp Obj
	if err := json.Unmarshal(raw, &cp); err != nil {
		panic(fmt.Sprintf("offlinechecks.deepCopyObj: unmarshal: %v", err))
	}
	return cp
}

// WithLogs returns a shallow copy of base with overrides applied.
func WithLogs(base Logs, overrides Logs) Logs {
	out := make(Logs, len(base)+len(overrides))
	maps.Copy(out, base)
	maps.Copy(out, overrides)
	return out
}

// MergeObj returns a shallow copy of base with extra keys overlaid.
func MergeObj(base Obj, extra Obj) Obj {
	out := make(Obj, len(base)+len(extra))
	maps.Copy(out, base)
	maps.Copy(out, extra)
	return out
}

// SHA256Hex returns the lowercase hex-encoded SHA-256 digest of s.
func SHA256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}
