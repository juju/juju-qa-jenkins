#!/bin/bash
set -xe

if [ -z "$JUJU_SOURCE_CHECKOUT" ]; then
    echo "Must specify JUJU_SOURCE_CHECKOUT"
    exit 1
fi

if [ -z "$GOVERSION" ]; then
    echo "Must specify GOVERSION"
    exit 1
fi


export PATH="/snap/bin:$PATH"
GO_MAJOR_MINOR=$(echo ${GOVERSION} | cut -d '.' -f1,2)
if sudo snap refresh go --channel="${GO_MAJOR_MINOR}/stable" || sudo snap install go --channel="${GO_MAJOR_MINOR}/stable" --classic; then
   echo "Successfully installed Go ${GO_MAJOR_MINOR}"
else
   # If specific version installation fails, install latest available
   echo "Failed to install Go ${GO_MAJOR_MINOR}, installing latest available version"
   if sudo snap refresh go --channel=latest/stable || sudo snap install go --channel=latest/stable --classic; then
       echo "Successfully installed latest Go version: $(go version)"
       # Export GOTOOLCHAIN to use the expected version
       # Note: this is a hack which avoid breaking the CI if for some reason snap go is behind the required version for
       # Juju. It is not something that should happens regularly, and whenever the snap go is available, this hack won't
       # be used.
       export GOTOOLCHAIN="go${GOVERSION}.0+auto"
       echo "Exported GOTOOLCHAIN=${GOTOOLCHAIN}"
   fi
fi

# TODO - fix this workaround
# As we clone the full history (can't shallow clone otherwise queued jobs miss
# out when only the most recent commit is pulled).
# To limit the sizes of the tarballs moved around (and no need to have full
# history for a build)
# We do a 2 part clone, the initial clone done by the job, then reduce that to
# depth=1
export GOPATH=${WORKSPACE}/build
full_path=${GOPATH}/src/github.com/juju/juju

export PATH=/snap/bin:$PATH:$GOPATH/bin

rm -rf ${full_path}
git clone --depth 1 "file://${JUJU_SOURCE_CHECKOUT}" "${full_path}"
rm -fr "${JUJU_SOURCE_CHECKOUT}"

echo "Resolving dependencies"
export JUJU_MAKE_DEP=true
export JUJU_GOMOD_MODE=vendor
make -C "${full_path}" godeps || make -C "${full_path}" dep || make -C "${full_path}" vendor-dependencies

echo "Removing non-free data."
rm -rf "${GOPATH}/src/github.com/rogpeppe/godeps"
rm -rf "${GOPATH}/src/github.com/golang/dep"
rm -rf "${GOPATH}/src/github.com/kisielk"
rm -rf "${GOPATH}/src/code.google.com/p/go.net/html/charset/testdata"
rm -f "${GOPATH}/src/code.google.com/p/go.net/html/charset/*test.go"
rm -rf "${GOPATH}/src/golang.org/x/net/html/charset/testdata"
rm -f "${GOPATH}/src/golang.org/x/net/html/charset/*test.go"
rm -rf "${GOPATH}/src/github.com/prometheus/procfs/fixtures"

# Remove backup files that confuse lintian.
echo "Removing backup files"
find "${GOPATH}/src/" -type f -name "*.go.orig" -delete

echo "Attempting to apply patches"
(cd ${full_path} && GOPATH=${GOPATH} make add-patches || true)

echo "Removing binaries and build artifacts"
if [[ -d ${GOPATH}/bin ]]; then
    rm -r "${GOPATH:?}"/bin
fi
if [[ -d ${GOPATH}/pkg ]]; then
    # go mod prevents writes
    chmod +w -R "${GOPATH}/pkg"
    rm -r "${GOPATH}/pkg"
fi

#  Need to prepare some variables used through out the process
VERSION_FILE="${full_path}/version/version.go"
if [ -f "${full_path}/core/version/version.go" ]; then
VERSION_FILE="${full_path}/core/version/version.go"
fi
JUJU_VERSION=$(sed -n 's/^const version = "\(.*\)"/\1/p' "${VERSION_FILE}")
if [[ -n ${JUJU_BUILD_NUMBER:-} ]]; then
    JUJU_VERSION="${JUJU_VERSION}.${JUJU_BUILD_NUMBER}"
fi

# GIT_COMMIT is used by juju Makefile for version info.
GIT_COMMIT=$(git -C "${full_path}" rev-parse HEAD)
SHORT_GIT_COMMIT=${GIT_COMMIT:0:7}
JUJU_SRC_TARBALL=juju-source-${JUJU_VERSION}-${SHORT_GIT_COMMIT}.tar.xz
JUJU_VERSION_MAJOR_MINOR=$(echo "${JUJU_VERSION}" | cut -d'-' -f 1 | cut -d'.' -f 1,2)

PROPS_PATH=${WORKSPACE}/build.properties
cat > "${PROPS_PATH}" <<EOF
SHORT_GIT_COMMIT=${SHORT_GIT_COMMIT}
GIT_COMMIT=${GIT_COMMIT}
GOVERSION=${GOVERSION}
JUJU_BUILD_NUMBER=${JUJU_BUILD_NUMBER}
JUJU_VERSION=${JUJU_VERSION}
JUJU_GOMOD_MODE=${JUJU_GOMOD_MODE}
JUJU_SRC_TARBALL=${JUJU_SRC_TARBALL}
JUJU_VERSION_MAJOR_MINOR=${JUJU_VERSION_MAJOR_MINOR}
COVERAGE_ENABLED=${COVERAGE_ENABLED}
INTEGRATION_COVERAGE_COLLECT_URL=${INTEGRATION_COVERAGE_COLLECT_URL:-}
UNIT_COVERAGE_COLLECT_URL=${UNIT_COVERAGE_COLLECT_URL:-}
EOF

# The tarball must never embed the generated build-info record: a tarball
# cannot contain its own final digest, and the consumer must verify the
# archive bytes against the sidecar before extraction.
tar cfJ "${JUJU_SRC_TARBALL}" \
    --exclude .git --exclude .bzr --exclude .hg \
    --exclude .juju-build-info \
    -C "${GOPATH}" ./

# Stamp the identity of this source for the rock build. The Rockcraft build
# runs in a managed LXD instance that does not see Jenkins environment
# variables, and the tarball omits .git, so a rock-capable source needs the
# generated .juju-build-info record to learn which commit and version it was
# built from. The record travels as an S3 sidecar next to the tarball, never
# inside it. A source without the root rockcraft.yaml is legacy: it gets no
# sidecar and keeps the retained Docker image path.
if [ -f "${full_path}/rockcraft.yaml" ]; then
    SOURCE_PAYLOAD_SHA256=$(sha256sum "${WORKSPACE}/${JUJU_SRC_TARBALL}" | cut -d ' ' -f1)
    echo "SOURCE_PAYLOAD_SHA256=${SOURCE_PAYLOAD_SHA256}" >> "${PROPS_PATH}"
    cat > "${WORKSPACE}/.juju-build-info" <<EOF
FORMAT_VERSION=1
GIT_COMMIT=${GIT_COMMIT}
SHORT_GIT_COMMIT=${SHORT_GIT_COMMIT}
JUJU_BUILD_NUMBER=${JUJU_BUILD_NUMBER}
JUJU_VERSION=${JUJU_VERSION}
JUJU_GOMOD_MODE=${JUJU_GOMOD_MODE}
PULL_OCI_REGISTRY=public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}
GIT_TREE_STATE=archive
SOURCE_PAYLOAD_SHA256=${SOURCE_PAYLOAD_SHA256}
EOF
    echo "Rock-enabled source: generated the .juju-build-info sidecar for ${JUJU_SRC_TARBALL}"
    cat "${WORKSPACE}/.juju-build-info"
else
    echo "No root rock definition; keeping the legacy operator-image path without a build-info sidecar"
fi
