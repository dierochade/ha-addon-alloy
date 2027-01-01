#!/usr/bin/env bash
# v3's action.yaml selects its image by tag. Pin the image itself so a
# retag cannot change what runs on the runner after review.
set -euo pipefail

# renovate: datasource=docker depName=ghcr.io/frenck/action-app-linter
LINTER_TAG="3.0.0@sha256:f82c24f37cd38973672f585b177952e303a707feadedba5c06d744881e6247a8"

app=${1#./}
if [[ ! $app =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ || ! -d $app || -L $app ]]; then
    echo "Expected a top-level app directory" >&2
    exit 2
fi

# Keep paths relative to the repository in GitHub annotations. Only the
# app being checked is visible inside the container.
docker run --rm --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user 65534:65534 \
    --mount "type=bind,src=${GITHUB_WORKSPACE:-$PWD}/$app,dst=/work/$app,readonly" \
    --workdir /work "ghcr.io/frenck/action-app-linter:$LINTER_TAG" \
    --format github "./$app"
