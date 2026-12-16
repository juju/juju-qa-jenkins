#!/bin/bash
set -eux

# Pack only: this script is the sole point at which the selected Juju source
# Makefile runs. It must remain credential-free. Archive verification, upload
# and registry publication are separate builders.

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

[ "${PLATFORM:-}" = "linux/amd64" ] ||
  rock_fail "the amd64 rock is packed on PLATFORM=linux/amd64 only, got '${PLATFORM:-}'"
[ "$(dpkg --print-architecture)" = "amd64" ] ||
  rock_fail "the amd64 rock must be packed on a native amd64 builder"
require_hex40 "${EXPECTED_GIT_COMMIT:-}" "EXPECTED_GIT_COMMIT"
require_hex7 "${SHORT_GIT_COMMIT:-}" "SHORT_GIT_COMMIT"
[ "${GIT_COMMIT:-}" = "${EXPECTED_GIT_COMMIT}" ] ||
  rock_fail "source payload GIT_COMMIT disagrees with the parent job's expected full SHA"

meta="${JUJU_SRC_PATH}/.juju-build-info"
[ -f "${meta}" ] || rock_fail "missing ${meta}; the source hand-off did not materialise the build-info record"

export PATH="/snap/bin:${PATH}"

if ! snap list rockcraft >/dev/null 2>&1; then
  sudo snap install rockcraft --channel=latest/stable --classic
else
  sudo snap refresh rockcraft --channel=latest/stable || true
fi
if ! snap list lxd >/dev/null 2>&1; then
  sudo snap install lxd
fi
sudo lxd waitready --timeout=300 || true
sudo lxd init --auto >/dev/null 2>&1 || true
if ! getent group lxd | grep -qw "$USER"; then
  sudo usermod -aG lxd "$USER"
fi

sg lxd -c "make operator-rock OCI_IMAGE_PLATFORMS=linux/amd64"

archive="${BUILD_DIR:-${JUJU_SRC_PATH}/_build}/rocks/jujud-operator_${JUJU_VERSION}_amd64.rock"
[ -f "${archive}" ] || rock_fail "expected rock archive ${archive} was not produced"
echo "Packed ${archive} without cloud credentials"
