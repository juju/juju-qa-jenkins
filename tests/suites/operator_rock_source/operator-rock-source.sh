# Offline tests for the QA rock source hand-off in
# jobs/ci-run/scripts/materialise-juju-build-info.sh and
# jobs/ci-run/scripts/detect-operator-rock-source.sh. They exercise the
# .juju-build-info sidecar contract without contacting S3 or a registry:
# archive digest verification before extraction, record materialisation,
# legacy sources without a sidecar, and every inconsistent hand-off state
# the detection script must reject (missing record, record without a root
# rock definition, buildvars disagreement, unknown, duplicate or malformed
# record keys, non-positive QA build numbers and unsupported format
# versions).
#
# The tests never touch the network. Each scenario builds its own fake
# payload or unpacked source under TEST_DIR, which the test harness removes
# when the run finishes.

SOURCE_COMMIT=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
SOURCE_SHORT_COMMIT=bbbbbbb
SOURCE_BUILD_NUMBER=42
SOURCE_VERSION=4.2.1.42
SOURCE_ACCOUNT="public.ecr.aws/jujuqabot/build-${SOURCE_SHORT_COMMIT}"
SOURCE_PAYLOAD_SHA256="$(printf '%064d' 3)"
SOURCE_TARBALL="juju-source-${SOURCE_VERSION}-${SOURCE_SHORT_COMMIT}.tar.xz"

# Absolute path of the tests/ directory, resolved when this file is sourced
# (main.sh sources suite files while its working directory is tests/).
# Scenario functions are self-contained: they call source_setup, which
# derives the repository root from here, so a single scenario invoked
# through tests/main.sh behaves like a full suite run.
SOURCE_MAIN_DIR=$(dirname "$0")
case ${SOURCE_MAIN_DIR} in
/*) ;;
*) SOURCE_MAIN_DIR="./${SOURCE_MAIN_DIR}" ;;
esac
SOURCE_MAIN_DIR=$(cd "${SOURCE_MAIN_DIR}" && pwd)

# source_setup resolves the script paths under test. It is idempotent and
# runs lazily from the fixture builders, so every scenario is
# self-contained both in full suite runs and when invoked individually.
source_setup() {
  if [ -n "${SOURCE_READY:-}" ]; then
    return 0
  fi
  SOURCE_ROOT=$(cd "${SOURCE_MAIN_DIR}/.." && pwd)
  SOURCE_MATERIALISE_SCRIPT="${SOURCE_ROOT}/jobs/ci-run/scripts/materialise-juju-build-info.sh"
  SOURCE_DETECT_SCRIPT="${SOURCE_ROOT}/jobs/ci-run/scripts/detect-operator-rock-source.sh"
  for script in "${SOURCE_MATERIALISE_SCRIPT}" "${SOURCE_DETECT_SCRIPT}"; do
    if [ ! -f "${script}" ]; then
      echo "FAIL: script not found at ${script}" >&2
      exit 1
    fi
  done
  SOURCE_READY=1
}

# source_write_sidecar <dir> <digest>: write the versioned sidecar record.
source_write_sidecar() {
  printf '%s\n' \
    "FORMAT_VERSION=1" \
    "GIT_COMMIT=${SOURCE_COMMIT}" \
    "SHORT_GIT_COMMIT=${SOURCE_SHORT_COMMIT}" \
    "JUJU_BUILD_NUMBER=${SOURCE_BUILD_NUMBER}" \
    "JUJU_VERSION=${SOURCE_VERSION}" \
    "JUJU_GOMOD_MODE=vendor" \
    "PULL_OCI_REGISTRY=${SOURCE_ACCOUNT}" \
    "GIT_TREE_STATE=archive" \
    "SOURCE_PAYLOAD_SHA256=$2" \
    >"$1/.juju-build-info"
}

# source_make_payload <scenario> <with-rock:yes|no>
#   <sidecar:valid|bad-digest|no-digest>: fake packaged payload under
#   TEST_DIR/<scenario>/ws, the job workspace. The tarball packs
#   ./src/github.com/juju/juju with a root rockcraft.yaml only when the
#   source is rock-capable; the sidecar carries the real archive digest
#   unless the scenario asks for a broken one.
source_make_payload() {
  source_setup
  local dir="${TEST_DIR}/$1"
  local src="${dir}/tree/src/github.com/juju/juju"
  mkdir -p "${src}" "${dir}/ws"
  if [ "$2" = "yes" ]; then
    printf '# minimal rockcraft definition for local testing\n' \
      >"${src}/rockcraft.yaml"
  fi
  printf 'juju source placeholder\n' >"${src}/Makefile"
  (cd "${dir}/tree" && tar cfJ "${dir}/ws/${SOURCE_TARBALL}" ./) || exit 1
  local digest
  digest=$(sha256sum "${dir}/ws/${SOURCE_TARBALL}" | cut -d ' ' -f1)
  case "$3" in
  valid) source_write_sidecar "${dir}/ws" "${digest}" ;;
  bad-digest) source_write_sidecar "${dir}/ws" "$(printf '%064d' 9)" ;;
  no-digest)
    printf '%s\n' "FORMAT_VERSION=1" "GIT_COMMIT=${SOURCE_COMMIT}" \
      "SHORT_GIT_COMMIT=${SOURCE_SHORT_COMMIT}" \
      >"${dir}/ws/.juju-build-info"
    ;;
  esac
}

# source_run_materialise <scenario> [KEY=VALUE ...]: run the materialise
# helper with CWD=WORKSPACE=<scenario>/ws, the production layout where the
# download and the extraction share the workspace.
source_run_materialise() {
  SOURCE_RC=0
  SOURCE_OUT=$(
    (
      source_scenario="$1"
      shift
      cd "${TEST_DIR}/${source_scenario}/ws" || exit 1
      export WORKSPACE="${TEST_DIR}/${source_scenario}/ws"
      export JUJU_SRC_TARBALL="${SOURCE_TARBALL}"
      # env (not a bare "$@" prefix) so that dash treats expanded
      # KEY=VALUE words as assignments rather than command names.
      env "$@" bash "${SOURCE_MATERIALISE_SCRIPT}"
    ) 2>&1
  ) || SOURCE_RC=$?
  return 0
}

# source_make_rock_source <scenario>: fresh fake unpacked source with the
# root rockcraft.yaml and a valid materialised .juju-build-info record,
# plus a scratch run directory.
source_make_rock_source() {
  source_setup
  mkdir -p "${TEST_DIR}/$1/src" "${TEST_DIR}/$1/run"
  printf '# minimal rockcraft definition for local testing\n' \
    >"${TEST_DIR}/$1/src/rockcraft.yaml"
  source_write_sidecar "${TEST_DIR}/$1/src" "${SOURCE_PAYLOAD_SHA256}"
}

# source_run_detect <scenario> [KEY=VALUE ...]: run the detection script
# with the fixed QA identity and the scenario's fake source. Per-call
# KEY=VALUE arguments override individual environment values for that run
# only. The combined output and exit code are recorded in SOURCE_OUT /
# SOURCE_RC.
source_run_detect() {
  SOURCE_RC=0
  SOURCE_OUT=$(
    (
      source_scenario="$1"
      shift
      cd "${TEST_DIR}/${source_scenario}/run" || exit 1
      export JUJU_SRC_PATH="${TEST_DIR}/${source_scenario}/src"
      export GIT_COMMIT="${SOURCE_COMMIT}"
      export SHORT_GIT_COMMIT="${SOURCE_SHORT_COMMIT}"
      export JUJU_BUILD_NUMBER="${SOURCE_BUILD_NUMBER}"
      export JUJU_VERSION="${SOURCE_VERSION}"
      export JUJU_GOMOD_MODE="vendor"
      export EXPECTED_GIT_COMMIT="${SOURCE_COMMIT}"
      # env (not a bare "$@" prefix) so that dash treats expanded
      # KEY=VALUE words as assignments rather than command names. The
      # buildvars digest is passed as an env assignment so per-call
      # overrides in "$@" win.
      env SOURCE_PAYLOAD_SHA256="${SOURCE_PAYLOAD_SHA256}" "$@" \
        bash "${SOURCE_DETECT_SCRIPT}"
    ) 2>&1
  ) || SOURCE_RC=$?
  return 0
}

source_expect_fail() {
  if [ "${SOURCE_RC}" -eq 0 ]; then
    echo "FAIL: $1: expected a nonzero exit" >&2
    printf '%s\n' "${SOURCE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  if ! printf '%s\n' "${SOURCE_OUT}" | grep -q "$2"; then
    echo "FAIL: $1: output does not mention '$2' (rc ${SOURCE_RC}):" >&2
    printf '%s\n' "${SOURCE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  echo "PASS: $1"
}

source_expect_ok() {
  if [ "${SOURCE_RC}" -ne 0 ]; then
    echo "FAIL: $1: expected success, got rc ${SOURCE_RC}:" >&2
    printf '%s\n' "${SOURCE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  if ! printf '%s\n' "${SOURCE_OUT}" | grep -q "$2"; then
    echo "FAIL: $1: output does not mention '$2':" >&2
    printf '%s\n' "${SOURCE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  echo "PASS: $1"
}

# Happy path: the sidecar digest is verified, the source is extracted and
# the record is materialised byte-for-byte at the source root.
test_source_materialise_success() {
  source_make_payload materialise-success yes valid
  source_run_materialise materialise-success
  source_expect_ok "materialise succeeds" "Materialised the verified build-info record"
  local src="${TEST_DIR}/materialise-success/ws/src/github.com/juju/juju"
  if ! cmp -s "${src}/.juju-build-info" \
    "${TEST_DIR}/materialise-success/ws/.juju-build-info"; then
    echo "FAIL: materialised record differs from the sidecar bytes" >&2
    exit 1
  fi
  echo "PASS: materialised record matches the sidecar bytes"
  if ! grep -qF "JUJU_SRC_PATH=${TEST_DIR}/materialise-success/ws/src/github.com/juju/juju" \
    "${TEST_DIR}/materialise-success/ws/juju-src.properties"; then
    echo "FAIL: juju-src.properties does not export the source path" >&2
    exit 1
  fi
  echo "PASS: juju-src.properties exports the source path"
}

# The archive digest is verified against the sidecar BEFORE extraction.
test_source_materialise_digest_mismatch() {
  source_make_payload materialise-digest-mismatch yes bad-digest
  source_run_materialise materialise-digest-mismatch
  source_expect_fail "archive digest mismatch fails before extraction" \
    "does not match the sidecar digest"
  if [ -e "${TEST_DIR}/materialise-digest-mismatch/ws/src" ]; then
    echo "FAIL: the source was extracted despite the digest mismatch" >&2
    exit 1
  fi
  echo "PASS: digest mismatch extracts nothing"
}

# A legacy payload has no sidecar: extract, export the path, no record.
test_source_materialise_legacy() {
  source_make_payload materialise-legacy no none
  source_run_materialise materialise-legacy
  source_expect_ok "legacy payload extracts without a record" "JUJU_SRC_PATH="
  if [ -e "${TEST_DIR}/materialise-legacy/ws/src/github.com/juju/juju/.juju-build-info" ]; then
    echo "FAIL: a record was materialised for a legacy payload" >&2
    exit 1
  fi
  echo "PASS: legacy payload leaves no record"
}

# A sidecar without the digest key cannot verify the archive.
test_source_materialise_malformed_sidecar() {
  source_make_payload materialise-malformed-sidecar yes no-digest
  source_run_materialise materialise-malformed-sidecar
  source_expect_fail "sidecar without SOURCE_PAYLOAD_SHA256 fails before extraction" \
    "SOURCE_PAYLOAD_SHA256"
  if [ -e "${TEST_DIR}/materialise-malformed-sidecar/ws/src" ]; then
    echo "FAIL: the source was extracted despite the malformed sidecar" >&2
    exit 1
  fi
  echo "PASS: malformed sidecar extracts nothing"
}

# A root rock definition plus a valid record is the rock-capable contract.
test_source_detect_success() {
  source_make_rock_source detect-success
  source_run_detect detect-success
  source_expect_ok "rock-capable source is detected" "OPERATOR_ROCK_ENABLED=true"
}

# A root rock definition without a materialised record fails closed.
test_source_detect_missing_record() {
  source_make_rock_source detect-missing-record
  rm -f "${TEST_DIR}/detect-missing-record/src/.juju-build-info"
  source_run_detect detect-missing-record
  source_expect_fail "root rock source without a record fails" "is missing"
}

# A record without the root rock definition is an unexpected legacy state.
test_source_detect_legacy_with_record() {
  source_setup
  mkdir -p "${TEST_DIR}/detect-legacy-record/src" "${TEST_DIR}/detect-legacy-record/run"
  source_write_sidecar "${TEST_DIR}/detect-legacy-record/src" "${SOURCE_PAYLOAD_SHA256}"
  source_run_detect detect-legacy-record
  source_expect_fail "legacy source with a record fails" "must not carry"
}

# The record must agree with the buildvars the packaging job resolved.
test_source_detect_commit_mismatch() {
  source_make_rock_source detect-commit-mismatch
  source_run_detect detect-commit-mismatch \
    GIT_COMMIT=cccccccccccccccccccccccccccccccccccccccc
  source_expect_fail "record/source commit mismatch fails" \
    "disagrees with the source payload buildvars"
}

test_source_detect_digest_mismatch() {
  source_make_rock_source detect-digest-mismatch
  source_run_detect detect-digest-mismatch \
    SOURCE_PAYLOAD_SHA256="$(printf '%064d' 8)"
  source_expect_fail "record/buildvars digest mismatch fails" \
    "disagrees with the source payload buildvars"
}

# Unknown, duplicate and malformed record keys fail closed.
test_source_detect_unknown_key() {
  source_make_rock_source detect-unknown-key
  printf '%s\n' "EXTRA_KEY=1" \
    >>"${TEST_DIR}/detect-unknown-key/src/.juju-build-info"
  source_run_detect detect-unknown-key
  source_expect_fail "unexpected record key fails" "unexpected key 'EXTRA_KEY'"
}

test_source_detect_duplicate_key() {
  source_make_rock_source detect-duplicate-key
  printf '%s\n' "GIT_COMMIT=${SOURCE_COMMIT}" \
    >>"${TEST_DIR}/detect-duplicate-key/src/.juju-build-info"
  source_run_detect detect-duplicate-key
  source_expect_fail "duplicate record key fails" "duplicate key 'GIT_COMMIT'"
}

test_source_detect_malformed_line() {
  source_make_rock_source detect-malformed-line
  printf '%s\n' "NOTAKEYVALUE" \
    >>"${TEST_DIR}/detect-malformed-line/src/.juju-build-info"
  source_run_detect detect-malformed-line
  source_expect_fail "malformed record line fails" "malformed metadata line"
}

# A QA build number must be a positive decimal value, in the record and in
# the buildvars alike.
test_source_detect_zero_build_number() {
  source_make_rock_source detect-zero-build-number
  sed -i 's/^JUJU_BUILD_NUMBER=.*/JUJU_BUILD_NUMBER=0/' \
    "${TEST_DIR}/detect-zero-build-number/src/.juju-build-info"
  source_run_detect detect-zero-build-number JUJU_BUILD_NUMBER=0
  source_expect_fail "zero QA build number fails" "not a positive decimal"
}

test_source_detect_alpha_build_number() {
  source_make_rock_source detect-alpha-build-number
  sed -i 's/^JUJU_BUILD_NUMBER=.*/JUJU_BUILD_NUMBER=abc/' \
    "${TEST_DIR}/detect-alpha-build-number/src/.juju-build-info"
  source_run_detect detect-alpha-build-number JUJU_BUILD_NUMBER=abc
  source_expect_fail "non-decimal QA build number fails" "not a positive decimal"
}

# Only FORMAT_VERSION=1 is understood.
test_source_detect_bad_format_version() {
  source_make_rock_source detect-format-version
  sed -i 's/^FORMAT_VERSION=.*/FORMAT_VERSION=2/' \
    "${TEST_DIR}/detect-format-version/src/.juju-build-info"
  source_run_detect detect-format-version
  source_expect_fail "unsupported format version fails" "unsupported FORMAT_VERSION"
}

# The parent job must pass the resolved full SHA, and the record must
# carry the same one.
test_source_detect_missing_expected_commit() {
  source_make_rock_source detect-no-expected-commit
  source_run_detect detect-no-expected-commit EXPECTED_GIT_COMMIT=
  source_expect_fail "missing expected full SHA fails" "EXPECTED_GIT_COMMIT is not set"
}

test_source_detect_expected_commit_mismatch() {
  source_make_rock_source detect-expected-mismatch
  source_run_detect detect-expected-mismatch \
    EXPECTED_GIT_COMMIT=dddddddddddddddddddddddddddddddddddddddd
  source_expect_fail "expected full SHA mismatch fails" \
    "disagrees with the parent job's expected full SHA"
}

test_operator_rock_source() {
  if [ "$(skip 'test_operator_rock_source')" ]; then
    echo "==> TEST SKIPPED: operator rock source tests"
    return
  fi

  (
    set_verbosity

    cd .. || exit

    # Scenarios are self-contained: the first one triggers source_setup,
    # which resolves the script paths under test.

    run "test_source_materialise_success"
    run "test_source_materialise_digest_mismatch"
    run "test_source_materialise_legacy"
    run "test_source_materialise_malformed_sidecar"
    run "test_source_detect_success"
    run "test_source_detect_missing_record"
    run "test_source_detect_legacy_with_record"
    run "test_source_detect_commit_mismatch"
    run "test_source_detect_digest_mismatch"
    run "test_source_detect_unknown_key"
    run "test_source_detect_duplicate_key"
    run "test_source_detect_malformed_line"
    run "test_source_detect_zero_build_number"
    run "test_source_detect_alpha_build_number"
    run "test_source_detect_bad_format_version"
    run "test_source_detect_missing_expected_commit"
    run "test_source_detect_expected_commit_mismatch"
  )
}
