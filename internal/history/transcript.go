package history

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/thiha-min-thant/sevzero/internal/session"
)

// ResolveSession picks a session (active or stopped) for review.
// An empty ref returns the newest session. A non-empty ref matches an exact
// session ID first, then the newest session whose full scenario ID or short
// scenario name equals ref.
func ResolveSession(store *session.Store, ref string) (*session.Session, error) {
	ref = strings.TrimSpace(ref)
	if ref != "" && !strings.ContainsAny(ref, `/\`) && ref != "." && ref != ".." {
		if s, err := store.Load(ref); err == nil {
			return s, nil
		}
	}
	all, err := store.List()
	if err != nil {
		return nil, err
	}
	if len(all) == 0 {
		return nil, errors.New("no sessions found; start a scenario with `sev start <scenario>` first")
	}
	if ref == "" {
		return all[0], nil
	}
	trimmed := strings.TrimSuffix(ref, "/")
	for _, s := range all {
		if s.ID == trimmed || s.ScenarioID == trimmed || strings.HasSuffix(s.ScenarioID, "/"+trimmed) {
			return s, nil
		}
	}
	return nil, fmt.Errorf("no session found matching %q (run `sev history` to see recent runs)", ref)
}

// LoadTranscript reads the transcript for sess. When raw is false, ANSI/VT
// escape sequences and script(1) carriage-return noise are stripped. When
// tail > 0, only the last tail lines are returned.
func LoadTranscript(sess *session.Session, raw bool, tail int) (string, error) {
	data, err := os.ReadFile(sess.TranscriptPath())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("no transcript found for session %s (%s); attach a shell with `sev shell` to record one", sess.ID, sess.ScenarioID)
		}
		return "", fmt.Errorf("read transcript for session %s: %w", sess.ID, err)
	}
	if len(data) == 0 {
		return "", fmt.Errorf("transcript for session %s (%s) is empty", sess.ID, sess.ScenarioID)
	}
	content := string(data)
	if !raw {
		content = CleanTranscript(content)
	}
	if tail > 0 {
		content = TailLines(content, tail)
	}
	return content, nil
}

// CleanTranscript strips ANSI/VT escape sequences (CSI, OSC, DCS/APC/PM/SOS,
// and short ESC sequences), normalizes CRLF, resolves carriage-return line
// redraws and backspaces, and drops remaining non-printable control bytes
// while preserving newlines and tabs.
func CleanTranscript(s string) string {
	stripped := stripEscapes(s)
	stripped = strings.ReplaceAll(stripped, "\r\n", "\n")

	lines := strings.Split(stripped, "\n")
	for i, line := range lines {
		lines[i] = cleanLine(line)
	}
	return strings.Join(lines, "\n")
}

// TailLines returns the last n lines of s. If n <= 0 or s has at most n lines,
// s is returned unchanged.
func TailLines(s string, n int) string {
	if n <= 0 {
		return s
	}
	trailingNL := strings.HasSuffix(s, "\n")
	trimmed := strings.TrimSuffix(s, "\n")
	lines := strings.Split(trimmed, "\n")
	if len(lines) <= n {
		return s
	}
	out := strings.Join(lines[len(lines)-n:], "\n")
	if trailingNL {
		out += "\n"
	}
	return out
}

// stripEscapes removes ANSI/VT escape sequences from s.
func stripEscapes(s string) string {
	var b strings.Builder
	b.Grow(len(s))

	for i := 0; i < len(s); {
		if s[i] != 0x1b { // ESC
			b.WriteByte(s[i])
			i++
			continue
		}
		if i+1 >= len(s) {
			break
		}
		next := s[i+1]
		switch next {
		case '[': // CSI: ESC [ params(0x30-0x3F)* intermediates(0x20-0x2F)* final(0x40-0x7E)
			i += 2
			for i < len(s) && s[i] >= 0x30 && s[i] <= 0x3f {
				i++
			}
			for i < len(s) && s[i] >= 0x20 && s[i] <= 0x2f {
				i++
			}
			if i < len(s) && s[i] >= 0x40 && s[i] <= 0x7e {
				i++
			}

		case ']': // OSC: ESC ] ... (BEL | ST)
			i += 2
			for i < len(s) {
				if s[i] == 0x07 { // BEL
					i++
					break
				}
				if s[i] == 0x1b && i+1 < len(s) && s[i+1] == '\\' { // ST
					i += 2
					break
				}
				i++
			}

		case 'P', 'X', '^', '_': // DCS, SOS, PM, APC: terminated by ST (ESC \)
			i += 2
			for i < len(s) {
				if s[i] == 0x1b && i+1 < len(s) && s[i+1] == '\\' {
					i += 2
					break
				}
				i++
			}

		default:
			// 2-byte or intermediate ESC sequence: ESC intermediates(0x20-0x2F)* final(0x30-0x7E)
			i++
			for i < len(s) && s[i] >= 0x20 && s[i] <= 0x2f {
				i++
			}
			if i < len(s) && s[i] >= 0x30 && s[i] <= 0x7e {
				i++
			}
		}
	}
	return b.String()
}

// cleanLine resolves standalone carriage returns (\r), backspaces (\b), and
// drops remaining non-printable control characters on a single line.
func cleanLine(line string) string {
	// For carriage-return redraws (e.g. progress bars or prompt redraws),
	// keep the last non-empty segment after \r.
	if strings.ContainsRune(line, '\r') {
		parts := strings.Split(line, "\r")
		picked := ""
		for _, p := range parts {
			if p != "" {
				picked = p
			}
		}
		line = picked
	}

	var buf []rune
	cursor := 0
	for i := 0; i < len(line); {
		r, size := utf8.DecodeRuneInString(line[i:])
		i += size
		switch {
		case r == '\b':
			if cursor > 0 {
				cursor--
			}
		case r == '\t':
			buf, cursor = writeRuneAt(buf, cursor, r)
		case r < 0x20 || r == 0x7f:
			// Drop remaining C0 controls and DEL.
		default:
			buf, cursor = writeRuneAt(buf, cursor, r)
		}
	}

	// If backspaces moved cursor left over trailing spaces (as in "\b \b"),
	// drop the erased trailing spaces past cursor.
	end := len(buf)
	for end > cursor && buf[end-1] == ' ' {
		end--
	}
	return string(buf[:end])
}

func writeRuneAt(buf []rune, cursor int, r rune) ([]rune, int) {
	if cursor < len(buf) {
		buf[cursor] = r
	} else {
		buf = append(buf, r)
	}
	return buf, cursor + 1
}
