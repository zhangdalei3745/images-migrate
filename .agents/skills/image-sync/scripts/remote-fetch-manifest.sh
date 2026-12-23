#!/usr/bin/env bash
#
# 在 ytj 上读取目标 registry 的 manifest，供 GitHub 路线做目标校验。
# 只输出 JSON 到 stdout；日志/错误到 stderr。
#
set -uo pipefail

TARGET=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="${2:-}"; shift 2 ;;
    --target=*) TARGET="${1#*=}"; shift ;;
    -h|--help)
      echo "Usage: remote-fetch-manifest.sh --target registry/namespace/repo:tag" >&2
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$TARGET" ]] || { echo "--target required" >&2; exit 2; }
[[ "$TARGET" == */* ]] || { echo "invalid target: $TARGET" >&2; exit 2; }

host="${TARGET%%/*}"
rest="${TARGET#*/}"
if [[ "$rest" == *:* ]]; then
  repo="${rest%:*}"
  tag="${rest##*:}"
else
  repo="$rest"
  tag="latest"
fi

auth=""
cfg="${DOCKER_CONFIG:-/root/.docker}/config.json"
if [[ -f "$cfg" ]]; then
  auth=$(jq -r --arg h "$host" '
    (.auths // {}) as $a
    | ($a[$h].auth // $a["https://" + $h].auth // $a["http://" + $h].auth // empty)
  ' "$cfg" 2>/dev/null || true)
  if [[ -z "$auth" && "$host" == "hub-pub.jdcloud.com" ]]; then
    auth=$(jq -r '(.auths // {})["hub.jdcloud.com"].auth // empty' "$cfg" 2>/dev/null || true)
  fi
fi
if [[ -z "$auth" && -n "${HARBOR_USERNAME:-}" && -n "${HARBOR_PASSWORD:-}" ]]; then
  auth=$(printf '%s:%s' "$HARBOR_USERNAME" "$HARBOR_PASSWORD" | base64 -w0)
fi

body=$(mktemp /tmp/image-sync-manifest.XXXXXX)
trap 'rm -f "$body"' EXIT

args=()
if [[ -n "$auth" ]]; then
  args=(-H "Authorization: Basic ${auth}")
fi

code=$(curl -sS -m 30 -o "$body" -w '%{http_code}' \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
  "${args[@]}" "https://${host}/v2/${repo}/manifests/${tag}" 2>/dev/null || true)

if [[ "$code" != "200" ]]; then
  echo "fetch manifest failed: HTTP ${code:-000} (${TARGET})" >&2
  exit 1
fi
cat "$body"
