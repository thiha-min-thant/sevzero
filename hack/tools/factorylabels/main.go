// Command factorylabels idempotently creates or updates the GitHub labels
// used by the sevzero agent factory workflows.
//
// Usage:
//
//	go run ./hack/tools/factorylabels [--repo owner/repo]
package main

import (
	"fmt"
	"io"
	"os"
	"os/exec"
)

type labelSpec struct {
	Name        string
	Color       string
	Description string
}

var factoryLabels = []labelSpec{
	{Name: "factory:proposed", Color: "0E8A16", Description: "Scenario or task proposed by the factory for human approval"},
	{Name: "factory:go", Color: "1D76DB", Description: "Approved for the factory builder agent to implement"},
	{Name: "factory:stuck", Color: "D93F0B", Description: "Factory agent hit a blocker and needs human intervention"},
	{Name: "factory:escape", Color: "B60205", Description: "Bug or grading escape found after merge; feeds factory retro"},
	{Name: "escape:reported", Color: "FBCA04", Description: "Community-reported grader shortcut pending maintainer triage"},
	{Name: "factory:learning", Color: "5319E7", Description: "Retrospective learning PR updating factory prompts or skills"},
	{Name: "scenario", Color: "0075CA", Description: "New scenario proposal or scenario change"},
}

type runner func(name string, args ...string) error

func execRunner(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func main() {
	if err := run(os.Args[1:], execRunner, os.Stderr); err != nil {
		fmt.Fprintf(os.Stderr, "factorylabels: %v\n", err)
		os.Exit(1)
	}
}

func run(extraArgs []string, r runner, _ io.Writer) error {
	for _, l := range factoryLabels {
		args := []string{
			"label", "create", l.Name,
			"--color", l.Color,
			"--description", l.Description,
			"--force",
		}
		args = append(args, extraArgs...)
		if err := r("gh", args...); err != nil {
			return fmt.Errorf("create label %q: %w", l.Name, err)
		}
	}
	return nil
}
