#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: render-homebrew-formula.sh <version> <checksums.txt> [output-path]

Renders a Homebrew formula from a release tag (e.g. v0.4.0 or 0.4.0)
and the sha256sum checksums.txt produced by the release workflow.
Defaults to writing to stdout ("-"); pass a path (e.g. ../homebrew-tap/Formula/sev.rb) to write a file.
EOF
}

if [[ $# -lt 2 || $# -gt 3 ]]; then
  usage
  exit 1
fi

raw_version="$1"
checksums_file="$2"
output_path="${3:--}"

version="${raw_version#v}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
  printf 'error: invalid version %q (expected semver like v0.2.0 or 0.2.0)\n' "$raw_version" >&2
  exit 1
fi

if [[ ! -f "$checksums_file" ]]; then
  printf 'error: checksums file %q not found\n' "$checksums_file" >&2
  exit 1
fi

lookup_sha256() {
  local os="$1"
  local arch="$2"
  local archive="sev_v${version}_${os}_${arch}.tar.gz"
  local sha
  sha="$(awk -v target="$archive" '$2 == target || $2 == ("*" target) { print $1; exit }' "$checksums_file")"
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    printf 'error: missing or invalid sha256 for %s in %s\n' "$archive" "$checksums_file" >&2
    exit 1
  fi
  printf '%s' "$sha"
}

sha_darwin_arm64="$(lookup_sha256 darwin arm64)"
sha_darwin_amd64="$(lookup_sha256 darwin amd64)"
sha_linux_arm64="$(lookup_sha256 linux arm64)"
sha_linux_amd64="$(lookup_sha256 linux amd64)"

render() {
  cat <<EOF
# Rendered by hack/render-homebrew-formula.sh from release checksums.txt.
class Sev < Formula
  desc "Practice Linux and Kubernetes troubleshooting in broken sandboxes"
  homepage "https://github.com/thiha-min-thant/sevzero"
  license "Apache-2.0"

  on_macos do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v${version}/sev_v${version}_darwin_arm64.tar.gz"
      sha256 "${sha_darwin_arm64}"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v${version}/sev_v${version}_darwin_amd64.tar.gz"
      sha256 "${sha_darwin_amd64}"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v${version}/sev_v${version}_linux_arm64.tar.gz"
      sha256 "${sha_linux_arm64}"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v${version}/sev_v${version}_linux_amd64.tar.gz"
      sha256 "${sha_linux_amd64}"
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
EOF
}

if [[ "$output_path" == "-" ]]; then
  render
else
  mkdir -p "$(dirname "$output_path")"
  tmp_file="$(mktemp "${output_path}.XXXXXX")"
  trap 'rm -f "$tmp_file"' EXIT
  render > "$tmp_file"
  chmod 0644 "$tmp_file"
  mv "$tmp_file" "$output_path"
  trap - EXIT
fi
