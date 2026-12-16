#!/bin/bash
set -eux

# Unpack the downloaded Juju source payload and materialise the generated
# .juju-build-info record it travels with. get-s3-source-payload downloads
# the source tarball and, when the packaged source was rock-capable, the
# .juju-build-info sidecar that package-juju-source uploaded next to it.
#
# The sidecar exists because a tarball cannot contain its own final digest
# and a rock build must not trust a record it finds inside the archive: the
# archive SHA-256 is therefore verified against the sidecar before anything
# is extracted, and only then are the sidecar bytes materialised at the
# source root for detect-operator-rock-source, the QA rock build and the
# Rockcraft recipe to read. The record is data, never sourced, and is
# Git-ignored; it is not provenance merely because it appears in a
# temporary Git repository.
#
# A legacy source without a sidecar keeps the historical behaviour: extract,
# export JUJU_SRC_PATH, and leave no record behind.

sidecar=".juju-build-info"

rock_fail() {
    echo "operator rock: $1" >&2
    exit 1
}

require_hex64() {
    printf '%s' "$1" | grep -qE '^[0-9a-f]{64}$' || rock_fail "$2 is not a 64-character SHA-256 digest: '$1'"
}

if [ -z "${JUJU_SRC_TARBALL:-}" ]; then
    rock_fail "JUJU_SRC_TARBALL is not set; run get-s3-build-details first"
fi

if [ -f "${sidecar}" ]; then
    sidecar_digest="$(sed -n 's/^SOURCE_PAYLOAD_SHA256=//p' "${sidecar}")"
    require_hex64 "${sidecar_digest}" "sidecar SOURCE_PAYLOAD_SHA256"
    archive_digest="$(sha256sum "${JUJU_SRC_TARBALL}" | cut -d ' ' -f1)"
    [ "${archive_digest}" = "${sidecar_digest}" ] \
        || rock_fail "source tarball digest ${archive_digest} does not match the sidecar digest ${sidecar_digest}; refusing to extract"
fi

tar xf "${JUJU_SRC_TARBALL}" -C "${WORKSPACE}"

# JUJU_SRC_PATH is only injected after this builder completes, so the
# extraction target is derived here rather than read from the environment.
source_path="${WORKSPACE}/src/github.com/juju/juju"
echo "JUJU_SRC_PATH=${source_path}" >> juju-src.properties

echo "Juju source properties being injected"
cat juju-src.properties

if [ -f "${sidecar}" ]; then
    cp "${sidecar}" "${source_path}/.juju-build-info"
    echo "Materialised the verified build-info record at ${source_path}/.juju-build-info"
fi
