#!/usr/bin/env bash
# From the repository root, use the CI image when supplied. For local checks
# the pinned base from alloy-host/Dockerfile must already be cached. In that
# case test our working copy of the generator against the cached Alloy binary.
set -euo pipefail

image=${1:-}
if [[ -z $image ]]; then
    image=$(sed -n 's/^ARG BASE_IMAGE=//p' alloy-host/Dockerfile)
fi

{
    if [[ $# == 0 ]]; then
        echo "cat >/tmp/generator <<'END_GENERATOR'"
        cat alloy/rootfs/etc/s6-overlay/s6-rc.d/init-alloy/run
        echo END_GENERATOR
        echo 'generator=/tmp/generator'
    fi
    cat .github/scripts/pipeline-fixtures.sh
} | MSYS_NO_PATHCONV=1 docker run --pull never --rm -i --network none \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --env ALLOY_PIPELINE_FIXTURE=1 \
    --user 65534:65534 --memory 384m --cpus 1 --pids-limit 96 \
    --tmpfs /tmp:rw,noexec,nosuid,size=48m,mode=1777 \
    --tmpfs /etc/alloy:rw,noexec,nosuid,size=1m,mode=1777 \
    --tmpfs /data:rw,noexec,nosuid,size=4m,mode=1777 \
    --entrypoint /usr/bin/timeout "$image" 90 /bin/bash
