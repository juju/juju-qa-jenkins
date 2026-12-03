#!/bin/bash
set -eux

# pack-and-publish-operator-rock packs the chiselled jujud-operator rock
# from the packaged QA source payload on the native amd64 builder and
# publishes the verified image to a deterministic amd64 staging tag in the
# QA ECR Public repository. The rock owns its Dqlite runtime closure, so
# this path never touches the Dockerfile producer, the binary payload
# unpack or the closure guard.
#
# Expected pre-requisites:
# - get-s3-source-payload unpacked the source and injected its buildvars;
# - detect-operator-rock-source validated the generated CI metadata;
# - ensure-aws-credentials provided the QA ECR Public credentials;
# - PLATFORM, SHORT_GIT_COMMIT and EXPECTED_GIT_COMMIT are job parameters.

cd "${JUJU_SRC_PATH}"

# ---------------------------------------------------------------------------
# Validation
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

# The rock is packed only on the native amd64 builder. Reject a list of
# platforms or any foreign architecture.
[ "${PLATFORM:-}" = "linux/amd64" ] \
    || rock_fail "the amd64 rock is packed on PLATFORM=linux/amd64 only, got '${PLATFORM:-}'"
native_arch="$(dpkg --print-architecture)"
[ "${native_arch}" = "amd64" ] \
    || rock_fail "host architecture is ${native_arch}; the amd64 rock is packed on a native amd64 builder only"

# The staging tag, the S3 buildvars and the generated metadata must all
# carry the same full SHA the parent ci-build-juju job resolved.
require_hex40 "${EXPECTED_GIT_COMMIT:-}" "EXPECTED_GIT_COMMIT"
require_hex7 "${SHORT_GIT_COMMIT:-}" "SHORT_GIT_COMMIT"
[ "${GIT_COMMIT:-}" = "${EXPECTED_GIT_COMMIT}" ] \
    || rock_fail "source payload buildvars GIT_COMMIT '${GIT_COMMIT:-}' disagrees with the parent job's expected full SHA '${EXPECTED_GIT_COMMIT}'"

meta="${JUJU_SRC_PATH}/rocks/jujud-operator/.ci-build-info"
[ -f "${meta}" ] || rock_fail "missing ${meta}; package-juju-source did not generate it"

meta_git_commit=
meta_short_git_commit=
meta_build_number=
meta_juju_version=
meta_gomod_mode=
meta_pull_oci_registry=
meta_git_tree_state=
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
        SHORT_GIT_COMMIT) meta_short_git_commit="${value}" ;;
        JUJU_BUILD_NUMBER) meta_build_number="${value}" ;;
        JUJU_VERSION) meta_juju_version="${value}" ;;
        JUJU_GOMOD_MODE) meta_gomod_mode="${value}" ;;
        PULL_OCI_REGISTRY) meta_pull_oci_registry="${value}" ;;
        GIT_TREE_STATE) meta_git_tree_state="${value}" ;;
        *) rock_fail "unexpected key '${key}' in ${meta}" ;;
    esac
done < "${meta}"

# The metadata must agree with the buildvars of this exact source payload.
for pair in \
    "GIT_COMMIT:${meta_git_commit}:${GIT_COMMIT}" \
    "SHORT_GIT_COMMIT:${meta_short_git_commit}:${SHORT_GIT_COMMIT}" \
    "JUJU_BUILD_NUMBER:${meta_build_number}:${JUJU_BUILD_NUMBER:-}" \
    "JUJU_VERSION:${meta_juju_version}:${JUJU_VERSION:-}" \
    "JUJU_GOMOD_MODE:${meta_gomod_mode}:${JUJU_GOMOD_MODE:-}"; do
    key="${pair%%:*}"
    rest="${pair#*:}"
    meta_value="${rest%%:*}"
    buildvars_value="${rest#*:}"
    [ "${meta_value}" = "${buildvars_value}" ] \
        || rock_fail "metadata ${key} '${meta_value}' disagrees with the source payload buildvars '${buildvars_value}'"
done
[ "${meta_git_tree_state}" = "archive" ] \
    || rock_fail "metadata GIT_TREE_STATE must be 'archive', got '${meta_git_tree_state}'"

# The QA ECR Public repository is selected by the parent job's short SHA;
# the generated default image namespace must name the same repository.
account="public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}"
[ "${meta_pull_oci_registry}" = "${account}" ] \
    || rock_fail "metadata PULL_OCI_REGISTRY '${meta_pull_oci_registry}' disagrees with the QA repository '${account}'"

# ---------------------------------------------------------------------------
# CI-only prerequisites
# ---------------------------------------------------------------------------

export PATH="/snap/bin:${PATH}"

if ! command -v jq >/dev/null 2>&1; then
    sudo apt-get install -y jq
fi
if ! command -v git >/dev/null 2>&1; then
    sudo apt-get install -y git
fi
if ! command -v podman >/dev/null 2>&1; then
    sudo apt-get install -y podman
fi
if ! snap list rockcraft >/dev/null 2>&1; then
    # Rockcraft is a classic-confinement snap; the install refuses without
    # --classic. A refresh of an installed classic snap does not need it.
    sudo snap install rockcraft --channel=latest/stable --classic
else
    sudo snap refresh rockcraft --channel=latest/stable || true
fi
if ! snap list lxd >/dev/null 2>&1; then
    sudo snap install lxd
fi
sudo lxd waitready --timeout=300 || true
# lxd init errors when already initialised, which is fine here.
sudo lxd init --auto >/dev/null 2>&1 || true
if ! getent group lxd | grep -qw "$USER"; then
    sudo usermod -aG lxd "$USER"
fi
if ! [ -x "$(command -v aws)" ]; then
    sudo snap install aws-cli --classic || true
fi

# Prefer the skopeo shipped with Rockcraft, matching the local rock
# preflight; fall back to the system package.
SKOPEO_BIN="rockcraft.skopeo"
if ! command -v "${SKOPEO_BIN}" >/dev/null 2>&1; then
    SKOPEO_BIN="skopeo"
fi
if ! command -v "${SKOPEO_BIN}" >/dev/null 2>&1; then
    sudo apt-get install -y skopeo
    SKOPEO_BIN="skopeo"
fi

# ---------------------------------------------------------------------------
# ECR Public repository and login
# ---------------------------------------------------------------------------

create_repo_err="$(mktemp)"
if ! aws ecr-public create-repository \
    --repository-name "build-${SHORT_GIT_COMMIT}/jujud-operator" \
    >create-repository.out 2>"${create_repo_err}"; then
    # An already-existing repository is expected on a retry; any other AWS
    # error must fail the job.
    if ! grep -qi "alreadyexists" "${create_repo_err}"; then
        cat "${create_repo_err}" >&2
        rm -f "${create_repo_err}" create-repository.out
        rock_fail "failed to create the ECR Public repository build-${SHORT_GIT_COMMIT}/jujud-operator"
    fi
    echo "ECR Public repository build-${SHORT_GIT_COMMIT}/jujud-operator already exists"
fi
rm -f "${create_repo_err}" create-repository.out

aws ecr-public get-login-password | "${SKOPEO_BIN}" login -u AWS --password-stdin public.ecr.aws

# ---------------------------------------------------------------------------
# Staging reference
# ---------------------------------------------------------------------------

# The full SHA and build number make the staging tag unambiguous even
# though the repository name uses the short SHA.
staging_tag="qa-${JUJU_VERSION}-${GIT_COMMIT}-amd64"
staging_ref="${account}/jujud-operator:${staging_tag}"
echo "Staging reference: ${staging_ref}"

# verify_image_config checks one transport-prefixed image reference against
# the publication contract: a single linux/amd64 image manifest carrying the
# expected OCI version label and no LD_LIBRARY_PATH fallback in the image
# configuration.
verify_image_config() {
    local image="$1" config media arch os version_label

    config="$("${SKOPEO_BIN}" inspect --config "${image}")"
    arch="$(printf '%s' "${config}" | jq -r '.architecture')"
    os="$(printf '%s' "${config}" | jq -r '.os')"
    version_label="$(printf '%s' "${config}" | jq -r '.config.Labels."org.opencontainers.image.version"')"
    [ "${os}/${arch}" = "linux/amd64" ] \
        || rock_fail "${image}: config platform is ${os}/${arch}, expected linux/amd64"
    [ "${version_label}" = "${JUJU_VERSION}" ] \
        || rock_fail "${image}: OCI version label '${version_label}' does not equal JUJU_VERSION '${JUJU_VERSION}'"
    if printf '%s' "${config}" | jq -r '.config.Env[]?' | grep -q "^LD_LIBRARY_PATH="; then
        rock_fail "${image}: the image configuration sets LD_LIBRARY_PATH; the rock resolves libraries from the standard loader paths"
    fi

    media="$("${SKOPEO_BIN}" inspect --raw "${image}" | jq -r '.mediaType')"
    case "${media}" in
        application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json) ;;
        *) rock_fail "${image}: media type '${media}' is not a single image manifest" ;;
    esac
}

# verify_image_runtime checks the image contents and the native runtime in
# the local container store under the given podman image name: the FHS
# payload without /opt/lib, and a native jujud reporting the CI version and
# full SHA with normal loader paths (LD_LIBRARY_PATH unset for the run).
verify_image_runtime() {
    local image="$1" jujud_version jujud_version_field

    # FHS payload of the chiselled rock; the /opt library directory of the
    # retained Docker image must not exist.
    podman run --rm --pull=never --entrypoint /bin/sh "${image}" -c '
        set -eu
        for f in /usr/bin/jujud /usr/bin/jujuagentd /usr/bin/jujuc /usr/bin/containeragent /usr/lib/juju/pebble; do
            [ -e "$f" ] || { echo "missing $f" >&2; exit 1; }
        done
        if [ -e /opt/lib ]; then
            echo "/opt/lib must not exist in the rock" >&2
            exit 1
        fi
    '

    # Native jujud identity with normal loader paths: LD_LIBRARY_PATH is
    # not set for this run, so the binary resolves its libraries from the
    # standard loader paths only. jujud reports its version as
    # <version>-<release>-<arch> (semversion.Binary).
    jujud_version="$(podman run --rm --pull=never \
        --entrypoint /usr/bin/jujud "${image}" version --all --format json)"
    echo "jujud version --all: ${jujud_version}"
    jujud_version_field="$(printf '%s' "${jujud_version}" | jq -r '.version')"
    case "${jujud_version_field}" in
        "${JUJU_VERSION}"-*) ;;
        *) rock_fail "jujud reports version '${jujud_version_field}', expected ${JUJU_VERSION}" ;;
    esac
    [ "$(printf '%s' "${jujud_version}" | jq -r '.["git-commit"]')" = "${GIT_COMMIT}" ] \
        || rock_fail "jujud git-commit does not equal the expected full SHA"
    [ "$(printf '%s' "${jujud_version}" | jq -r '.["git-tree-state"]')" = "archive" ] \
        || rock_fail "jujud git-tree-state is not 'archive'; a source tarball is not a clean Git checkout"
}

# ---------------------------------------------------------------------------
# Reuse or pack the staging image
# ---------------------------------------------------------------------------

# Distinguish a missing staging tag from any other registry error: only a
# recognised not-found allows the pack path, because a retry must never
# overwrite an existing unknown staging tag.
staging_inspect_err="$(mktemp)"
if "${SKOPEO_BIN}" inspect "docker://${staging_ref}" >/dev/null 2>"${staging_inspect_err}"; then
    staging_exists=1
else
    if grep -qi "manifest unknown\|name unknown\|not found\|404" "${staging_inspect_err}"; then
        staging_exists=0
    else
        cat "${staging_inspect_err}" >&2
        rm -f "${staging_inspect_err}"
        rock_fail "unable to determine whether the staging tag ${staging_tag} exists"
    fi
fi
rm -f "${staging_inspect_err}"

if [ "${staging_exists}" = "1" ]; then
    echo "Staging tag ${staging_tag} already exists; reusing it"
else
    echo "Packing the amd64 operator rock from the packaged source payload"
    # Rockcraft's experimental monorepo support mounts the git working-tree
    # root as /root/project in the managed LXD instance, so the jujud part's
    # 'source: ../..' resolves to the source root instead of escaping to /.
    # A packaged QA source tarball omits .git, so initialise a work tree at
    # the unpacked source root when needed; a real checkout is untouched.
    if ! git -C "${JUJU_SRC_PATH}" rev-parse --show-toplevel >/dev/null 2>&1; then
        git -C "${JUJU_SRC_PATH}" init >/dev/null
        echo "Initialised a git work tree at ${JUJU_SRC_PATH} for the Rockcraft monorepo mount"
    fi
    # sg applies the lxd group without a re-login; Rockcraft talks to the
    # lxd daemon for the managed build. The make variables that stamp the
    # binaries come from the generated .ci-build-info inside the rock, not
    # from this environment.
    sg lxd -c "make operator-rock OCI_IMAGE_PLATFORMS=linux/amd64"

    archive="${BUILD_DIR:-${JUJU_SRC_PATH}/_build}/rocks/jujud-operator_${JUJU_VERSION}_amd64.rock"
    [ -f "${archive}" ] \
        || rock_fail "expected rock archive ${archive} was not produced"
    echo "Packed ${archive}"

    # Verify the archive before importing and pushing it, then verify the
    # imported image contents and runtime identity.
    verify_image_config "oci-archive:${archive}"
    "${SKOPEO_BIN}" --insecure-policy copy \
        "oci-archive:${archive}" "containers-storage:${staging_ref}"
    verify_image_runtime "${staging_ref}"

    "${SKOPEO_BIN}" copy "containers-storage:${staging_ref}" "docker://${staging_ref}"
fi

# ---------------------------------------------------------------------------
# Post-push verification of the published staging image
# ---------------------------------------------------------------------------

echo "Verifying the published staging image"
verify_image_config "docker://${staging_ref}"

# Pull the pushed image from ECR and repeat the full content and runtime
# verification against the remote bytes.
"${SKOPEO_BIN}" copy "docker://${staging_ref}" "containers-storage:${staging_ref}"
verify_image_runtime "${staging_ref}"

staging_digest="$("${SKOPEO_BIN}" inspect "docker://${staging_ref}" | jq -r '.Digest')"
echo "Published ${staging_ref} at digest ${staging_digest}"
