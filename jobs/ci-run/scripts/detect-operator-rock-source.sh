#!/bin/bash
set -eux

# The image job can build jujud-operator as a chiselled rock or through
# the legacy Docker path. Nothing upstream says which one applies: the
# source payload is a tarball packed by package-juju-source, so it carries
# no .git and no branch name, and the buildvars describe only the Juju
# build identity. The capability signal is in the unpacked tree itself:
# a root rockcraft.yaml plus the generated .juju-build-info record that
# the source-payload builder materialises next to it after verifying the
# archive digest, so both must be validated here after unpack, before
# anything builds or trusts them.
#
# This script derives the decision and writes operator-rock.properties for
# injection:
#
# - OPERATOR_ROCK_ENABLED=true  only when the source carries both the root
#   rock definition and a valid materialised build-info record;
# - OPERATOR_ROCK_ENABLED=false for a legacy source without the root rock
#   definition, which keeps the retained Docker image path unchanged.
#
# The record is data, never sourced: it is parsed with a fixed allow-list
# and validated against the buildvars resolved by the packaging job and
# the parent job's expected full SHA. The Juju-side recipe remains the
# authority for re-validating the record during the Rockcraft build; this
# script validates the hand-off identity only.

if [ -z "${JUJU_SRC_PATH:-}" ]; then
    echo "JUJU_SRC_PATH is not set; run get-s3-source-payload first"
    exit 1
fi

rock_definition="${JUJU_SRC_PATH}/rockcraft.yaml"
rock_metadata="${JUJU_SRC_PATH}/.juju-build-info"

rock_fail() {
    echo "operator rock: $1" >&2
    exit 1
}

# require_hex40 / require_hex7 / require_hex64 reject malformed values.
require_hex40() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{40}$' || rock_fail "$2 is not a full 40-character SHA: '$1'"
}
require_hex7() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{7}$' || rock_fail "$2 is not a 7-character SHA prefix: '$1'"
}
require_hex64() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{64}$' || rock_fail "$2 is not a 64-character SHA-256 digest: '$1'"
}

if [ ! -f "${rock_definition}" ]; then
    if [ -f "${rock_metadata}" ]; then
        rock_fail "legacy source without ${rock_definition} must not carry ${rock_metadata}"
    fi
    echo "No root rock definition in the source payload; keeping the legacy operator-image path"
    echo "OPERATOR_ROCK_ENABLED=false" > operator-rock.properties
    cat operator-rock.properties
    exit 0
fi

echo "Root rock definition found; validating the materialised CI build metadata"
if [ ! -f "${rock_metadata}" ]; then
    rock_fail "rock-enabled source is missing ${rock_metadata}; the source hand-off did not materialise it"
fi

meta_format_version=
meta_git_commit=
meta_short_git_commit=
meta_build_number=
meta_juju_version=
meta_gomod_mode=
meta_pull_oci_registry=
meta_git_tree_state=
meta_payload_sha256=
meta_seen_keys=
while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in
        '' | '#'*) continue ;;
    esac
    case "${line}" in
        *=*) ;;
        *) rock_fail "malformed metadata line '${line}'" ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case " ${meta_seen_keys} " in
        *" ${key} "*) rock_fail "duplicate key '${key}' in ${rock_metadata}" ;;
    esac
    meta_seen_keys="${meta_seen_keys}${meta_seen_keys:+ }${key}"
    case "${key}" in
        FORMAT_VERSION) meta_format_version="${value}" ;;
        GIT_COMMIT) meta_git_commit="${value}" ;;
        SHORT_GIT_COMMIT) meta_short_git_commit="${value}" ;;
        JUJU_BUILD_NUMBER) meta_build_number="${value}" ;;
        JUJU_VERSION) meta_juju_version="${value}" ;;
        JUJU_GOMOD_MODE) meta_gomod_mode="${value}" ;;
        PULL_OCI_REGISTRY) meta_pull_oci_registry="${value}" ;;
        GIT_TREE_STATE) meta_git_tree_state="${value}" ;;
        SOURCE_PAYLOAD_SHA256) meta_payload_sha256="${value}" ;;
        *) rock_fail "unexpected key '${key}' in ${rock_metadata}" ;;
    esac
done < "${rock_metadata}"

for key in FORMAT_VERSION GIT_COMMIT SHORT_GIT_COMMIT JUJU_BUILD_NUMBER \
    JUJU_VERSION JUJU_GOMOD_MODE PULL_OCI_REGISTRY GIT_TREE_STATE \
    SOURCE_PAYLOAD_SHA256; do
    case " ${meta_seen_keys} " in
        *" ${key} "*) ;;
        *) rock_fail "missing key '${key}' in ${rock_metadata}" ;;
    esac
done

[ "${meta_format_version}" = "1" ] \
    || rock_fail "unsupported FORMAT_VERSION '${meta_format_version}'; expected 1"
require_hex40 "${meta_git_commit}" "GIT_COMMIT"
require_hex7 "${meta_short_git_commit}" "SHORT_GIT_COMMIT"
[ "${meta_short_git_commit}" = "$(printf '%s' "${meta_git_commit}" | cut -c1-7)" ] \
    || rock_fail "SHORT_GIT_COMMIT does not prefix GIT_COMMIT"
case "${meta_build_number}" in
    '' | *[!0-9]* | 0) rock_fail "JUJU_BUILD_NUMBER is not a positive decimal number: '${meta_build_number}'" ;;
esac
case "${meta_gomod_mode}" in
    vendor | readonly) ;;
    *) rock_fail "JUJU_GOMOD_MODE is not a known module mode: '${meta_gomod_mode}'" ;;
esac
case "${meta_pull_oci_registry}" in
    '' | /* | */ | *//* | *[!A-Za-z0-9._/-]*)
        rock_fail "PULL_OCI_REGISTRY is not a valid image namespace: '${meta_pull_oci_registry}'"
        ;;
    */*) ;;
    *) rock_fail "PULL_OCI_REGISTRY is not a namespaced image path: '${meta_pull_oci_registry}'" ;;
esac
[ "${meta_git_tree_state}" = "archive" ] \
    || rock_fail "GIT_TREE_STATE must be 'archive' for a source tarball, got '${meta_git_tree_state}'"
require_hex64 "${meta_payload_sha256}" "SOURCE_PAYLOAD_SHA256"

# The metadata must agree with the buildvars the packaging job resolved and
# with the full SHA the parent ci-build-juju job expects. The payload digest
# travels in both channels: the record carries the verified archive digest
# and the buildvars carry the value the packaging job recorded.
for pair in \
    "GIT_COMMIT:${meta_git_commit}:${GIT_COMMIT:-}" \
    "SHORT_GIT_COMMIT:${meta_short_git_commit}:${SHORT_GIT_COMMIT:-}" \
    "JUJU_BUILD_NUMBER:${meta_build_number}:${JUJU_BUILD_NUMBER:-}" \
    "JUJU_VERSION:${meta_juju_version}:${JUJU_VERSION:-}" \
    "JUJU_GOMOD_MODE:${meta_gomod_mode}:${JUJU_GOMOD_MODE:-}" \
    "SOURCE_PAYLOAD_SHA256:${meta_payload_sha256}:${SOURCE_PAYLOAD_SHA256:-}"; do
    key="${pair%%:*}"
    rest="${pair#*:}"
    meta_value="${rest%%:*}"
    buildvars_value="${rest#*:}"
    [ "${meta_value}" = "${buildvars_value}" ] \
        || rock_fail "metadata ${key} '${meta_value}' disagrees with the source payload buildvars '${buildvars_value}'"
done

if [ -n "${EXPECTED_GIT_COMMIT:-}" ]; then
    require_hex40 "${EXPECTED_GIT_COMMIT}" "EXPECTED_GIT_COMMIT"
    [ "${meta_git_commit}" = "${EXPECTED_GIT_COMMIT}" ] \
        || rock_fail "metadata GIT_COMMIT '${meta_git_commit}' disagrees with the parent job's expected full SHA '${EXPECTED_GIT_COMMIT}'"
else
    rock_fail "EXPECTED_GIT_COMMIT is not set; the parent job must pass the resolved full SHA"
fi

echo "Rock-enabled source with valid CI build metadata"
echo "OPERATOR_ROCK_ENABLED=true" > operator-rock.properties
cat operator-rock.properties
