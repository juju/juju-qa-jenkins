#!/bin/bash
set -eux

# Promote the digest which verify-operator-rock runtime-checked before this
# job loaded cloud credentials. No mutable staging tag is read on this path:
# every inspection and copy uses the immutable digest-qualified reference.

rock_fail() {
    echo "operator rock: $1" >&2
    exit 1
}

require_hex40() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{40}$' || rock_fail "$2 is not a full 40-character SHA: '$1'"
}
require_hex7() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{7}$' || rock_fail "$2 is not a 7-character SHA prefix: '$1'"
}
require_digest() {
    printf '%s' "$1" | grep -qE '^sha256:[0-9a-f]{64}$' || rock_fail "$2 is not a sha256 manifest digest: '$1'"
}

require_hex40 "${EXPECTED_GIT_COMMIT:-}" "EXPECTED_GIT_COMMIT"
require_hex7 "${SHORT_GIT_COMMIT:-}" "SHORT_GIT_COMMIT"
[ "${GIT_COMMIT:-}" = "${EXPECTED_GIT_COMMIT}" ] \
    || rock_fail "source payload GIT_COMMIT disagrees with the parent job's expected full SHA"
require_digest "${VERIFIED_OPERATOR_ROCK_DIGEST:-}" "VERIFIED_OPERATOR_ROCK_DIGEST"
[ "${VERIFIED_OPERATOR_ROCK_GIT_COMMIT:-}" = "${GIT_COMMIT}" ] \
    || rock_fail "runtime-verified rock commit disagrees with the source payload"
[ "${VERIFIED_OPERATOR_ROCK_JUJU_VERSION:-}" = "${JUJU_VERSION:-}" ] \
    || rock_fail "runtime-verified rock version disagrees with the source payload"

# The promotion runs in the same workspace that detected and verified the
# source: the root rock definition and the materialised build-info record
# must still agree with the payload identity promoted here.
if [ -z "${JUJU_SRC_PATH:-}" ]; then
    rock_fail "JUJU_SRC_PATH is not set; run get-s3-source-payload first"
fi
rock_definition="${JUJU_SRC_PATH}/rockcraft.yaml"
rock_metadata="${JUJU_SRC_PATH}/.juju-build-info"
[ -f "${rock_definition}" ] \
    || rock_fail "missing ${rock_definition}; the workspace source is not rock-capable"
[ -f "${rock_metadata}" ] \
    || rock_fail "missing ${rock_metadata}; the source hand-off did not materialise the build-info record"
grep -qx "GIT_COMMIT=${GIT_COMMIT}" "${rock_metadata}" \
    || rock_fail "materialised build info GIT_COMMIT disagrees with the source payload"
grep -qx "JUJU_VERSION=${JUJU_VERSION}" "${rock_metadata}" \
    || rock_fail "materialised build info JUJU_VERSION disagrees with the source payload"

if ! command -v jq >/dev/null 2>&1; then
    sudo apt-get install -y jq
fi
if ! command -v skopeo >/dev/null 2>&1; then
    sudo apt-get install -y skopeo
fi

account="public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}"
[ "${PUSH_OCI_REGISTRY:-}" = "${account}" ] \
    || rock_fail "PUSH_OCI_REGISTRY '${PUSH_OCI_REGISTRY:-}' disagrees with the QA repository '${account}'"

source_ref="docker://${account}/jujud-operator@${VERIFIED_OPERATOR_ROCK_DIGEST}"
final_ref="${account}/jujud-operator:${JUJU_VERSION}"

image_digest() {
    skopeo inspect "$1" | jq -r '.Digest'
}

require_single_amd64_image() {
    local image="$1" media arch os version_label
    media="$(skopeo inspect --raw "${image}" | jq -r '.mediaType')"
    case "${media}" in
        application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json) ;;
        *) rock_fail "${image}: media type '${media}' is not a single image manifest" ;;
    esac
    arch="$(skopeo inspect --config "${image}" | jq -r '.architecture')"
    os="$(skopeo inspect --config "${image}" | jq -r '.os')"
    [ "${os}/${arch}" = "linux/amd64" ] \
        || rock_fail "${image}: config platform is ${os}/${arch}, expected linux/amd64"
    version_label="$(skopeo inspect --config "${image}" | jq -r '.config.Labels."org.opencontainers.image.version"')"
    [ "${version_label}" = "${JUJU_VERSION}" ] \
        || rock_fail "${image}: OCI version label '${version_label}' does not equal JUJU_VERSION '${JUJU_VERSION}'"
}

# This proves that the exact runtime-verified manifest still exists. It does
# not inspect the mutable staging tag, which may be moved independently.
source_digest="$(image_digest "${source_ref}")"
[ "${source_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ] \
    || rock_fail "runtime-verified digest ${VERIFIED_OPERATOR_ROCK_DIGEST} resolved as ${source_digest}"
require_single_amd64_image "${source_ref}"

inspect_err="$(mktemp)"
if skopeo inspect "docker://${final_ref}" >/dev/null 2>"${inspect_err}"; then
    final_digest="$(image_digest "docker://${final_ref}")"
    require_single_amd64_image "docker://${final_ref}"
    if [ "${final_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ]; then
        echo "Final tag ${final_ref} already carries the verified digest; idempotent retry"
        rm -f "${inspect_err}"
        exit 0
    fi
    rm -f "${inspect_err}"
    rock_fail "final tag ${final_ref} exists with digest ${final_digest}; refusing to overwrite"
fi
if ! grep -qi "manifest unknown\|name unknown\|not found\|404" "${inspect_err}"; then
    cat "${inspect_err}" >&2
    rm -f "${inspect_err}"
    rock_fail "unable to determine whether final tag ${final_ref} exists"
fi
rm -f "${inspect_err}"

skopeo copy --preserve-digests "${source_ref}" "docker://${final_ref}"

# Preserve-digests prevents conversion; keep this readback as a guard against
# a registry-side or concurrent mutation after copy.
final_digest="$(image_digest "docker://${final_ref}")"
[ "${final_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ] \
    || rock_fail "promoted final tag digest ${final_digest} differs from verified digest ${VERIFIED_OPERATOR_ROCK_DIGEST}"
require_single_amd64_image "docker://${final_ref}"
echo "Promoted ${final_ref} at verified digest ${final_digest}"
