#!/bin/bash
set -eux

# Verify a packed rock before any cloud credentials are installed. It is run
# once on the native builder and again after the archive crosses the S3 handoff
# to the image publisher.

cd "${JUJU_SRC_PATH}"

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

meta="${JUJU_SRC_PATH}/.juju-build-info"
[ -f "${meta}" ] || rock_fail "missing ${meta}; the source hand-off did not materialise the build-info record"
grep -qx "GIT_COMMIT=${GIT_COMMIT}" "${meta}" \
    || rock_fail "metadata GIT_COMMIT disagrees with the source payload"
grep -qx "JUJU_VERSION=${JUJU_VERSION}" "${meta}" \
    || rock_fail "metadata JUJU_VERSION disagrees with the source payload"

export PATH="/snap/bin:${PATH}"

for tool in jq podman; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        sudo apt-get install -y "${tool}"
    fi
done
SKOPEO_BIN=skopeo
if ! command -v "${SKOPEO_BIN}" >/dev/null 2>&1; then
    sudo apt-get install -y skopeo
fi

archive="${BUILD_DIR:-${JUJU_SRC_PATH}/_build}/rocks/jujud-operator_${JUJU_VERSION}_amd64.rock"
[ -f "${archive}" ] || rock_fail "expected rock archive ${archive} is missing"
local_ref="localhost/jujuqa/jujud-operator:verify-${GIT_COMMIT}"

verify_image_config() {
    local image="$1" config media arch os version_label
    config="$("${SKOPEO_BIN}" inspect --config "${image}")"
    arch="$(printf '%s' "${config}" | jq -r '.architecture')"
    os="$(printf '%s' "${config}" | jq -r '.os')"
    version_label="$(printf '%s' "${config}" | jq -r '.config.Labels."org.opencontainers.image.version"')"
    [ "${os}/${arch}" = "linux/amd64" ] || rock_fail "${image}: expected linux/amd64, got ${os}/${arch}"
    [ "${version_label}" = "${JUJU_VERSION}" ] || rock_fail "${image}: OCI version label '${version_label}' does not equal '${JUJU_VERSION}'"
    media="$("${SKOPEO_BIN}" inspect --raw "${image}" | jq -r '.mediaType')"
    case "${media}" in
        application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json) ;;
        *) rock_fail "${image}: media type '${media}' is not a single image manifest" ;;
    esac
}

verify_image_runtime() {
    local image="$1" result version
    podman run --rm --pull=never --entrypoint /bin/sh "${image}" -c '
        set -eu
        for f in /usr/bin/jujud /usr/bin/jujuagentd /usr/bin/jujuc /usr/bin/containeragent /usr/lib/juju/pebble; do
            [ -e "$f" ] || exit 1
        done
        [ ! -e /opt/lib ]
    ' || rock_fail "${image}: required rock payload is missing"
    result="$(podman run --rm --pull=never --entrypoint /usr/bin/jujud "${image}" version --all --format json)"
    version="$(printf '%s' "${result}" | jq -r '.version')"
    case "${version}" in "${JUJU_VERSION}"-*) ;; *) rock_fail "${image}: jujud reports version '${version}'" ;; esac
    [ "$(printf '%s' "${result}" | jq -r '.["git-commit"]')" = "${GIT_COMMIT}" ] \
        || rock_fail "${image}: jujud git commit does not equal the expected full SHA"
    [ "$(printf '%s' "${result}" | jq -r '.["git-tree-state"]')" = archive ] \
        || rock_fail "${image}: jujud git tree state is not archive"
}

# The rock installs the exact validated record bytes at the portable path
# selected by the Juju-side recipe. Comparing them here proves the archive
# carries the same source identity the QA hand-off validated; this
# supplements, and does not replace, the native jujud version check above.
verify_portable_build_info() {
    local image="$1" portable_file
    portable_file="$(mktemp)"
    if ! podman run --rm --pull=never --entrypoint /bin/sh "${image}" \
            -c 'cat /usr/share/juju/operator-rock-build-info' >"${portable_file}"; then
        rm -f "${portable_file}"
        rock_fail "${image}: the portable build info /usr/share/juju/operator-rock-build-info is missing"
    fi
    if ! cmp -s "${portable_file}" "${meta}"; then
        rm -f "${portable_file}"
        rock_fail "${image}: portable build info differs from the materialised ${meta}"
    fi
    rm -f "${portable_file}"
}

verify_image_config "oci-archive:${archive}"
podman image rm --force "${local_ref}" >/dev/null 2>&1 || true
"${SKOPEO_BIN}" copy --preserve-digests "oci-archive:${archive}" "containers-storage:${local_ref}"
verify_image_runtime "${local_ref}"
verify_portable_build_info "${local_ref}"
digest="$("${SKOPEO_BIN}" inspect "oci-archive:${archive}" | jq -r '.Digest')"
require_digest "${digest}" "verified archive digest"

cat > "${WORKSPACE}/operator-rock.properties" <<EOF
VERIFIED_OPERATOR_ROCK_DIGEST=${digest}
VERIFIED_OPERATOR_ROCK_GIT_COMMIT=${GIT_COMMIT}
VERIFIED_OPERATOR_ROCK_JUJU_VERSION=${JUJU_VERSION}
EOF
echo "Verified ${archive} at ${digest} without cloud credentials"
