package session

import (
	"fmt"
	"os"
	"strings"
	"time"
)

// Transcript appends shell output to the session's transcript file.
type Transcript struct {
	f *os.File
}

// OpenTranscript opens (or creates) the transcript at path and writes a
// header marking a new attachment.
func OpenTranscript(path string) (*Transcript, error) {
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open transcript: %w", err)
	}
	if _, err := fmt.Fprintf(f, "\n=== sev shell attached %s\n", time.Now().UTC().Format(time.RFC3339)); err != nil {
		f.Close()
		return nil, err
	}
	return &Transcript{f: f}, nil
}

// Write implements io.Writer.
func (t *Transcript) Write(p []byte) (int, error) { return t.f.Write(p) }

// Close flushes and closes the file.
func (t *Transcript) Close() error {
	_, _ = fmt.Fprintf(t.f, "\n=== sev shell detached %s\n", time.Now().UTC().Format(time.RFC3339))
	return t.f.Close()
}

// ScriptCommand wraps argv in script(1) so that a shell running on the host
// is recorded to transcript. goos selects the BSD (macOS) or util-linux
// argument form. ok is false on platforms whose script(1) is not supported;
// callers then run argv directly and warn that no transcript is kept.
func ScriptCommand(goos string, argv []string, transcript string) (cmd []string, ok bool) {
	if len(argv) == 0 {
		return nil, false
	}
	switch goos {
	case "darwin", "freebsd", "openbsd", "netbsd":
		// script [-aq] file command...
		return append([]string{"script", "-q", "-a", transcript}, argv...), true
	case "linux":
		// script [-aq] -c command file
		return []string{"script", "-q", "-a", "-c", shellJoin(argv), transcript}, true
	default:
		return nil, false
	}
}

// shellJoin quotes argv for sh -c.
func shellJoin(argv []string) string {
	parts := make([]string, len(argv))
	for i, a := range argv {
		parts[i] = "'" + strings.ReplaceAll(a, "'", `'"'"'`) + "'"
	}
	return strings.Join(parts, " ")
}
