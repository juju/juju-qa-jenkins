# Offline tests for the QA operator-rock promotion gate in
# jobs/ci-run/scripts/promote-operator-rock.sh. A stub skopeo, backed by a
# file-based fake registry, exercises every branch of the promotion
# contract without contacting public.ecr.aws and without pushing anything
# to a real repository: missing staging tags, manifest lists, wrong
# architectures and version labels, digest-pinned promotion, idempotent
# retries, conflicting final tags and post-copy digest mutation.
#
# The tests never touch the network. Setup places a stub named 'skopeo'
# first on PATH, so the promotion script calls the stub instead of the
# real binary; the stub reads and records operations against a fake
# registry stored under TEST_DIR, which the test harness removes when the
# run finishes.

OPERATOR_ROCK_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OPERATOR_ROCK_SHORT_COMMIT=aaaaaaa
OPERATOR_ROCK_BUILD_NUMBER=42
OPERATOR_ROCK_VERSION=4.2.1.42
OPERATOR_ROCK_ACCOUNT="public.ecr.aws/jujuqabot/build-${OPERATOR_ROCK_SHORT_COMMIT}"
OPERATOR_ROCK_STAGING_TAG="qa-${OPERATOR_ROCK_VERSION}-${OPERATOR_ROCK_COMMIT}-amd64"
OPERATOR_ROCK_FINAL_TAG="${OPERATOR_ROCK_VERSION}"
OPERATOR_ROCK_DIGEST_MAIN="sha256:$(printf '%064d' 0)"
OPERATOR_ROCK_DIGEST_OTHER="sha256:$(printf '%064d' 1)"
OPERATOR_ROCK_PAYLOAD_SHA256="$(printf '%064d' 2)"
OPERATOR_ROCK_MEDIA_MANIFEST="application/vnd.oci.image.manifest.v1+json"
OPERATOR_ROCK_MEDIA_LIST="application/vnd.oci.image.index.v1+json"

# Absolute path of the tests/ directory, resolved when this file is sourced
# (main.sh sources suite files while its working directory is tests/).
# dirname($0) can be relative, and a bare relative operand would make cd
# consult CDPATH, so relative forms get a './' prefix first. Scenario
# functions are self-contained: they call operator_rock_setup, which
# derives the repository root from here, so a single scenario invoked
# through tests/main.sh behaves like a full suite run.
OPERATOR_ROCK_MAIN_DIR=$(dirname "$0")
case ${OPERATOR_ROCK_MAIN_DIR} in
/*) ;;
*) OPERATOR_ROCK_MAIN_DIR="./${OPERATOR_ROCK_MAIN_DIR}" ;;
esac
OPERATOR_ROCK_MAIN_DIR=$(cd "${OPERATOR_ROCK_MAIN_DIR}" && pwd)

# operator_rock_setup prepares what the scenario functions need: the
# promote-script path and the offline skopeo stub. It is idempotent and
# runs lazily from operator_rock_make_source, so every scenario is
# self-contained both in full suite runs and when invoked individually.
operator_rock_setup() {
  if [ -n "${OPERATOR_ROCK_READY:-}" ]; then
    return 0
  fi
  OPERATOR_ROCK_ROOT=$(cd "${OPERATOR_ROCK_MAIN_DIR}/.." && pwd)
  OPERATOR_ROCK_PROMOTE_SCRIPT="${OPERATOR_ROCK_ROOT}/jobs/ci-run/scripts/promote-operator-rock.sh"
  if [ ! -f "${OPERATOR_ROCK_PROMOTE_SCRIPT}" ]; then
    echo "FAIL: promote script not found at ${OPERATOR_ROCK_PROMOTE_SCRIPT}" >&2
    exit 1
  fi
  # The promotion script resolves skopeo from PATH after prepending
  # /snap/bin; a real snap skopeo there would shadow the offline stub and
  # reach the network. The suite entry skips in that case; a direct
  # single-scenario invocation skips here instead.
  if [ -e /snap/bin/skopeo ]; then
    echo "==> TEST SKIPPED: /snap/bin/skopeo would shadow the offline stub"
    exit 0
  fi
  OPERATOR_ROCK_STUB_DIR=$(mktemp -d "${TEST_DIR}/operator-rock-stub.XXX")
  operator_rock_make_skopeo_stub
  OPERATOR_ROCK_READY=1
}

# operator_rock_make_source <scenario>: fresh fake rock-capable source tree
# with the root rockcraft.yaml and the materialised root .juju-build-info
# record under TEST_DIR/<scenario>/src, plus a scratch run directory.
operator_rock_make_source() {
  operator_rock_setup
  mkdir -p "${TEST_DIR}/$1/src" "${TEST_DIR}/$1/run"
  printf '# minimal rockcraft definition for local testing\n' \
    >"${TEST_DIR}/$1/src/rockcraft.yaml"
  printf '%s\n' \
    "FORMAT_VERSION=1" \
    "GIT_COMMIT=${OPERATOR_ROCK_COMMIT}" \
    "SHORT_GIT_COMMIT=${OPERATOR_ROCK_SHORT_COMMIT}" \
    "JUJU_BUILD_NUMBER=${OPERATOR_ROCK_BUILD_NUMBER}" \
    "JUJU_VERSION=${OPERATOR_ROCK_VERSION}" \
    "JUJU_GOMOD_MODE=vendor" \
    "PULL_OCI_REGISTRY=${OPERATOR_ROCK_ACCOUNT}" \
    "GIT_TREE_STATE=archive" \
    "SOURCE_PAYLOAD_SHA256=${OPERATOR_ROCK_PAYLOAD_SHA256}" \
    >"${TEST_DIR}/$1/src/.juju-build-info"
}

# operator_rock_seed_tag <scenario> <tag> <digest> <media-type> <architecture>
# <version>: publish one "image" in the scenario's fake registry.
operator_rock_seed_tag() {
  mkdir -p "${TEST_DIR}/$1/reg/tags"
  jq -n \
    --arg digest "$3" \
    --arg mediaType "$4" \
    --arg architecture "$5" \
    --arg os "linux" \
    --arg version "$6" \
    '{Digest: $digest, MediaType: $mediaType, Architecture: $architecture, Os: $os, Version: $version}' \
    >"${TEST_DIR}/$1/reg/tags/$2.json"
}

# operator_rock_run_promote <scenario> [KEY=VALUE ...]: run the promotion
# script with the fixed QA identity, the stub skopeo first on PATH and the
# scenario's fake registry. Per-call KEY=VALUE arguments override individual
# environment values for that run only. The combined output and exit code
# are recorded in OPERATOR_ROCK_PROMOTE_OUT / OPERATOR_ROCK_PROMOTE_RC.
operator_rock_run_promote() {
  OPERATOR_ROCK_PROMOTE_RC=0
  OPERATOR_ROCK_PROMOTE_OUT=$(
    (
      operator_rock_scenario="$1"
      shift
      cd "${TEST_DIR}/${operator_rock_scenario}/run" || exit 1
      export PATH="${OPERATOR_ROCK_STUB_DIR}:${PATH}"
      export FAKE_REG_DIR="${TEST_DIR}/${operator_rock_scenario}/reg"
      export GIT_COMMIT="${OPERATOR_ROCK_COMMIT}"
      export SHORT_GIT_COMMIT="${OPERATOR_ROCK_SHORT_COMMIT}"
      export JUJU_VERSION="${OPERATOR_ROCK_VERSION}"
      export EXPECTED_GIT_COMMIT="${OPERATOR_ROCK_COMMIT}"
      export PUSH_OCI_REGISTRY="${OPERATOR_ROCK_ACCOUNT}"
      export VERIFIED_OPERATOR_ROCK_DIGEST="${OPERATOR_ROCK_DIGEST_MAIN}"
      export VERIFIED_OPERATOR_ROCK_GIT_COMMIT="${OPERATOR_ROCK_COMMIT}"
      export VERIFIED_OPERATOR_ROCK_JUJU_VERSION="${OPERATOR_ROCK_VERSION}"
      export JUJU_SRC_PATH="${TEST_DIR}/${operator_rock_scenario}/src"
      # env (not a bare "$@" prefix) so that dash treats expanded
      # KEY=VALUE words as assignments rather than command names.
      env "$@" bash "${OPERATOR_ROCK_PROMOTE_SCRIPT}"
    ) 2>&1
  ) || OPERATOR_ROCK_PROMOTE_RC=$?
  return 0
}

operator_rock_expect_fail() {
  if [ "${OPERATOR_ROCK_PROMOTE_RC}" -eq 0 ]; then
    echo "FAIL: $1: expected a nonzero exit" >&2
    printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  if ! printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | grep -q "$2"; then
    echo "FAIL: $1: output does not mention '$2' (rc ${OPERATOR_ROCK_PROMOTE_RC}):" >&2
    printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  echo "PASS: $1"
}

operator_rock_expect_ok() {
  if [ "${OPERATOR_ROCK_PROMOTE_RC}" -ne 0 ]; then
    echo "FAIL: $1: expected success, got rc ${OPERATOR_ROCK_PROMOTE_RC}:" >&2
    printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  if ! printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | grep -q "$2"; then
    echo "FAIL: $1: output does not mention '$2':" >&2
    printf '%s\n' "${OPERATOR_ROCK_PROMOTE_OUT}" | tail -n 6 >&2
    exit 1
  fi
  echo "PASS: $1"
}

# A missing runtime-verified digest must fail before any mutation.
test_promote_missing_verified_digest() {
  operator_rock_make_source missing-staging
  operator_rock_run_promote missing-staging
  operator_rock_expect_fail "missing staging tag fails before mutation" \
    "manifest unknown"
}

# A staging manifest list is never acceptable for the QA tag.
test_promote_staging_manifest_list() {
  operator_rock_make_source staging-manifest-list
  operator_rock_seed_tag staging-manifest-list "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_LIST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote staging-manifest-list
  operator_rock_expect_fail "staging manifest list is rejected" \
    "not a single image manifest"
}

# The staging image must be linux/amd64.
test_promote_staging_wrong_arch() {
  operator_rock_make_source staging-wrong-arch
  operator_rock_seed_tag staging-wrong-arch "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" arm64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote staging-wrong-arch
  operator_rock_expect_fail "wrong staging architecture is rejected" \
    "config platform is linux/arm64"
}

# The staging OCI version label must equal JUJU_VERSION.
test_promote_staging_wrong_version() {
  operator_rock_make_source staging-wrong-version
  operator_rock_seed_tag staging-wrong-version "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "3.6.1.0"
  operator_rock_run_promote staging-wrong-version
  operator_rock_expect_fail "wrong staging version label is rejected" \
    "does not equal JUJU_VERSION"
}

# Happy path: verify the staging image, copy its digest to the final tag
# and re-verify the promoted tag.
test_promote_success() {
  operator_rock_make_source promote-success
  operator_rock_seed_tag promote-success "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote promote-success
  operator_rock_expect_ok "digest-pinned promotion succeeds" "Promoted"
  if ! jq -r '.Digest' \
    "${TEST_DIR}/promote-success/reg/tags/${OPERATOR_ROCK_FINAL_TAG}.json" 2>/dev/null |
    grep -qx "${OPERATOR_ROCK_DIGEST_MAIN}"; then
    echo "FAIL: promoted final tag does not carry the staging digest" >&2
    exit 1
  fi
  echo "PASS: final tag carries the staging digest"
  if [ ! -s "${TEST_DIR}/promote-success/reg/copies.log" ]; then
    echo "FAIL: the digest-pinned copy was not performed" >&2
    exit 1
  fi
  echo "PASS: the digest-pinned copy was performed"
  if ! grep -qF "preserve=1 docker://${OPERATOR_ROCK_ACCOUNT}/jujud-operator@${OPERATOR_ROCK_DIGEST_MAIN}" \
    "${TEST_DIR}/promote-success/reg/copies.log"; then
    echo "FAIL: promotion did not copy the verified digest with --preserve-digests" >&2
    exit 1
  fi
  echo "PASS: promotion copies the verified digest with preservation enabled"
}

# An exact retry succeeds without mutation: the final tag already carries
# the verified staging digest and no copy is performed.
test_promote_idempotent_retry() {
  operator_rock_make_source idempotent-retry
  operator_rock_seed_tag idempotent-retry "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_seed_tag idempotent-retry "${OPERATOR_ROCK_FINAL_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote idempotent-retry
  operator_rock_expect_ok "exact retry is idempotent" "idempotent retry"
  if [ -s "${TEST_DIR}/idempotent-retry/reg/copies.log" ]; then
    echo "FAIL: idempotent retry performed a copy" >&2
    exit 1
  fi
  echo "PASS: idempotent retry performs no copy"
}

# A conflicting final digest must fail without overwrite, append or delete.
test_promote_final_digest_conflict() {
  operator_rock_make_source final-digest-conflict
  operator_rock_seed_tag final-digest-conflict "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_seed_tag final-digest-conflict "${OPERATOR_ROCK_FINAL_TAG}" \
    "${OPERATOR_ROCK_DIGEST_OTHER}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote final-digest-conflict
  operator_rock_expect_fail "conflicting final digest is rejected" \
    "refusing to overwrite"
  if [ -e "${TEST_DIR}/final-digest-conflict/reg/copies.log" ]; then
    echo "FAIL: a copy was attempted despite the conflicting final tag" >&2
    exit 1
  fi
  echo "PASS: conflicting final tag triggers no copy"
}

# An existing final tag that is a manifest list must fail.
test_promote_final_manifest_list() {
  operator_rock_make_source final-manifest-list
  operator_rock_seed_tag final-manifest-list "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_seed_tag final-manifest-list "${OPERATOR_ROCK_FINAL_TAG}" \
    "${OPERATOR_ROCK_DIGEST_OTHER}" "${OPERATOR_ROCK_MEDIA_LIST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote final-manifest-list
  operator_rock_expect_fail "final manifest list is rejected" \
    "not a single image manifest"
}

# If the copy mutated the digest, the promoted tag must be re-verified and
# the promotion must fail.
test_promote_copy_mutation() {
  operator_rock_make_source copy-mutated-digest
  operator_rock_seed_tag copy-mutated-digest "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote copy-mutated-digest FAKE_SKOPEO_MODE=corrupt-copy
  operator_rock_expect_fail "post-copy digest mutation is caught" \
    "promoted final tag digest"
}

# The mutable staging tag is deliberately different from the digest handed off
# by the runtime verifier. Promotion must ignore that tag and publish only the
# verified digest.
test_promote_moved_staging_tag() {
  operator_rock_make_source moved-staging-tag
  operator_rock_seed_tag moved-staging-tag "verified-copy" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_seed_tag moved-staging-tag "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_OTHER}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote moved-staging-tag
  operator_rock_expect_ok "moved staging tag cannot change promotion" "Promoted"
  if ! jq -r '.Digest' "${TEST_DIR}/moved-staging-tag/reg/tags/${OPERATOR_ROCK_FINAL_TAG}.json" |
    grep -qx "${OPERATOR_ROCK_DIGEST_MAIN}"; then
    echo "FAIL: promotion used the mutable staging tag instead of the verified digest" >&2
    exit 1
  fi
  echo "PASS: promotion ignores the moved staging tag"
}

# A destination that cannot preserve the digest must fail before it writes the
# final tag; the post-copy readback remains covered separately above.
test_promote_rejected_digest_conversion() {
  operator_rock_make_source rejected-digest-conversion
  operator_rock_seed_tag rejected-digest-conversion "${OPERATOR_ROCK_STAGING_TAG}" \
    "${OPERATOR_ROCK_DIGEST_MAIN}" "${OPERATOR_ROCK_MEDIA_MANIFEST}" amd64 \
    "${OPERATOR_ROCK_VERSION}"
  operator_rock_run_promote rejected-digest-conversion FAKE_SKOPEO_MODE=reject-digest-conversion
  operator_rock_expect_fail "digest conversion is rejected before final-tag write" \
    "digest preservation rejected"
  if [ -e "${TEST_DIR}/rejected-digest-conversion/reg/tags/${OPERATOR_ROCK_FINAL_TAG}.json" ]; then
    echo "FAIL: rejected digest conversion created the final tag" >&2
    exit 1
  fi
  echo "PASS: rejected digest conversion leaves no final tag"
}

# operator_rock_make_skopeo_stub writes the offline skopeo stub: a
# file-based fake registry whose tags live as JSON files under
# $FAKE_REG_DIR/tags. FAKE_SKOPEO_MODE=corrupt-copy makes the stub write a
# different digest at the copy destination, to exercise the post-copy
# digest re-verification.
operator_rock_make_skopeo_stub() {
  cat <<'EOF' >"${OPERATOR_ROCK_STUB_DIR}/skopeo"
#!/bin/bash
set -u

STATE_DIR=${FAKE_REG_DIR:?FAKE_REG_DIR must point at the fake registry state dir}
MODE=${FAKE_SKOPEO_MODE:-normal}
CORRUPT_DIGEST=${FAKE_CORRUPT_DIGEST:-sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff}
TAGS_DIR="$STATE_DIR/tags"

die() {
    echo "FATA[0000] $*" >&2
    exit 1
}

usage() {
    echo "usage: skopeo inspect [--raw|--config] docker://<ref>" >&2
    echo "       skopeo copy docker://<src> docker://<dst>" >&2
    exit 2
}

find_by_digest() {
    digest="$1"
    for tag_file in "$TAGS_DIR"/*.json; do
        [ -f "$tag_file" ] || continue
        file_digest=$(jq -r '.Digest' "$tag_file" 2>/dev/null)
        if [ "$file_digest" = "$digest" ]; then
            echo "$tag_file"
            return 0
        fi
    done
    return 1
}

[ $# -ge 1 ] || usage
cmd="$1"
shift

case "$cmd" in
inspect)
    raw=0
    config=0
    ref=
    for arg in "$@"; do
        case "$arg" in
            --raw) raw=1 ;;
            --config) config=1 ;;
            docker://*) ref="$arg" ;;
        esac
    done
    [ -n "$ref" ] || die "no docker:// reference given"
    last="${ref#docker://}"
    last="${last##*/}"
    case "$last" in
        *@*)
            digest="${last#*@}"
            file=$(find_by_digest "$digest") \
                || die "manifest unknown: digest $digest not present in the fake registry"
            ;;
        *)
            tag="${last#*:}"
            file="$TAGS_DIR/$tag.json"
            [ -f "$file" ] || die "manifest unknown: tag $tag not present in the fake registry"
            ;;
    esac
    if [ "$raw" = 1 ]; then
        jq -c '{mediaType: .MediaType}' "$file"
        exit 0
    fi
    if [ "$config" = 1 ]; then
        jq -c '{architecture: .Architecture, os: .Os, config: {Labels: {"org.opencontainers.image.version": .Version}}}' "$file"
        exit 0
    fi
    jq -c '{Digest: .Digest}' "$file"
    ;;
copy)
    src=
    dst=
    preserve=0
    for arg in "$@"; do
        case "$arg" in
            --preserve-digests) preserve=1 ;;
            docker://*)
                if [ -z "$src" ]; then src="$arg"; else dst="$arg"; fi
                ;;
        esac
    done
    [ -n "$src" ] && [ -n "$dst" ] || die "copy needs a source and a destination reference"
    if [ "$MODE" = reject-digest-conversion ] && [ "$preserve" != 1 ]; then
        die "copy must use --preserve-digests"
    fi
    if [ "$MODE" = reject-digest-conversion ]; then
        die "digest preservation rejected"
    fi
    src_last="${src#docker://}"
    src_last="${src_last##*/}"
    case "$src_last" in
        *@*)
            src_digest="${src_last#*@}"
            src_file=$(find_by_digest "$src_digest") \
                || die "manifest unknown: source digest $src_digest not present in the fake registry"
            ;;
        *)
            src_tag="${src_last#*:}"
            src_file="$TAGS_DIR/$src_tag.json"
            [ -f "$src_file" ] || die "manifest unknown: source tag $src_tag not present in the fake registry"
            ;;
    esac
    dst_last="${dst#docker://}"
    dst_last="${dst_last##*/}"
    dst_tag="${dst_last#*:}"
    [ -n "$dst_tag" ] || die "cannot derive a destination tag from '$dst'"
    mkdir -p "$TAGS_DIR"
    cp "$src_file" "$TAGS_DIR/$dst_tag.json"
    if [ "$MODE" = corrupt-copy ]; then
        jq --arg d "$CORRUPT_DIGEST" '.Digest = $d' "$TAGS_DIR/$dst_tag.json" \
            > "$TAGS_DIR/$dst_tag.json.new" \
            && mv "$TAGS_DIR/$dst_tag.json.new" "$TAGS_DIR/$dst_tag.json"
    fi
    mkdir -p "$STATE_DIR"
    echo "fake-skopeo: copied preserve=$preserve $src -> $dst" >> "$STATE_DIR/copies.log"
    ;;
*)
    usage
    ;;
esac
EOF
  chmod +x "${OPERATOR_ROCK_STUB_DIR}/skopeo"
}

test_operator_rock_promotion() {
  if [ "$(skip 'test_operator_rock_promotion')" ]; then
    echo "==> TEST SKIPPED: operator rock promotion tests"
    return
  fi

  # The promotion script resolves skopeo from PATH after prepending
  # /snap/bin; a real snap skopeo there would shadow the offline stub and
  # reach the network, so skip rather than risk it.
  if [ -e /snap/bin/skopeo ]; then
    echo "==> TEST SKIPPED: /snap/bin/skopeo would shadow the offline stub"
    return
  fi

  (
    set_verbosity

    cd .. || exit

    # Scenarios are self-contained: the first one triggers
    # operator_rock_setup, which prepares the promote-script path and
    # the offline skopeo stub.

    run "test_promote_missing_verified_digest"
    run "test_promote_staging_manifest_list"
    run "test_promote_staging_wrong_arch"
    run "test_promote_staging_wrong_version"
    run "test_promote_success"
    run "test_promote_idempotent_retry"
    run "test_promote_final_digest_conflict"
    run "test_promote_final_manifest_list"
    run "test_promote_copy_mutation"
    run "test_promote_moved_staging_tag"
    run "test_promote_rejected_digest_conversion"
  )
}
