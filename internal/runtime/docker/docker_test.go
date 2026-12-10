package docker

import (
	"archive/tar"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func writeFiles(t *testing.T, dir string, files map[string]string) {
	t.Helper()
	for name, content := range files {
		path := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		mode := os.FileMode(0o644)
		if strings.HasSuffix(name, ".sh") {
			mode = 0o755
		}
		if err := os.WriteFile(path, []byte(content), mode); err != nil {
			t.Fatal(err)
		}
	}
}

func tarEntries(t *testing.T, archive []byte) map[string]*tar.Header {
	t.Helper()
	out := map[string]*tar.Header{}
	tr := tar.NewReader(bytes.NewReader(archive))
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return out
		}
		if err != nil {
			t.Fatal(err)
		}
		out[hdr.Name] = hdr
	}
}

func TestBuildContextExcludesSolutionAndDotfiles(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{
		"Dockerfile":         "FROM scratch\n",
		"scenario.yaml":      "id: x\n",
		"setup.sh":           "#!/bin/bash\n",
		"check.sh":           "#!/bin/bash\n",
		"solution.sh":        "#!/bin/bash\necho secret\n",
		".git/HEAD":          "ref: refs/heads/main\n",
		".env":               "SECRET=1\n",
		"nested/data.txt":    "data\n",
		"nested/solution.sh": "nested secret\n",
	})

	archive, hash, err := BuildContext(dir)
	if err != nil {
		t.Fatal(err)
	}
	entries := tarEntries(t, archive)
	for _, want := range []string{"Dockerfile", "scenario.yaml", "setup.sh", "check.sh", "nested/", "nested/data.txt"} {
		if _, ok := entries[want]; !ok {
			t.Errorf("build context is missing %s (has %v)", want, keys(entries))
		}
	}
	for _, banned := range []string{"solution.sh", "nested/solution.sh", ".git/", ".git/HEAD", ".env"} {
		if _, ok := entries[banned]; ok {
			t.Errorf("build context contains %s", banned)
		}
	}
	if bytes.Contains(archive, []byte("secret")) {
		t.Error("solution content leaked into the archive bytes")
	}
	if hdr := entries["setup.sh"]; hdr != nil && hdr.Mode&0o111 == 0 {
		t.Errorf("setup.sh lost its executable bit: %o", hdr.Mode)
	}

	_, again, err := BuildContext(dir)
	if err != nil || again != hash {
		t.Errorf("hash not deterministic: %s vs %s (%v)", hash, again, err)
	}
	future := time.Now().Add(48 * time.Hour)
	if err := os.Chtimes(filepath.Join(dir, "Dockerfile"), future, future); err != nil {
		t.Fatal(err)
	}
	_, afterTouch, _ := BuildContext(dir)
	if afterTouch != hash {
		t.Error("hash changed when only mtime changed")
	}
	writeFiles(t, dir, map[string]string{"setup.sh": "#!/bin/bash\necho changed\n"})
	_, afterEdit, _ := BuildContext(dir)
	if afterEdit == hash {
		t.Error("hash did not change when content changed")
	}
	if _, _, err := BuildContext(filepath.Join(dir, "does-not-exist")); err == nil {
		t.Error("BuildContext of a missing directory succeeded")
	}
}

func keys(m map[string]*tar.Header) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}

func TestImageTag(t *testing.T) {
	spec := &scenario.Spec{ID: "linux/process/runaway-logger"}
	got := ImageTag(spec, "abcdef0123456789abcdef")
	if got != "sevzero/linux-process-runaway-logger:abcdef012345" {
		t.Errorf("ImageTag = %q", got)
	}
	if got := ImageTag(spec, "short"); got != "sevzero/linux-process-runaway-logger:short" {
		t.Errorf("ImageTag(short) = %q", got)
	}
}

func TestResolveHost(t *testing.T) {
	env := func(vars map[string]string) func(string) string {
		return func(k string) string { return vars[k] }
	}
	run := func(out string, err error) func(context.Context, string, ...string) ([]byte, error) {
		return func(ctx context.Context, name string, args ...string) ([]byte, error) {
			if _, ok := ctx.Deadline(); !ok {
				t.Errorf("host probe context has no deadline")
			}
			if name != "docker" || args[0] != "context" {
				t.Errorf("unexpected command %s %v", name, args)
			}
			return []byte(out), err
		}
	}
	ctx := context.Background()
	if got := resolveHost(ctx, env(map[string]string{"DOCKER_HOST": "tcp://1.2.3.4:2375"}), run("unix:///other", nil)); got != "tcp://1.2.3.4:2375" {
		t.Errorf("DOCKER_HOST ignored: %q", got)
	}
	if got := resolveHost(ctx, env(nil), run("unix:///Users/me/.colima/default/docker.sock\n", nil)); got != "unix:///Users/me/.colima/default/docker.sock" {
		t.Errorf("context host = %q", got)
	}
	if got := resolveHost(ctx, env(nil), run("", errors.New("no docker"))); got != "" {
		t.Errorf("failed lookup should fall back to default, got %q", got)
	}
	if got := resolveHost(ctx, env(nil), run("<no value>", nil)); got != "" {
		t.Errorf("garbage should fall back to default, got %q", got)
	}
}

func TestExecCommand(t *testing.T) {
	tests := []struct {
		d    time.Duration
		want string
	}{
		{2 * time.Minute, "timeout 120 bash -s"},
		{0, "timeout 1 bash -s"},
		{1500 * time.Millisecond, "timeout 2 bash -s"},
	}
	for _, tc := range tests {
		if got := strings.Join(execCommand(tc.d), " "); got != tc.want {
			t.Errorf("execCommand(%s) = %q, want %q", tc.d, got, tc.want)
		}
	}
}

func TestTailBuffer(t *testing.T) {
	var tb tailBuffer
	for i := 0; i < 100; i++ {
		fmt.Fprintf(&tb, "line %03d %s\n", i, strings.Repeat("x", 100))
	}
	s := tb.String()
	if len(s) > 4096 {
		t.Errorf("tail kept %d bytes", len(s))
	}
	if !strings.Contains(s, "line 099") || strings.Contains(s, "line 000") {
		t.Errorf("tail does not hold the latest output: %q", s[:60])
	}
}

func TestTailBufferConcurrent(t *testing.T) {
	var tb tailBuffer
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			payload := fmt.Sprintf("goroutine-%d %s\n", id, strings.Repeat("a", 64))
			for i := 0; i < 100; i++ {
				if _, err := tb.Write([]byte(payload)); err != nil {
					t.Errorf("Write error: %v", err)
				}
				if i%25 == 0 {
					_ = tb.String()
				}
			}
		}(g)
	}
	wg.Wait()
	if got := len(tb.String()); got == 0 || got > 4096 {
		t.Errorf("concurrent tailBuffer length = %d, want (0, 4096]", got)
	}
}

type fakeNotFound struct{}

func (fakeNotFound) Error() string { return "gone" }
func (fakeNotFound) NotFound()     {}

func TestIsNotFound(t *testing.T) {
	if !isNotFound(fakeNotFound{}) || !isNotFound(fmt.Errorf("wrap: %w", fakeNotFound{})) {
		t.Error("NotFound() interface not detected")
	}
	if !isNotFound(errors.New("Error response from daemon: No such container: abc")) {
		t.Error("daemon message not detected")
	}
	if isNotFound(errors.New("permission denied")) {
		t.Error("unrelated error treated as not found")
	}
}

func TestExecWithoutContainer(t *testing.T) {
	r := &Runtime{}
	sess := &session.Session{ID: "x"}
	if _, err := r.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{}); !errors.Is(err, runtime.ErrNotRunning) {
		t.Errorf("Exec without container = %v, want ErrNotRunning", err)
	}
	if err := r.Shell(context.Background(), sess, nil); !errors.Is(err, runtime.ErrNotRunning) {
		t.Errorf("Shell without container = %v, want ErrNotRunning", err)
	}
	if _, err := r.Inspect(context.Background(), sess); !errors.Is(err, runtime.ErrNotRunning) {
		t.Errorf("Inspect without container = %v, want ErrNotRunning", err)
	}
}

func TestBuildContextSymlink(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{
		"Dockerfile": "FROM scratch\n",
		"target.txt": "hello\n",
	})
	if err := os.Symlink("target.txt", filepath.Join(dir, "link.txt")); err != nil {
		t.Fatal(err)
	}
	archive, _, err := BuildContext(dir)
	if err != nil {
		t.Fatal(err)
	}
	entries := tarEntries(t, archive)
	hdr, ok := entries["link.txt"]
	if !ok {
		t.Fatalf("build context missing link.txt (has %v)", keys(entries))
	}
	if hdr.Typeflag != tar.TypeSymlink || hdr.Linkname != "target.txt" {
		t.Errorf("link.txt header = (type=%c, link=%q), want symlink -> target.txt", hdr.Typeflag, hdr.Linkname)
	}
}

func TestShortID(t *testing.T) {
	tests := []struct {
		in   string
		want string
	}{
		{"", ""},
		{"abc", "abc"},
		{"123456789012", "123456789012"},
		{"1234567890123456", "123456789012"},
	}
	for _, tc := range tests {
		if got := shortID(tc.in); got != tc.want {
			t.Errorf("shortID(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestLockedWriterConcurrent(t *testing.T) {
	var buf bytes.Buffer
	lw := &lockedWriter{w: &buf}
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			line := fmt.Sprintf("worker-%d\n", id)
			for i := 0; i < 50; i++ {
				n, err := lw.Write([]byte(line))
				if err != nil || n != len(line) {
					t.Errorf("Write = (%d, %v), want (%d, nil)", n, err, len(line))
				}
			}
		}(g)
	}
	wg.Wait()
	if got := strings.Count(buf.String(), "\n"); got != 8*50 {
		t.Errorf("wrote %d lines, want %d", got, 8*50)
	}
}

func TestTerminalNonTTY(t *testing.T) {
	// Non-*os.File reader.
	t1 := newTerminal(strings.NewReader("input"))
	if t1.isTTY {
		t.Fatal("strings.Reader reported as TTY")
	}
	if sz := t1.size(); sz.Height != 0 || sz.Width != 0 {
		t.Errorf("non-TTY size = %+v, want zero", sz)
	}
	restore, err := t1.makeRaw()
	if err != nil {
		t.Fatalf("non-TTY makeRaw: %v", err)
	}
	restore()
	stop := t1.onResize(func(h, w uint) {
		t.Errorf("onResize invoked for non-TTY (%d, %d)", h, w)
	})
	stop()

	// Regular *os.File (not a TTY).
	f, err := os.CreateTemp(t.TempDir(), "not-a-tty-*")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	t2 := newTerminal(f)
	if t2.isTTY {
		t.Fatal("regular file reported as TTY")
	}
	if sz := t2.size(); sz.Height != 0 || sz.Width != 0 {
		t.Errorf("file size = %+v, want zero", sz)
	}
}
