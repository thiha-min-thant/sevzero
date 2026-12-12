// Command renderformula renders a Homebrew formula from a release tag and the
// sha256sum checksums.txt produced by the release workflow.
//
// Usage:
//
//	go run ./hack/tools/renderformula <version> <checksums.txt> [output-path]
package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"text/template"
)

var (
	semverRe = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$`)
	sha256Re = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

type formulaData struct {
	Version        string
	SHADarwinArm64 string
	SHADarwinAmd64 string
	SHALinuxArm64  string
	SHALinuxAmd64  string
}

var formulaTmpl = template.Must(template.New("sev.rb").Parse(`# Rendered by hack/tools/renderformula from release checksums.txt.
class Sev < Formula
  desc "Practice Linux and Kubernetes troubleshooting in broken sandboxes"
  homepage "https://github.com/thiha-min-thant/sevzero"
  license "Apache-2.0"

  on_macos do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v{{.Version}}/sev_v{{.Version}}_darwin_arm64.tar.gz"
      sha256 "{{.SHADarwinArm64}}"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v{{.Version}}/sev_v{{.Version}}_darwin_amd64.tar.gz"
      sha256 "{{.SHADarwinAmd64}}"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v{{.Version}}/sev_v{{.Version}}_linux_arm64.tar.gz"
      sha256 "{{.SHALinuxArm64}}"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v{{.Version}}/sev_v{{.Version}}_linux_amd64.tar.gz"
      sha256 "{{.SHALinuxAmd64}}"
    end
  end

  def install
    bin.install "sev"
  end

  def caveats
    <<~EOS
      Download scenarios and exam question banks into ~/.sevzero/repo:
        sev init

      Verify your local prerequisites (Docker, kind, kubectl):
        sev doctor
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/sev version")
  end
end
`))

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
}

func usage(w io.Writer) {
	fmt.Fprint(w, `Usage: renderformula <version> <checksums.txt> [output-path]

Renders a Homebrew formula from a release tag (e.g. v1.0.0 or 1.0.0)
and the sha256sum checksums.txt produced by the release workflow.
Defaults to writing to stdout ("-"); pass a path (e.g. ../homebrew-tap/Formula/sev.rb) to write a file.
`)
}

func run(args []string, stdout, stderr io.Writer) error {
	if len(args) < 2 || len(args) > 3 {
		usage(stderr)
		return fmt.Errorf("expected 2 or 3 arguments, got %d", len(args))
	}

	rawVersion := args[0]
	checksumsPath := args[1]
	outputPath := "-"
	if len(args) == 3 {
		outputPath = args[2]
	}

	version := strings.TrimPrefix(rawVersion, "v")
	if !semverRe.MatchString(version) {
		return fmt.Errorf("invalid version %q (expected semver like v1.0.0 or 1.0.0)", rawVersion)
	}

	f, err := os.Open(checksumsPath)
	if err != nil {
		return fmt.Errorf("open checksums file %q: %w", checksumsPath, err)
	}
	defer f.Close()

	checksums, err := parseChecksums(f)
	if err != nil {
		return fmt.Errorf("parse checksums %q: %w", checksumsPath, err)
	}

	lookup := func(goos, goarch string) (string, error) {
		archive := fmt.Sprintf("sev_v%s_%s_%s.tar.gz", version, goos, goarch)
		sha, ok := checksums[archive]
		if !ok || !sha256Re.MatchString(sha) {
			return "", fmt.Errorf("missing or invalid sha256 for %s in %s", archive, checksumsPath)
		}
		return sha, nil
	}

	data := formulaData{Version: version}
	if data.SHADarwinArm64, err = lookup("darwin", "arm64"); err != nil {
		return err
	}
	if data.SHADarwinAmd64, err = lookup("darwin", "amd64"); err != nil {
		return err
	}
	if data.SHALinuxArm64, err = lookup("linux", "arm64"); err != nil {
		return err
	}
	if data.SHALinuxAmd64, err = lookup("linux", "amd64"); err != nil {
		return err
	}

	var rendered bytes.Buffer
	if err := formulaTmpl.Execute(&rendered, data); err != nil {
		return fmt.Errorf("render template: %w", err)
	}

	if outputPath == "-" {
		_, err := stdout.Write(rendered.Bytes())
		return err
	}
	return writeFileAtomic(outputPath, rendered.Bytes())
}

func parseChecksums(r io.Reader) (map[string]string, error) {
	sums := make(map[string]string)
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		name := strings.TrimPrefix(fields[1], "*")
		if _, exists := sums[name]; !exists {
			sums[name] = fields[0]
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	return sums, nil
}

func writeFileAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o644); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
