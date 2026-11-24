#!/bin/bash
set -eux

# The amd64 rock builder publishes jujud-operator under a per-commit
# staging tag, but QA machines pull the image by the final build-qualified
# tag named after the Juju version. Publishing that final tag is the last
# step of the pipeline, so this script is the gate: it verifies the
# staging image, then copies its exact manifest digest onto the final tag
# with skopeo, so the final tag always carries the bytes the amd64 builder
# produced — never a rebuild or a manifest list. The source payload is
# needed only to validate the build metadata: no binaries are downloaded
# or built here, and Docker is never installed or used.
#
# Expected pre-requisites:
# - get-s3-source-payload unpacked the source and injected its buildvars;
# - detect-operator-rock-source validated the generated CI metadata;
# - ensure-aws-credentials and snippet_setup_ecr_public provided the QA ECR
#   Public credentials, repository and support images.

cd "${JUJU_SRC_PATH}"

# ---------------------------------------------------------------------------
# Source-identity validation
# ---------------------------------------------------------------------------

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

require_hex40 "${EXPECTED_GIT_COMMIT:-}" "EXPECTED_GIT_COMMIT"
require_hex7 "${SHORT_GIT_COMMIT:-}" "SHORT_GIT_COMMIT"
[ "${GIT_COMMIT:-}" = "${EXPECTED_GIT_COMMIT}" ] \
    || rock_fail "source payload buildvars GIT_COMMIT '${GIT_COMMIT:-}' disagrees with the parent job's expected full SHA '${EXPECTED_GIT_COMMIT}'"

meta="${JUJU_SRC_PATH}/rocks/jujud-operator/.ci-build-info"
[ -f "${meta}" ] || rock_fail "missing ${meta}; package-juju-source did not generate it"

meta_git_commit=
meta_juju_version=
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
    case "${key}" in
        GIT_COMMIT) meta_git_commit="${value}" ;;
        JUJU_VERSION) meta_juju_version="${value}" ;;
        # Other keys are validated by detect-operator-rock-source; the
        # promotion contract only needs the source identity and version.
        *) ;;
    esac
done < "${meta}"

[ "${meta_git_commit}" = "${GIT_COMMIT}" ] \
    || rock_fail "metadata GIT_COMMIT '${meta_git_commit}' disagrees with the source payload buildvars '${GIT_COMMIT}'"
[ "${meta_juju_version}" = "${JUJU_VERSION:-}" ] \
    || rock_fail "metadata JUJU_VERSION '${meta_juju_version}' disagrees with the source payload buildvars '${JUJU_VERSION:-}'"

# ---------------------------------------------------------------------------
# Tools and QA registry
# ---------------------------------------------------------------------------

export PATH="/snap/bin:${PATH}"

if ! command -v jq >/dev/null 2>&1; then
    sudo apt-get install -y jq
fi
SKOPEO_BIN="skopeo"
if ! command -v "${SKOPEO_BIN}" >/dev/null 2>&1; then
    sudo apt-get install -y skopeo
fi

account="public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}"
if [ -z "${PUSH_OCI_REGISTRY:-}" ] || [ "${PUSH_OCI_REGISTRY}" != "${account}" ]; then
    rock_fail "PUSH_OCI_REGISTRY '${PUSH_OCI_REGISTRY:-}' disagrees with the QA repository '${account}'"
fi

# ---------------------------------------------------------------------------
# Digest-pinned promotion
# ---------------------------------------------------------------------------

staging_ref="${account}/jujud-operator:qa-${JUJU_VERSION}-${GIT_COMMIT}-amd64"
final_ref="${account}/jujud-operator:${JUJU_VERSION}"
echo "Promoting the verified staging image to ${final_ref}"

# image_digest echoes the manifest digest of one transport-prefixed image.
image_digest() {
    "${SKOPEO_BIN}" inspect "$1" | jq -r '.Digest'
}

# require_single_amd64_image fails unless the reference resolves to a
# single linux/amd64 image manifest carrying the expected OCI version
# label; a manifest list is never acceptable for the QA tag.
require_single_amd64_image() {
    local image="$1" media arch os version_label
    media="$("${SKOPEO_BIN}" inspect --raw "${image}" | jq -r '.mediaType')"
    case "${media}" in
        application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json) ;;
        *) rock_fail "${image}: media type '${media}' is not a single image manifest" ;;
    esac
    arch="$("${SKOPEO_BIN}" inspect --config "${image}" | jq -r '.architecture')"
    os="$("${SKOPEO_BIN}" inspect --config "${image}" | jq -r '.os')"
    [ "${os}/${arch}" = "linux/amd64" ] \
        || rock_fail "${image}: config platform is ${os}/${arch}, expected linux/amd64"
    version_label="$("${SKOPEO_BIN}" inspect --config "${image}" | jq -r '.config.Labels."org.opencontainers.image.version"')"
    [ "${version_label}" = "${JUJU_VERSION}" ] \
        || rock_fail "${image}: OCI version label '${version_label}' does not equal JUJU_VERSION '${JUJU_VERSION}'"
}

# The staging image must exist: the parent job's build gate guarantees the
# amd64 builder ran, so a missing staging tag is a failure, not a pack
# trigger.
staging_inspect_err="$(mktemp)"
staging_inspect_out="$(mktemp)"
if ! "${SKOPEO_BIN}" inspect "docker://${staging_ref}" >"${staging_inspect_out}" 2>"${staging_inspect_err}"; then
    cat "${staging_inspect_err}" >&2
    rm -f "${staging_inspect_err}" "${staging_inspect_out}"
    rock_fail "the staging image ${staging_ref} could not be inspected; the amd64 build gate must publish it before promotion"
fi
rm -f "${staging_inspect_err}"
staging_digest="$(jq -r '.Digest' "${staging_inspect_out}")"
rm -f "${staging_inspect_out}"
case "${staging_digest}" in
    sha256:[0-9a-f]*) ;;
    *) rock_fail "staging digest '${staging_digest}' is not a sha256 manifest digest" ;;
esac
require_single_amd64_image "docker://${staging_ref}"
echo "Staging image ${staging_ref} verified at digest ${staging_digest}"

# Inspect the final tag when it exists. Only an exact idempotent retry
# (same digest, one amd64 image manifest, expected version) succeeds
# without mutation; anything else fails without overwrite, append or
# delete.
inspect_err="$(mktemp)"
if "${SKOPEO_BIN}" inspect "docker://${final_ref}" >/dev/null 2>"${inspect_err}"; then
    final_digest="$(image_digest "docker://${final_ref}")"
    require_single_amd64_image "docker://${final_ref}"
    if [ "${final_digest}" = "${staging_digest}" ]; then
        echo "Final tag ${final_ref} already carries the verified staging digest ${staging_digest}; idempotent retry, nothing to do"
        rm -f "${inspect_err}"
        exit 0
    fi
    rm -f "${inspect_err}"
    rock_fail "final tag ${final_ref} exists with digest ${final_digest}, which differs from the verified staging digest ${staging_digest}; refusing to overwrite"
fi
if ! grep -qi "manifest unknown\|name unknown\|not found\|404" "${inspect_err}"; then
    cat "${inspect_err}" >&2
    rm -f "${inspect_err}"
    rock_fail "unable to determine whether the final tag ${final_ref} exists"
fi
rm -f "${inspect_err}"

# Copy the verified staging digest, not the mutable staging tag, so the
# promoted bytes are exactly the verified ones even if the staging tag
# moved in between.
"${SKOPEO_BIN}" copy "docker://${account}/jujud-operator@${staging_digest}" "docker://${final_ref}"

# Re-inspect the final reference and require its digest, linux/amd64
# config and OCI version label to equal the staging image's values.
final_digest="$(image_digest "docker://${final_ref}")"
[ "${final_digest}" = "${staging_digest}" ] \
    || rock_fail "promoted final tag digest ${final_digest} differs from the staging digest ${staging_digest}"
require_single_amd64_image "docker://${final_ref}"
echo "Promoted ${final_ref} at digest ${final_digest}"
