package scenario

import (
	"os"
	"path/filepath"
	"testing"
)

func FuzzLoad(f *testing.F) {
	f.Add([]byte(`spec_version: 1
id: linux/fuzz/sample-case
title: Sample fuzz scenario
description: A minimal valid scenario specification used as a fuzz seed.
track: linux
topic: fuzz
level: beginner
time_limit: 15m
type: fix
hints:
  - Check the process list.
`))
	f.Add([]byte("spec_version: 99\nid: bad\n"))
	f.Add([]byte(":::not-valid-yaml:::"))
	f.Add([]byte{})

	f.Fuzz(func(t *testing.T, data []byte) {
		dir := filepath.Join(t.TempDir(), "linux", "fuzz", "sample-case")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		for _, name := range []string{FileDocker, FileSetup, FileCheck, FileSolution} {
			if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.WriteFile(filepath.Join(dir, FileSpec), data, 0o600); err != nil {
			t.Fatal(err)
		}
		spec, err := Load(dir)
		if err != nil {
			return
		}
		if spec.Duration() < MinTimeLimit || spec.Duration() > MaxTimeLimit {
			t.Fatalf("validated spec has out-of-range duration %v", spec.Duration())
		}
		_ = spec.Name()
		_ = spec.PrivilegeList()
	})
}
