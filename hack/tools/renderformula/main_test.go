package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const sampleChecksums = `1761c16813c810444b3a21ceb979685fe6bccb4e21766c2368ad65b9af93ce4f  sev_v1.0.0_darwin_arm64.tar.gz
0e4d17b68c18ecbd0f426575d1690ae6860230f469e3302d9762f3ad1b78d7ba  *sev_v1.0.0_darwin_amd64.tar.gz
a872fed4f5de8979b898119fcb90c4d8a49118bcc77191081c7f2217599a7078  sev_v1.0.0_linux_arm64.tar.gz
7892f04922e9fafa0f5b580147cf2da803877525639a0f17c71cf34482f39cbb  sev_v1.0.0_linux_amd64.tar.gz
`

func TestRenderToStdoutAndFile(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	sumPath := filepath.Join(dir, "checksums.txt")
	if err := os.WriteFile(sumPath, []byte(sampleChecksums), 0o644); err != nil {
		t.Fatal(err)
	}

	var stdout, stderr bytes.Buffer
	if err := run([]string{"v1.0.0", sumPath}, &stdout, &stderr); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	got := stdout.String()
	for _, want := range []string{
		`url "https://github.com/thiha-min-thant/sevzero/releases/download/v1.0.0/sev_v1.0.0_darwin_arm64.tar.gz"`,
		`sha256 "1761c16813c810444b3a21ceb979685fe6bccb4e21766c2368ad65b9af93ce4f"`,
		`sha256 "0e4d17b68c18ecbd0f426575d1690ae6860230f469e3302d9762f3ad1b78d7ba"`,
		`sha256 "a872fed4f5de8979b898119fcb90c4d8a49118bcc77191081c7f2217599a7078"`,
		`sha256 "7892f04922e9fafa0f5b580147cf2da803877525639a0f17c71cf34482f39cbb"`,
	} {
		if !strings.Contains(got, want) {
			t.Errorf("rendered formula missing %q", want)
		}
	}

	outPath := filepath.Join(dir, "Formula", "sev.rb")
	stdout.Reset()
	if err := run([]string{"1.0.0", sumPath, outPath}, &stdout, &stderr); err != nil {
		t.Fatalf("unexpected error writing file: %v", err)
	}
	fileBytes, err := os.ReadFile(outPath)
	if err != nil {
		t.Fatal(err)
	}
	if string(fileBytes) != got {
		t.Fatalf("file output differs from stdout")
	}
}

func TestRenderValidationErrors(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	sumPath := filepath.Join(dir, "checksums.txt")
	if err := os.WriteFile(sumPath, []byte(sampleChecksums), 0o644); err != nil {
		t.Fatal(err)
	}

	t.Run("wrong arg count", func(t *testing.T) {
		t.Parallel()
		var stdout, stderr bytes.Buffer
		if err := run([]string{"v1.0.0"}, &stdout, &stderr); err == nil {
			t.Fatal("expected error")
		}
	})

	t.Run("invalid semver", func(t *testing.T) {
		t.Parallel()
		var stdout, stderr bytes.Buffer
		if err := run([]string{"not-a-version", sumPath}, &stdout, &stderr); err == nil {
			t.Fatal("expected error")
		}
	})

	t.Run("missing checksums file", func(t *testing.T) {
		t.Parallel()
		var stdout, stderr bytes.Buffer
		if err := run([]string{"v1.0.0", filepath.Join(dir, "missing.txt")}, &stdout, &stderr); err == nil {
			t.Fatal("expected error")
		}
	})

	t.Run("missing architecture entry", func(t *testing.T) {
		t.Parallel()
		incomplete := filepath.Join(dir, "incomplete.txt")
		if err := os.WriteFile(incomplete, []byte("1761c16813c810444b3a21ceb979685fe6bccb4e21766c2368ad65b9af93ce4f  sev_v1.0.0_darwin_arm64.tar.gz\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		var stdout, stderr bytes.Buffer
		if err := run([]string{"v1.0.0", incomplete}, &stdout, &stderr); err == nil {
			t.Fatal("expected error")
		}
	})
}
