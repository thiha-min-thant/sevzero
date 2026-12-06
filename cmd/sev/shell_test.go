package main

import (
	"bytes"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestShellNodeFlagRefusedOnLinuxSession(t *testing.T) {
	home := t.TempDir()
	store := session.NewStore(home)
	if _, err := store.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	a := &app{
		opts: &options{home: home, scenariosDir: t.TempDir()},
		out:  &out,
		err:  &out,
		in:   strings.NewReader(""),
	}
	cmd := newShellCmd(a)
	cmd.SetOut(&out)
	cmd.SetErr(&out)
	cmd.SetArgs([]string{"--node", "worker"})
	err := cmd.Execute()
	if err == nil || !strings.Contains(err.Error(), "--node is only available for Kubernetes sessions") {
		t.Fatalf("sev shell --node on linux session = %v, want --node Kubernetes error", err)
	}
}
