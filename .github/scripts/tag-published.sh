#!/usr/bin/env bash
# Is <image>:<tag> already on the registry? Asked anonymously, the way a
# Home Assistant host pulls.
#
# Exit 0: published. Exit 1: not published (a 404 for the tag). Exit 3: access
# denied, which GHCR answers for a package that does not exist AND for a private
# one - a new package starts private - so it says nothing about the tag. Exit 2:
# anything else. Callers treat 2 as a failure, never as "not published": a
# registry hiccup read as "free to push" is exactly how a version tag gets
# overwritten. 3 is a failure too, except for an add-on's first release.
#
# Usage: tag-published.sh ghcr.io/<owner>/<name> <tag>
set -uo pipefail

image="${1:?image, e.g. ghcr.io/dierochade/ha-addon-alloy}"
tag="${2:?tag}"
registry="${image%%/*}"
repo="${image#*/}"

token_json=$(curl -sS --max-time 20 "https://${registry}/token?scope=repository:${repo}:pull") || {
  echo "tag-published: token request to ${registry} failed" >&2; exit 2; }
token=$(printf '%s' "$token_json" | jq -r '.token // empty')
if [ -z "$token" ]; then
  if printf '%s' "$token_json" | jq -e '.errors[]? | select(.code == "DENIED")' >/dev/null 2>&1; then
    echo "tag-published: ${registry} denies access to ${image}: no such package yet, or a private one" >&2
    exit 3
  fi
  echo "tag-published: no token from ${registry}: ${token_json}" >&2
  exit 2
fi

code=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' -I \
  -H "Authorization: Bearer ${token}" \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
  "https://${registry}/v2/${repo}/manifests/${tag}") || {
  echo "tag-published: manifest request failed" >&2; exit 2; }
case "$code" in
  200) exit 0 ;;
  404) exit 1 ;;
  *) echo "tag-published: ${image}:${tag} answered HTTP ${code}" >&2; exit 2 ;;
esac
