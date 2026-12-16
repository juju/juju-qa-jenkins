#!/bin/bash
set -eux

if ! [ -x "$(command -v aws)" ]; then
  sudo snap install aws-cli --classic || true
fi

if ! [ -x "$(command -v skopeo)" ]; then
  sudo apt-get install -y skopeo
fi

# The image publisher runs on a fresh agent. Do not rely on the native rock
# builder having provisioned Podman on a different machine.
if ! [ -x "$(command -v podman)" ]; then
  sudo apt-get install -y podman
fi

aws ecr-public create-repository --repository-name "build-${SHORT_GIT_COMMIT}/jujud-operator" || true
aws ecr-public create-repository --repository-name "build-${SHORT_GIT_COMMIT}/juju-db" || true
aws ecr-public create-repository --repository-name "build-${SHORT_GIT_COMMIT}/charm-base" || true

aws ecr-public get-login-password | skopeo login -u AWS --password-stdin public.ecr.aws

# Use the latest skopeo for the multi-architecture copies, but retain every
# PID: bare `wait` always returns success, even when a background copy fails.
copy_pids=""
copy_support_image() {
  podman run --rm -v "$XDG_RUNTIME_DIR/containers/auth.json:/auth.json" \
    quay.io/skopeo/stable:latest copy --authfile /auth.json --all "$1" "$2" &
  copy_pids="$copy_pids $!"
}

copy_support_image "docker://public.ecr.aws/juju/juju-db:4.4" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/juju-db:4.4"
copy_support_image "docker://public.ecr.aws/juju/juju-db:4.4.30" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/juju-db:4.4.30"
copy_support_image "docker://public.ecr.aws/juju/charm-base:ubuntu-18.04" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/charm-base:ubuntu-18.04"
copy_support_image "docker://public.ecr.aws/juju/charm-base:ubuntu-20.04" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/charm-base:ubuntu-20.04"
copy_support_image "docker://public.ecr.aws/juju/charm-base:ubuntu-22.04" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/charm-base:ubuntu-22.04"
copy_support_image "docker://public.ecr.aws/juju/charm-base:ubuntu-24.04" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/charm-base:ubuntu-24.04"
copy_support_image "docker://public.ecr.aws/juju/charm-base:ubuntu-26.04" "docker://public.ecr.aws/jujuqabot/build-${SHORT_GIT_COMMIT}/charm-base:ubuntu-26.04"

copy_failed=0
for pid in $copy_pids; do
  wait "$pid" || copy_failed=1
done
[ "$copy_failed" -eq 0 ] || { echo "support image mirroring failed" >&2; exit 1; }
