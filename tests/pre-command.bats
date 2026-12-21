#!/usr/bin/env bats

HOOK="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)/hooks/pre-command"
FIXTURES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/fixtures" && pwd)"

setup() {
  export STUB_DIR
  STUB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-dra-XXXXXX")"
  # The hook creates its download dir with mktemp; point TMPDIR at a dir we
  # own so tests can assert what was left behind.
  export HOOK_TMPDIR
  HOOK_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-dra-XXXXXX")"
  export TMPDIR="${HOOK_TMPDIR}"

  export VAULT_GITHUB_TOKEN=fake-token
  export BUILDKITE_PLUGIN_DRA_PREP_PRODUCT_ID=elasticsearch
  export BUILDKITE_PLUGIN_DRA_PREP_STACK_VERSION=9.7.0
  export BUILDKITE_PLUGIN_DRA_PREP_WORKFLOW=snapshot

  # Determine the arch the hook will request (matches hook's uname logic)
  case "$(uname -m)" in
    x86_64) local arch="amd64" ;;
    aarch64 | arm64) local arch="arm64" ;;
    *) local arch="amd64" ;;
  esac

  # Build a real tarball from the fake dractl fixture (name matches goreleaser template)
  local version="0.1.11"
  local archive="dractl_${version}_linux_${arch}.tar.gz"
  tar -czf "${STUB_DIR}/${archive}" \
    -C "${FIXTURES_DIR}" dractl

  # Compute its real sha256 for checksums.txt
  local sha256
  sha256="$(sha256sum "${STUB_DIR}/${archive}" | awk '{print $1}')"
  echo "${sha256}  ${archive}" >"${STUB_DIR}/checksums.txt"

  # Fake GitHub "releases/tags/..." response: maps asset names to fake
  # per-asset API URLs, mirroring the real API's asset-resolution flow used
  # for private repos.
  cat >"${STUB_DIR}/release.json" <<EOF
{
  "assets": [
    {"name": "${archive}", "url": "https://api.github.com/repos/elastic/dractl/releases/assets/1"},
    {"name": "checksums.txt", "url": "https://api.github.com/repos/elastic/dractl/releases/assets/2"}
  ]
}
EOF

  # Stub curl: serves the fake release metadata for the "tags" lookup, and
  # copies the matching fixture file for each per-asset download URL.
  # CURL_FAIL=1 simulates an HTTP error (e.g. a 401 from an expired token).
  cat >"${STUB_DIR}/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${CURL_STUB_DIR}/curl.log"
if [[ "${CURL_FAIL:-}" == "1" ]]; then
  echo "curl: (22) The requested URL returned error: 401" >&2
  exit 22
fi
output_file=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) output_file="$2"; shift 2 ;;
    -H) shift 2 ;;
    https://*) url="$1"; shift ;;
    -*) shift ;;
    *) shift ;;
  esac
done

case "${url}" in
  */releases/tags/*) cat "${CURL_STUB_DIR}/release.json" ;;
  */releases/assets/1) cp "${CURL_STUB_DIR}/${ARCHIVE_NAME}" "${output_file}" ;;
  */releases/assets/2) cp "${CURL_STUB_DIR}/checksums.txt" "${output_file}" ;;
  *)
    echo "unstubbed curl request: ${url}" >&2
    exit 1
    ;;
esac
EOF
  chmod +x "${STUB_DIR}/curl"
  export CURL_STUB_DIR="${STUB_DIR}"
  export ARCHIVE_NAME="${archive}"

  export PATH="${STUB_DIR}:${PATH}"
}

teardown() {
  rm -rf "${STUB_DIR}" "${HOOK_TMPDIR}"
}

# The agent sources hooks and carries exported variables into later phases;
# mimic that by sourcing the hook and printing what it exported.
run_hook() {
  # Source unconditionally: on the left of && bash ignores errexit inside the
  # sourced hook, so a failing tar/chmod/curl would fall through to the exports.
  run bash -c 'source "$1"; echo "DIR=${DRA_PREP_DRACTL_DIR}"; echo "VERSION=${DRA_PREP_DRACTL_VERSION}"' _ "${HOOK}"
}

# Config errors must fail before anything is downloaded.
assert_config_error() {
  run_hook
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "$1"
  [ ! -e "${STUB_DIR}/curl.log" ]
  [ -z "$(ls -A "${HOOK_TMPDIR}")" ]
}

@test "fails before downloading when product_id is missing" {
  unset BUILDKITE_PLUGIN_DRA_PREP_PRODUCT_ID
  assert_config_error "'product_id' is required"
}

@test "fails before downloading when stack_version is missing" {
  unset BUILDKITE_PLUGIN_DRA_PREP_STACK_VERSION
  assert_config_error "'stack_version' is required"
}

@test "fails before downloading when workflow is missing" {
  unset BUILDKITE_PLUGIN_DRA_PREP_WORKFLOW
  assert_config_error "'workflow' is required"
}

@test "fails with GithubPermissionSet hint when VAULT_GITHUB_TOKEN is missing" {
  unset VAULT_GITHUB_TOKEN
  run_hook
  [ "$status" -ne 0 ]
  echo "$output" | grep -qi "GithubPermissionSet"
}

@test "downloads, verifies, and exports the dractl location" {
  run_hook
  [ "$status" -eq 0 ]
  dir="$(echo "$output" | sed -n 's/^DIR=//p')"
  [ -n "${dir}" ]
  [ -x "${dir}/dractl" ]
  echo "$output" | grep -q "^VERSION=v0.1.11$"
}

@test "fails and cleans up when GitHub rejects the request" {
  export CURL_FAIL=1
  run_hook
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "could not fetch dractl"
  [ -z "$(ls -A "${HOOK_TMPDIR}")" ]
}

@test "fails and cleans up on checksum mismatch" {
  echo "0000000000000000000000000000000000000000000000000000000000000000  ${ARCHIVE_NAME}" >"${STUB_DIR}/checksums.txt"
  run_hook
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "checksum mismatch"
  [ -z "$(ls -A "${HOOK_TMPDIR}")" ]
}
