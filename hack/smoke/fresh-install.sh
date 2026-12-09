#!/usr/bin/env bash
# Fresh-install smoke test: downloads a published sev release archive, verifies
# its SHA-256 checksum, and runs the Quick start loop in an isolated SEV_HOME.
set -euo pipefail

SEV_VERSION="${SEV_VERSION:-}"
REPO_URL="${SEV_RELEASE_BASE_URL:-https://github.com/thiha-min-thant/sevzero/releases/download}"
LATEST_RELEASE_URL="${SEV_RELEASE_LATEST_URL:-https://github.com/thiha-min-thant/sevzero/releases/latest}"

WORK_DIR=""
SEV_BIN=""
SEV_HOME_DIR=""
CURRENT_STEP="init"

fail() {
  local step="$1"
  local detail="${2:-}"
  if [[ -n "$detail" ]]; then
    printf 'FAIL: %s (%s)\n' "$step" "$detail" >&2
  else
    printf 'FAIL: %s\n' "$step" >&2
  fi
  exit 1
}

cleanup() {
  local rc=$?
  set +e
  if [[ -n "$SEV_BIN" && -x "$SEV_BIN" && -n "$SEV_HOME_DIR" && -d "$SEV_HOME_DIR" ]]; then
    SEV_HOME="$SEV_HOME_DIR" "$SEV_BIN" stop --all >/dev/null 2>&1 || true
  fi
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
  exit "$rc"
}
trap cleanup EXIT

run_step() {
  local name="$1"
  shift
  CURRENT_STEP="$name"
  printf '==> %s\n' "$name"
  if ! "$@"; then
    fail "$name"
  fi
}

detect_os() {
  local raw
  raw="$(uname -s)"
  case "$raw" in
    Darwin) printf 'darwin' ;;
    Linux)  printf 'linux' ;;
    *)      fail "detect-platform" "unsupported OS: $raw" ;;
  esac
}

detect_arch() {
  local raw
  raw="$(uname -m)"
  case "$raw" in
    arm64|aarch64) printf 'arm64' ;;
    x86_64|amd64)  printf 'amd64' ;;
    *)             fail "detect-platform" "unsupported arch: $raw" ;;
  esac
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  else
    fail "verify-checksum" "neither sha256sum nor shasum found"
  fi
}

find_session_dir() {
  local prefix="$1"
  local match=""
  local dir
  for dir in "$SEV_HOME_DIR/sessions/${prefix}"-*; do
    if [[ -d "$dir" && -f "$dir/session.json" ]]; then
      match="$dir"
    fi
  done
  if [[ -z "$match" ]]; then
    return 1
  fi
  printf '%s' "$match"
}

main() {
  local os
  local arch
  local version
  local archive
  local archive_url
  local checksums_url
  local expected_sha
  local actual_sha

  os="$(detect_os)"
  arch="$(detect_arch)"
  version="$SEV_VERSION"
  if [[ -z "$version" ]]; then
    CURRENT_STEP="resolve-latest-release"
    printf '==> %s\n' "$CURRENT_STEP"
    local latest_url
    latest_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' "$LATEST_RELEASE_URL")" \
      || fail "$CURRENT_STEP" "could not resolve ${LATEST_RELEASE_URL}"
    version="${latest_url##*/}"
    if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
      fail "$CURRENT_STEP" "unexpected release tag '${version}' from ${latest_url}"
    fi
    printf 'OK: latest release %s\n' "$version"
  fi
  if [[ "$version" != v* ]]; then
    version="v${version}"
  fi
  archive="sev_${version}_${os}_${arch}.tar.gz"
  archive_url="${REPO_URL}/${version}/${archive}"
  checksums_url="${REPO_URL}/${version}/checksums.txt"

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sev-smoke.XXXXXX")"
  SEV_HOME_DIR="${WORK_DIR}/sev-home"
  mkdir -p "${WORK_DIR}/bin" "${SEV_HOME_DIR}"

  # Run from outside any git checkout so sev discovers scenarios via SEV_HOME/repo.
  cd "$WORK_DIR"
  export SEV_HOME="$SEV_HOME_DIR"

  run_step "download-release (${archive})" \
    curl -fsSL -o "${WORK_DIR}/${archive}" "$archive_url"

  run_step "download-checksums" \
    curl -fsSL -o "${WORK_DIR}/checksums.txt" "$checksums_url"

  CURRENT_STEP="verify-checksum"
  printf '==> %s\n' "$CURRENT_STEP"
  expected_sha="$(awk -v target="$archive" '$2 == target || $2 == ("*" target) { print $1; exit }' "${WORK_DIR}/checksums.txt")"
  if [[ -z "$expected_sha" ]]; then
    fail "verify-checksum" "no checksum entry for ${archive}"
  fi
  actual_sha="$(sha256_file "${WORK_DIR}/${archive}")"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    fail "verify-checksum" "expected ${expected_sha}, got ${actual_sha}"
  fi
  printf 'OK: sha256 %s\n' "$actual_sha"

  run_step "extract-binary" \
    tar -xzf "${WORK_DIR}/${archive}" -C "${WORK_DIR}/bin" sev
  SEV_BIN="${WORK_DIR}/bin/sev"
  if [[ ! -x "$SEV_BIN" ]]; then
    fail "extract-binary" "extracted binary missing or not executable"
  fi

  run_step "sev-version" "$SEV_BIN" version
  run_step "sev-init" "$SEV_BIN" init
  run_step "sev-doctor" "$SEV_BIN" doctor
  run_step "sev-list" "$SEV_BIN" list

  # Linux scenario smoke loop: runaway-logger
  run_step "linux-start (runaway-logger)" \
    "$SEV_BIN" start runaway-logger --no-shell

  CURRENT_STEP="linux-solve (runaway-logger)"
  printf '==> %s\n' "$CURRENT_STEP"
  local linux_sess_dir
  local linux_sess_id
  local container_id
  local linux_solution
  linux_sess_dir="$(find_session_dir "runaway-logger")" || fail "$CURRENT_STEP" "session directory not found"
  linux_sess_id="$(basename "$linux_sess_dir")"
  container_id="$(docker ps -q --filter "label=dev.sevzero.managed=true" --filter "label=dev.sevzero.session=${linux_sess_id}")"
  if [[ -z "$container_id" ]]; then
    container_id="$(awk -F'"' '/"container_id"/ { print $4; exit }' "${linux_sess_dir}/session.json")"
  fi
  if [[ -z "$container_id" ]]; then
    fail "$CURRENT_STEP" "managed container not found for session ${linux_sess_id}"
  fi
  linux_solution="${SEV_HOME_DIR}/repo/scenarios/linux/process/runaway-logger/solution.sh"
  if [[ ! -f "$linux_solution" ]]; then
    fail "$CURRENT_STEP" "solution script not found at ${linux_solution}"
  fi
  if ! docker exec -i "$container_id" bash -s < "$linux_solution"; then
    fail "$CURRENT_STEP" "solution script failed in container ${container_id}"
  fi

  run_step "linux-check (runaway-logger)" "$SEV_BIN" check
  run_step "linux-stop (runaway-logger)" "$SEV_BIN" stop

  # Kubernetes scenario smoke loop: k8s/config/missing-key
  if command -v kind >/dev/null 2>&1 && command -v kubectl >/dev/null 2>&1; then
    run_step "k8s-start (k8s/config/missing-key)" \
      "$SEV_BIN" start k8s/config/missing-key --no-shell

    CURRENT_STEP="k8s-solve (k8s/config/missing-key)"
    printf '==> %s\n' "$CURRENT_STEP"
    local k8s_sess_dir
    local k8s_kubeconfig
    local k8s_solution
    k8s_sess_dir="$(find_session_dir "missing-key")" || fail "$CURRENT_STEP" "session directory not found"
    k8s_kubeconfig="${k8s_sess_dir}/kubeconfig"
    if [[ ! -f "$k8s_kubeconfig" ]]; then
      fail "$CURRENT_STEP" "kubeconfig not found at ${k8s_kubeconfig}"
    fi
    k8s_solution="${SEV_HOME_DIR}/repo/scenarios/k8s/config/missing-key/solution.sh"
    if [[ ! -f "$k8s_solution" ]]; then
      fail "$CURRENT_STEP" "solution script not found at ${k8s_solution}"
    fi
    if ! KUBECONFIG="$k8s_kubeconfig" bash "$k8s_solution"; then
      fail "$CURRENT_STEP" "solution script failed"
    fi

    run_step "k8s-check (k8s/config/missing-key)" "$SEV_BIN" check
    run_step "k8s-stop (k8s/config/missing-key)" "$SEV_BIN" stop
  else
    printf 'SKIP: k8s/config/missing-key (kind and/or kubectl not installed)\n'
  fi

  printf 'PASS: fresh-install smoke test succeeded for %s (%s/%s)\n' "$version" "$os" "$arch"
}

main "$@"
