#!/bin/bash
set -eux

# Publish only the archive that verify-operator-rock checked before this job
# loaded credentials. This script must not invoke make or any source command.

rock_fail() {
    echo "operator rock: $1" >&2
    exit 1
}

require_digest() {
    printf '%s' "$1" | grep -qE '^sha256:[0-9a-f]{64}$' || rock_fail "$2 is not a sha256 manifest digest: '$1'"
}

require_digest "${VERIFIED_OPERATOR_ROCK_DIGEST:-}" "VERIFIED_OPERATOR_ROCK_DIGEST"
[ "${VERIFIED_OPERATOR_ROCK_GIT_COMMIT:-}" = "${GIT_COMMIT:-}" ] \
    || rock_fail "verified archive commit does not match the source payload"
[ "${VERIFIED_OPERATOR_ROCK_JUJU_VERSION:-}" = "${JUJU_VERSION:-}" ] \
    || rock_fail "verified archive version does not match the source payload"

export PATH="/snap/bin:${PATH}"

archive="${BUILD_DIR}/rocks/jujud-operator_${JUJU_VERSION}_amd64.rock"
[ -f "${archive}" ] || rock_fail "verified archive ${archive} is missing"
if ! command -v jq >/dev/null 2>&1; then sudo apt-get install -y jq; fi
if ! command -v skopeo >/dev/null 2>&1; then sudo apt-get install -y skopeo; fi
if ! command -v aws >/dev/null 2>&1; then sudo snap install aws-cli --classic; fi

archive_digest="$(skopeo inspect "oci-archive:${archive}" | jq -r '.Digest')"
[ "${archive_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ] \
    || rock_fail "archive digest changed after credential-free verification"

account="public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}"
staging_ref="${account}/jujud-operator:qa-${JUJU_VERSION}-${GIT_COMMIT}-amd64"
aws ecr-public create-repository --repository-name "build-${SHORT_GIT_COMMIT}/jujud-operator" >/dev/null 2>&1 || true
aws ecr-public get-login-password | skopeo login -u AWS --password-stdin public.ecr.aws

if skopeo inspect "docker://${staging_ref}" >/dev/null 2>&1; then
    staging_digest="$(skopeo inspect "docker://${staging_ref}" | jq -r '.Digest')"
    [ "${staging_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ] \
        || rock_fail "staging tag already exists with a different digest"
else
    skopeo copy --preserve-digests "oci-archive:${archive}" "docker://${staging_ref}"
    staging_digest="$(skopeo inspect "docker://${staging_ref}" | jq -r '.Digest')"
    [ "${staging_digest}" = "${VERIFIED_OPERATOR_ROCK_DIGEST}" ] \
        || rock_fail "staging publication did not preserve the verified digest"
fi
echo "Published ${staging_ref} at verified digest ${staging_digest}"
