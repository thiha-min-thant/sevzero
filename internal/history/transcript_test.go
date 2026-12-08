package history

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestCleanTranscript(t *testing.T) {
	tests := []struct {
		name string
		in   string
		want string
	}{
		{
			name: "CSI colors and bracketed paste",
			in:   "\x1b[?2004h\x1b[1;32mroot@host\x1b[0m:\x1b[1;34m~\x1b[0m# ls -la\r\n\x1b[?2004ltotal 4\r\n",
			want: "root@host:~# ls -la\ntotal 4\n",
		},
		{
			name: "OSC window title with BEL and ST",
			in:   "\x1b]0;root@box: /etc\x07prompt$ \x1b]7;file://box/etc\x1b\\whoami\r\nroot\r\n",
			want: "prompt$ whoami\nroot\n",
		},
		{
			name: "DCS and charset sequences",
			in:   "\x1bP+q544e\x1b\\\x1b(Bhello\x1b= world\x1b>\n",
			want: "hello world\n",
		},
		{
			name: "carriage return redraws and progress bar",
			in:   "downloading 10%\rdownloading 50%\rdownloading 100%\r\ndone\r\n",
			want: "downloading 100%\ndone\n",
		},
		{
			name: "trailing carriage return kept clean",
			in:   "line one\r\nline two\r",
			want: "line one\nline two",
		},
		{
			name: "backspaces erase typed characters",
			in:   "prompt$ lss\b \b -l\nprompt$ ab\bc\n",
			want: "prompt$ ls -l\nprompt$ ac\n",
		},
		{
			name: "preserves tabs and utf8, strips control bytes",
			in:   "col1\tcol2\x00\x07\x7f ✓\n",
			want: "col1\tcol2 ✓\n",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := CleanTranscript(tc.in)
			if got != tc.want {
				t.Errorf("CleanTranscript(%q)\n got: %q\nwant: %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestTailLines(t *testing.T) {
	in := "one\ntwo\nthree\nfour\n"
	if got := TailLines(in, 2); got != "three\nfour\n" {
		t.Errorf("TailLines(2) = %q, want %q", got, "three\nfour\n")
	}
	if got := TailLines(in, 0); got != in {
		t.Errorf("TailLines(0) = %q, want unchanged", got)
	}
	if got := TailLines(in, 10); got != in {
		t.Errorf("TailLines(10) = %q, want unchanged", got)
	}
	if got := TailLines("a\nb\nc", 2); got != "b\nc" {
		t.Errorf("TailLines(no trailing nl) = %q, want %q", got, "b\nc")
	}
}

func TestResolveSessionAndLoadTranscript(t *testing.T) {
	store := session.NewStore(t.TempDir())

	if _, err := ResolveSession(store, ""); err == nil || !strings.Contains(err.Error(), "no sessions found") {
		t.Fatalf("empty store ResolveSession err = %v, want no sessions found", err)
	}

	s1, err := store.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	s1.StartedAt = time.Date(2026, 5, 1, 9, 0, 0, 0, time.UTC)
	if err := store.Stop(s1); err != nil {
		t.Fatal(err)
	}

	s2, err := store.Create("k8s/rbac/forbidden-settings", scenario.TrackK8s, 20*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	s2.StartedAt = time.Date(2026, 5, 1, 10, 0, 0, 0, time.UTC)
	if err := store.Save(s2); err != nil {
		t.Fatal(err)
	}

	// Default resolves latest (s2)
	got, err := ResolveSession(store, "")
	if err != nil || got.ID != s2.ID {
		t.Fatalf("ResolveSession(\"\") = %v, %v; want %s", got, err, s2.ID)
	}

	// Exact stopped session ID works
	got, err = ResolveSession(store, s1.ID)
	if err != nil || got.ID != s1.ID {
		t.Fatalf("ResolveSession(%q) = %v, %v; want %s", s1.ID, got, err, s1.ID)
	}

	// Short scenario name resolves stopped session
	got, err = ResolveSession(store, "runaway-logger")
	if err != nil || got.ID != s1.ID {
		t.Fatalf("ResolveSession(\"runaway-logger\") = %v, %v; want %s", got, err, s1.ID)
	}

	// Full scenario ID resolves
	got, err = ResolveSession(store, "k8s/rbac/forbidden-settings")
	if err != nil || got.ID != s2.ID {
		t.Fatalf("ResolveSession(full id) = %v, %v; want %s", got, err, s2.ID)
	}

	// Unknown ref returns friendly error
	if _, err := ResolveSession(store, "does-not-exist"); err == nil || !strings.Contains(err.Error(), "no session found") {
		t.Fatalf("ResolveSession(unknown) err = %v, want no session found", err)
	}

	// Missing transcript returns friendly error
	if _, err := LoadTranscript(s1, false, 0); err == nil || !strings.Contains(err.Error(), "no transcript found") {
		t.Fatalf("LoadTranscript(missing) err = %v, want no transcript found", err)
	}

	raw := "\x1b[31merr\x1b[0m\r\nline2\r\nline3\r\n"
	if err := os.WriteFile(s1.TranscriptPath(), []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}

	cleaned, err := LoadTranscript(s1, false, 0)
	if err != nil {
		t.Fatalf("LoadTranscript(clean) err = %v", err)
	}
	if cleaned != "err\nline2\nline3\n" {
		t.Errorf("cleaned = %q, want %q", cleaned, "err\nline2\nline3\n")
	}

	rawOut, err := LoadTranscript(s1, true, 0)
	if err != nil {
		t.Fatalf("LoadTranscript(raw) err = %v", err)
	}
	if rawOut != raw {
		t.Errorf("raw = %q, want %q", rawOut, raw)
	}

	tailed, err := LoadTranscript(s1, false, 2)
	if err != nil {
		t.Fatalf("LoadTranscript(tail) err = %v", err)
	}
	if tailed != "line2\nline3\n" {
		t.Errorf("tailed = %q, want %q", tailed, "line2\nline3\n")
	}
}
