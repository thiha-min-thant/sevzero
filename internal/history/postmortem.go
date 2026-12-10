package history

import (
	"fmt"
	"path"
	"sort"
	"strings"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/session"
)

// Outcome summarizes the check verdict of a reviewed session.
type Outcome string

const (
	OutcomePassed     Outcome = "PASSED"
	OutcomeFailed     Outcome = "FAILED"
	OutcomeInProgress Outcome = "IN PROGRESS"
)

// CommandCount records how often a diagnostic or fix command appeared in a
// session transcript.
type CommandCount struct {
	Name  string
	Count int
}

// PostMortem summarizes a reviewed session for `sev review`.
type PostMortem struct {
	SessionID    string
	ScenarioID   string
	Outcome      Outcome
	State        session.State
	StartedAt    time.Time
	Elapsed      time.Duration
	TimeLimit    time.Duration
	HintsUsed    int
	CommandCount int
	TopCommands  []CommandCount
}

const maxTopCommands = 5

// BuildPostMortem combines session metadata, check records, and the full
// cleaned transcript into a concise post-mortem summary.
func BuildPostMortem(sess *session.Session, records []session.Record, cleanedTranscript string, now time.Time) PostMortem {
	cmdCount, top := AnalyzeTranscript(cleanedTranscript)
	return PostMortem{
		SessionID:    sess.ID,
		ScenarioID:   sess.ScenarioID,
		Outcome:      SessionOutcome(sess, records),
		State:        sess.State,
		StartedAt:    sess.StartedAt,
		Elapsed:      sess.Elapsed(now),
		TimeLimit:    time.Duration(sess.TimeLimit),
		HintsUsed:    sess.HintsUsed,
		CommandCount: cmdCount,
		TopCommands:  top,
	}
}

// SessionOutcome resolves PASSED / FAILED / IN PROGRESS from check records and
// the session's lifecycle state.
func SessionOutcome(sess *session.Session, records []session.Record) Outcome {
	hasCheck := false
	lastPassed := false
	for _, r := range records {
		if r.Event != "check" || r.SessionID != sess.ID {
			continue
		}
		hasCheck = true
		lastPassed = r.Passed != nil && *r.Passed
	}
	if hasCheck {
		if lastPassed {
			return OutcomePassed
		}
		return OutcomeFailed
	}
	if sess.State == session.StateActive {
		return OutcomeInProgress
	}
	return OutcomeFailed
}

// FormatCommandSummary formats the approximate command count and top
// diagnostic/fix commands for display in the `sev review` header.
func FormatCommandSummary(commandCount int, top []CommandCount) string {
	if commandCount <= 0 {
		return "0"
	}
	if len(top) == 0 {
		return fmt.Sprintf("~%d", commandCount)
	}
	parts := make([]string, len(top))
	for i, c := range top {
		parts[i] = fmt.Sprintf("%s (%d)", c.Name, c.Count)
	}
	return fmt.Sprintf("~%d (top: %s)", commandCount, strings.Join(parts, ", "))
}

// AnalyzeTranscript estimates the number of shell commands executed in a
// cleaned transcript and returns the most frequent diagnostic/fix commands.
func AnalyzeTranscript(cleaned string) (int, []CommandCount) {
	cmdCount := 0
	counts := map[string]int{}

	for _, line := range strings.Split(cleaned, "\n") {
		cmdLine, ok := extractCommandLine(line)
		if !ok {
			continue
		}
		cmdCount++
		for _, seg := range splitCommandSegments(cmdLine) {
			if name := extractPrimaryCommand(seg); name != "" && diagnosticCommands[name] {
				counts[name]++
			}
		}
	}

	if len(counts) == 0 {
		return cmdCount, nil
	}
	top := make([]CommandCount, 0, len(counts))
	for name, count := range counts {
		top = append(top, CommandCount{Name: name, Count: count})
	}
	sort.Slice(top, func(i, j int) bool {
		if top[i].Count != top[j].Count {
			return top[i].Count > top[j].Count
		}
		return top[i].Name < top[j].Name
	})
	if len(top) > maxTopCommands {
		top = top[:maxTopCommands]
	}
	return cmdCount, top
}

// extractCommandLine returns the command text typed after a shell prompt on
// line, or ("", false) when the line is output, blank, or a transcript marker.
func extractCommandLine(line string) (string, bool) {
	if line == "" {
		return "", false
	}
	if strings.HasPrefix(line, "=== sev shell ") ||
		strings.HasPrefix(line, "Script started on ") ||
		strings.HasPrefix(line, "Script done on ") {
		return "", false
	}
	// Prompts start at column 0; indented lines are command output.
	if line[0] == ' ' || line[0] == '\t' {
		return "", false
	}

	// Bare "$ cmd" or "% cmd" prompt at column 0.
	if (strings.HasPrefix(line, "$ ") || strings.HasPrefix(line, "% ")) && len(line) > 2 {
		cmd := strings.TrimSpace(line[2:])
		return cmd, cmd != ""
	}

	// Prefixed prompts such as "sev@runaway-logger:~$ cmd", "root@box:~# cmd",
	// "bash-5.2$ cmd", or "user@mac ~ % cmd".
	limit := len(line)
	if limit > 80 {
		limit = 80
	}
	for i := 1; i+1 < limit; i++ {
		if (line[i] == '$' || line[i] == '#' || line[i] == '%') && line[i+1] == ' ' {
			prefix := line[:i]
			if !looksLikePromptPrefix(prefix) {
				continue
			}
			cmd := strings.TrimSpace(line[i+2:])
			if cmd == "" {
				return "", false
			}
			return cmd, true
		}
	}
	return "", false
}

func looksLikePromptPrefix(prefix string) bool {
	if prefix == "" {
		return false
	}
	// Reject YAML/config keys or prose containing ':' followed by space.
	if strings.Contains(prefix, ": ") {
		return false
	}
	// Reject lines starting with comment/punctuation markers unless bracketed prompt.
	if prefix[0] == '#' || prefix[0] == '-' || prefix[0] == '*' {
		return false
	}
	if strings.Contains(prefix, "@") {
		return true
	}
	lower := strings.ToLower(prefix)
	for _, sh := range []string{"bash", "sh-", "zsh", "ash", "dash", "prompt"} {
		if strings.HasPrefix(lower, sh) {
			return true
		}
	}
	// Single-token path or bracketed prompt (e.g. "~", "/etc", "[root]").
	return !strings.ContainsAny(prefix, " \t")
}

// splitCommandSegments splits a shell command line on pipes and command
// separators while ignoring separators inside single or double quotes.
func splitCommandSegments(cmd string) []string {
	var out []string
	var cur strings.Builder
	inSingle := false
	inDouble := false
	escaped := false

	flush := func() {
		if s := strings.TrimSpace(cur.String()); s != "" {
			out = append(out, s)
		}
		cur.Reset()
	}

	for i := 0; i < len(cmd); i++ {
		ch := cmd[i]
		if escaped {
			cur.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' && !inSingle {
			cur.WriteByte(ch)
			escaped = true
			continue
		}
		if ch == '\'' && !inDouble {
			inSingle = !inSingle
			cur.WriteByte(ch)
			continue
		}
		if ch == '"' && !inSingle {
			inDouble = !inDouble
			cur.WriteByte(ch)
			continue
		}
		if !inSingle && !inDouble {
			if ch == ';' {
				flush()
				continue
			}
			if ch == '|' {
				if i+1 < len(cmd) && cmd[i+1] == '|' {
					i++
				}
				flush()
				continue
			}
			if ch == '&' && i+1 < len(cmd) && cmd[i+1] == '&' {
				i++
				flush()
				continue
			}
		}
		cur.WriteByte(ch)
	}
	flush()
	return out
}

func extractPrimaryCommand(segment string) string {
	fields := strings.Fields(segment)
	for i := 0; i < len(fields); i++ {
		tok := fields[i]
		// Skip leading env assignments like KUBECONFIG=/tmp/k or FOO=bar.
		if isEnvAssignment(tok) {
			continue
		}
		tok = strings.TrimLeft(tok, `\(({!`)
		if tok == "" {
			continue
		}
		name := strings.ToLower(path.Base(tok))
		switch name {
		case "sudo", "env", "command", "nohup", "time", "nice", "ionice", "exec":
			// Skip wrapper flags (and flag arguments for -u/-n) to reach the wrapped command.
			for i+1 < len(fields) && strings.HasPrefix(fields[i+1], "-") {
				flag := fields[i+1]
				i++
				if (flag == "-u" || flag == "-g" || flag == "-n") && i+1 < len(fields) {
					i++
				}
			}
			continue
		case "timeout", "watch":
			for i+1 < len(fields) && strings.HasPrefix(fields[i+1], "-") {
				flag := fields[i+1]
				i++
				if (flag == "-n" || flag == "-s" || flag == "-k") && i+1 < len(fields) {
					i++
				}
			}
			// timeout takes a duration argument before the command.
			if name == "timeout" && i+1 < len(fields) {
				i++
			}
			continue
		case "xargs":
			for i+1 < len(fields) && strings.HasPrefix(fields[i+1], "-") {
				flag := fields[i+1]
				i++
				if (flag == "-I" || flag == "-n" || flag == "-P" || flag == "-d") && i+1 < len(fields) {
					i++
				}
			}
			continue
		}
		return name
	}
	return ""
}

func isEnvAssignment(tok string) bool {
	eq := strings.IndexByte(tok, '=')
	if eq <= 0 {
		return false
	}
	for i := 0; i < eq; i++ {
		c := tok[i]
		if i == 0 && c >= '0' && c <= '9' {
			return false
		}
		if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9') && c != '_' {
			return false
		}
	}
	return true
}

// diagnosticCommands lists common Linux and Kubernetes diagnostic, inspection,
// and remediation tools reported in `sev review` post-mortem summaries.
var diagnosticCommands = map[string]bool{
	"kubectl":    true,
	"k":          true,
	"crictl":     true,
	"helm":       true,
	"etcdctl":    true,
	"etcdutl":    true,
	"hubble":     true,
	"cilium":     true,
	"kubeadm":    true,
	"trivy":      true,
	"falco":      true,
	"ps":         true,
	"top":        true,
	"htop":       true,
	"pgrep":      true,
	"pkill":      true,
	"kill":       true,
	"killall":    true,
	"lsof":       true,
	"ss":         true,
	"netstat":    true,
	"ip":         true,
	"iptables":   true,
	"nft":        true,
	"tcpdump":    true,
	"dig":        true,
	"nslookup":   true,
	"host":       true,
	"curl":       true,
	"wget":       true,
	"nc":         true,
	"ncat":       true,
	"ping":       true,
	"traceroute": true,
	"grep":       true,
	"egrep":      true,
	"rg":         true,
	"awk":        true,
	"sed":        true,
	"jq":         true,
	"yq":         true,
	"cat":        true,
	"less":       true,
	"head":       true,
	"tail":       true,
	"find":       true,
	"ls":         true,
	"stat":       true,
	"df":         true,
	"du":         true,
	"free":       true,
	"vmstat":     true,
	"iostat":     true,
	"dmesg":      true,
	"journalctl": true,
	"systemctl":  true,
	"service":    true,
	"strace":     true,
	"ltrace":     true,
	"openssl":    true,
	"chmod":      true,
	"chown":      true,
	"chgrp":      true,
	"ulimit":     true,
	"sysctl":     true,
	"mount":      true,
	"umount":     true,
	"lsblk":      true,
	"fdisk":      true,
	"crontab":    true,
	"vi":         true,
	"vim":        true,
	"nano":       true,
	"tee":        true,
	"diff":       true,
	"patch":      true,
	"tar":        true,
	"gzip":       true,
	"sha256sum":  true,
	"md5sum":     true,
	"base64":     true,
	"strings":    true,
	"file":       true,
	"ldd":        true,
	"readelf":    true,
	"env":        true,
	"printenv":   true,
	"id":         true,
	"whoami":     true,
	"groups":     true,
	"getent":     true,
}
