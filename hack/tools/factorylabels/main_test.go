package main

import (
	"bytes"
	"errors"
	"slices"
	"testing"
)

func TestRunCreatesAllLabels(t *testing.T) {
	t.Parallel()

	var calls [][]string
	fake := func(name string, args ...string) error {
		calls = append(calls, append([]string{name}, args...))
		return nil
	}

	var stderr bytes.Buffer
	if err := run([]string{"--repo", "owner/repo"}, fake, &stderr); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(calls) != len(factoryLabels) {
		t.Fatalf("got %d calls, want %d", len(calls), len(factoryLabels))
	}
	wantFirst := []string{
		"gh", "label", "create", "factory:proposed",
		"--color", "0E8A16",
		"--description", "Scenario or task proposed by the factory for human approval",
		"--force", "--repo", "owner/repo",
	}
	if !slices.Equal(calls[0], wantFirst) {
		t.Fatalf("first call = %v, want %v", calls[0], wantFirst)
	}
}

func TestRunPropagatesError(t *testing.T) {
	t.Parallel()

	fake := func(string, ...string) error {
		return errors.New("gh failed")
	}
	var stderr bytes.Buffer
	if err := run(nil, fake, &stderr); err == nil {
		t.Fatal("expected error, got nil")
	}
}
