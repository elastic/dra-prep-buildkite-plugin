#!/usr/bin/env bats

HOOK="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)/hooks/post-command"
FIXTURES_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/fixtures" && pwd)"

setup() {
  export STUB_DIR
  STUB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-dra-XXXXXX")"
  export WORK_DIR
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-dra-XXXXXX")"

  cd "${WORK_DIR}"

  # Default required env vars
  export BUILDKITE_COMMAND_EXIT_STATUS=0
  export BUILDKITE_PLUGIN_DRA_PREP_PRODUCT_ID=apm-server
  export BUILDKITE_PLUGIN_DRA_PREP_STACK_VERSION=9.5.0-SNAPSHOT
  export BUILDKITE_PLUGIN_DRA_PREP_WORKFLOW=snapshot
  export BUILDKITE_BRANCH=main
  export BUILDKITE_COMMIT=abc123
  export BUILDKITE_PIPELINE_SLUG=apm-server
  export BUILDKITE_BUILD_NUMBER=42
  export DRACTL_ARGS_LOG="${STUB_DIR}/dractl-args.log"

  # What pre-command leaves behind: the fake dractl in its own dir, exported
  # via DRA_PREP_DRACTL_DIR. post-command must not touch GitHub.
  export DRA_PREP_DRACTL_DIR
  DRA_PREP_DRACTL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-dra-XXXXXX")"
  export DRA_PREP_DRACTL_VERSION=v0.1.11
  cp "${FIXTURES_DIR}/dractl" "${DRA_PREP_DRACTL_DIR}/dractl"
  chmod +x "${DRA_PREP_DRACTL_DIR}/dractl"

  # Any network call from post-command is a regression.
  cat >"${STUB_DIR}/curl" <<'EOF'
#!/usr/bin/env bash
echo "post-command must not call curl: $*" >&2
exit 1
EOF
  chmod +x "${STUB_DIR}/curl"

  # Stub buildkite-agent: no real agent is running in tests, so replace it with a
  # fake that records every invocation. Tests assert the hook called the right
  # subcommands (meta-data set) with the right arguments.
  export AGENT_LOG="${STUB_DIR}/buildkite-agent.log"
  cat >"${STUB_DIR}/buildkite-agent" <<'EOF'
#!/usr/bin/env bash
echo "buildkite-agent $*" >> "${AGENT_LOG}"
EOF
  chmod +x "${STUB_DIR}/buildkite-agent"

  export PATH="${STUB_DIR}:${PATH}"
}

teardown() {
  cd "${TMPDIR:-/tmp}"
  rm -rf "${WORK_DIR}" "${STUB_DIR}" "${DRA_PREP_DRACTL_DIR}"
}

@test "skips when producer step failed, and removes the pre-fetched dractl" {
  export BUILDKITE_COMMAND_EXIT_STATUS=1
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi "skip"
  [ ! -e "${DRA_PREP_DRACTL_DIR}" ]
}

@test "fails pointing at pre-command when dractl was not pre-fetched" {
  unset DRA_PREP_DRACTL_DIR
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "pre-command"
}

@test "fails with clear error when product_id is missing" {
  unset BUILDKITE_PLUGIN_DRA_PREP_PRODUCT_ID
  run bash "${HOOK}"
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "product_id"
}

@test "fails when artifacts directory is absent or empty" {
  run bash "${HOOK}"
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "artifacts"
}

@test "runs the pre-fetched dractl on happy path without calling GitHub" {
  unset VAULT_GITHUB_TOKEN
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  grep -q "meta-data set DRA_VERSION_BUILD_ID 9.5.0-ab12cd34" "${AGENT_LOG}"
  grep -q "upload.*--pipeline-slug apm-server.*--build-number 42" "${DRACTL_ARGS_LOG}"
  [ ! -e "${DRA_PREP_DRACTL_DIR}" ]
}

@test "passes --fail-on-diff to dractl when fail_on_diff is true" {
  export BUILDKITE_PLUGIN_DRA_PREP_FAIL_ON_DIFF=true
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  grep -q -- "--fail-on-diff" "${DRACTL_ARGS_LOG}"
}

@test "normalizes raw version to include -SNAPSHOT suffix for snapshot workflow" {
  export BUILDKITE_PLUGIN_DRA_PREP_STACK_VERSION=9.5.0
  export BUILDKITE_PLUGIN_DRA_PREP_WORKFLOW=snapshot
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  grep -q -- "--stack-version 9.5.0-SNAPSHOT" "${DRACTL_ARGS_LOG}"
}

@test "does not duplicate -SNAPSHOT suffix when already present" {
  export BUILDKITE_PLUGIN_DRA_PREP_STACK_VERSION=9.5.0-SNAPSHOT
  export BUILDKITE_PLUGIN_DRA_PREP_WORKFLOW=snapshot
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  grep -q -- "--stack-version 9.5.0-SNAPSHOT" "${DRACTL_ARGS_LOG}"
  ! grep -q -- "--stack-version 9.5.0-SNAPSHOT-SNAPSHOT" "${DRACTL_ARGS_LOG}"
}

@test "passes --dependency flags to dractl when dependencies are configured" {
  export BUILDKITE_PLUGIN_DRA_PREP_DEPENDENCIES_0="beats:https://artifacts-snapshot.elastic.co/beats/latest/9.5.0-SNAPSHOT.json"
  export BUILDKITE_PLUGIN_DRA_PREP_DEPENDENCIES_1="elasticsearch:https://artifacts-snapshot.elastic.co/elasticsearch/latest/9.5.0-SNAPSHOT.json"
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  grep -q -- "--dependency beats:https://artifacts-snapshot.elastic.co/beats/latest/9.5.0-SNAPSHOT.json" "${DRACTL_ARGS_LOG}"
  grep -q -- "--dependency elasticsearch:https://artifacts-snapshot.elastic.co/elasticsearch/latest/9.5.0-SNAPSHOT.json" "${DRACTL_ARGS_LOG}"
}

@test "skips upload when upload is false" {
  export BUILDKITE_PLUGIN_DRA_PREP_UPLOAD=false
  mkdir -p ./artifacts
  touch ./artifacts/apm-server-9.5.0-SNAPSHOT-amd64.deb
  run bash "${HOOK}"
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi "skip"
  ! grep -q "^upload" "${DRACTL_ARGS_LOG}"
}
