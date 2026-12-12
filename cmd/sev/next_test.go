package main

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scorecard"
)

func TestNextHandsOnAndJSONAndStart(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	home := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", []string{"lfcs/operations-deployment"}, false)

	var out bytes.Buffer
	a := &app{
		opts: &options{scenariosDir: scenariosDir, quizzesDir: quizzesDir, home: home},
		out:  &out,
		err:  &out,
	}

	cmd := newNextCmd(a)
	cmd.SetArgs([]string{"lfcs"})
	if err := cmd.Execute(); err != nil {
		t.Fatalf("sev next lfcs: %v\n%s", err, out.String())
	}
	got := out.String()
	for _, want := range []string{
		"Next for LFCS: linux/process/runaway-logger",
		"Reason: weakest domain: Operations Deployment",
		"Run:    sev start linux/process/runaway-logger",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("output missing %q:\n%s", want, got)
		}
	}

	// JSON output
	out.Reset()
	cmdJSON := newNextCmd(a)
	cmdJSON.SetArgs([]string{"lfcs", "--short", "--json"})
	if err := cmdJSON.Execute(); err != nil {
		t.Fatalf("sev next lfcs --json: %v", err)
	}
	var rec scorecard.Recommendation
	if err := json.Unmarshal(out.Bytes(), &rec); err != nil {
		t.Fatalf("unmarshal json: %v\n%s", err, out.String())
	}
	if rec.ScenarioID != "linux/process/runaway-logger" || rec.ExamID != "lfcs" {
		t.Errorf("json rec = %+v", rec)
	}

	// --start invokes runtime
	out.Reset()
	fakeRT := &fakeRuntime{name: "docker"}
	a.runtimeFactory = func(context.Context, string) (runtime.Runtime, func(), error) {
		return fakeRT, func() {}, nil
	}
	cmdStart := newNextCmd(a)
	cmdStart.SetArgs([]string{"lfcs", "--start", "--no-shell", "--yes"})
	if err := cmdStart.Execute(); err != nil {
		t.Fatalf("sev next lfcs --start: %v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "is ready") {
		t.Errorf("expected session ready output:\n%s", out.String())
	}
}

func TestNextMultipleChoiceAndErrors(t *testing.T) {
	scenariosDir := t.TempDir()
	quizzesDir := t.TempDir()
	home := t.TempDir()
	writeTestQuizBank(t, quizzesDir, "kcna")

	var out bytes.Buffer
	a := &app{
		opts: &options{scenariosDir: scenariosDir, quizzesDir: quizzesDir, home: home},
		out:  &out,
		err:  &out,
	}

	cmd := newNextCmd(a)
	cmd.SetArgs([]string{"kcna"})
	if err := cmd.Execute(); err != nil {
		t.Fatalf("sev next kcna: %v", err)
	}
	if !strings.Contains(out.String(), "Run: sev quiz kcna --domain ") {
		t.Errorf("unexpected kcna output:\n%s", out.String())
	}

	// --start rejected on multiple-choice exam
	cmdBadStart := newNextCmd(a)
	cmdBadStart.SetArgs([]string{"kcna", "--start"})
	if err := cmdBadStart.Execute(); err == nil || !strings.Contains(err.Error(), "multiple-choice") {
		t.Errorf("kcna --start = %v", err)
	}

	// Unknown exam
	cmdUnknown := newNextCmd(a)
	cmdUnknown.SetArgs([]string{"mars"})
	if err := cmdUnknown.Execute(); err == nil || !strings.Contains(err.Error(), "unknown exam") {
		t.Errorf("unknown exam = %v", err)
	}

	// Invalid --level
	cmdLevel := newNextCmd(a)
	cmdLevel.SetArgs([]string{"cka", "--level", "wizard"})
	if err := cmdLevel.Execute(); err == nil || !strings.Contains(err.Error(), "invalid --level") {
		t.Errorf("invalid level = %v", err)
	}
}
