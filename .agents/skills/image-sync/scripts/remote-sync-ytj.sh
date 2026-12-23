#!/usr/bin/env bash
#
# 在 ytj 上执行 nerdctl pull -> tag -> push，并做目标 digest 校验。
# 由本地 sync-ytj.sh 通过 scp + ssh 调用；也可以直接在 ytj 上运行。
#
# 设计要点：
#   - 使用独立的 containerd namespace（默认 image-sync），不碰 Docker 的 moby namespace
#   - nerdctl 固定使用 1.7.7：ytj 的 Docker 内置 containerd 较老，nerdctl 2.x 的
#     containerd.services.transfer.v1.Transfer 不可用
#   - pull / tag / push 分开重试，失败后保留本地内容，重跑可复用已下载层
#   - push 后通过 registry API 校验目标平台 manifest digest 与源一致
#
set -uo pipefail

SOURCE=""
TARGET=""
PLATFORM="linux/amd64"
PLATFORMS=""
SPLIT_BY_ARCH=0
ALL_PLATFORMS=0
ATTEMPTS=5
BASE_DELAY=15
MAX_DELAY=120
VERIFY_RETRIES=5
VERIFY_DELAY=3
NAMESPACE="image-sync"
CONTAINERD_ADDRESS="/var/run/docker/containerd/containerd.sock"
NERDCTL_BIN="${NERDCTL_BIN:-}"
KEEP_LOCAL=0
DRY_RUN=0
CURL_TIMEOUT=30
TARGET_AUTH=""
LAST_ATTEMPTS=0

usage() {
  cat <<'EOF'
Usage: remote-sync-ytj.sh --source REF --target REF [options]

Options:
  --source REF              源镜像（如 quay.io/ascend/vllm-ascend:v1）
  --target REF              目标镜像（完整地址，含 registry/namespace/repo:tag）
  --platform PLATFORM       单平台模式使用的平台，默认 linux/amd64
  --split-by-arch           按平台拆成独立仓库（repo-<arch>:tag）
  --platforms LIST          拆分平台列表，逗号或空格分隔
  --all-platforms           保留全部平台（pull/push --all-platforms）
  --attempts N              pull/tag/push 最大尝试次数，默认 5
  --base-delay SEC          首次重试等待秒数，默认 15
  --max-delay SEC           最大重试等待秒数，默认 120
  --namespace NAME          containerd namespace，默认 image-sync
  --containerd-address PATH containerd socket，默认 /var/run/docker/containerd/containerd.sock
  --nerdctl PATH            nerdctl 可执行文件路径
  --keep-local              成功后保留本地镜像
  --dry-run                 只打印计划与认证检查，不 pull/push
  -h, --help                显示帮助
EOF
}

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)              SOURCE="${2:-}"; shift 2 ;;
    --source=*)            SOURCE="${1#*=}"; shift ;;
    --target)              TARGET="${2:-}"; shift 2 ;;
    --target=*)            TARGET="${1#*=}"; shift ;;
    --platform)            PLATFORM="${2:-}"; shift 2 ;;
    --platform=*)          PLATFORM="${1#*=}"; shift ;;
    --platforms)           PLATFORMS="${2:-}"; shift 2 ;;
    --platforms=*)         PLATFORMS="${1#*=}"; shift ;;
    --split-by-arch)       SPLIT_BY_ARCH=1; shift ;;
    --all-platforms)       ALL_PLATFORMS=1; shift ;;
    --attempts)            ATTEMPTS="${2:-}"; shift 2 ;;
    --attempts=*)          ATTEMPTS="${1#*=}"; shift ;;
    --base-delay)          BASE_DELAY="${2:-}"; shift 2 ;;
    --base-delay=*)        BASE_DELAY="${1#*=}"; shift ;;
    --max-delay)           MAX_DELAY="${2:-}"; shift 2 ;;
    --max-delay=*)         MAX_DELAY="${1#*=}"; shift ;;
    --namespace)           NAMESPACE="${2:-}"; shift 2 ;;
    --namespace=*)         NAMESPACE="${1#*=}"; shift ;;
    --containerd-address)  CONTAINERD_ADDRESS="${2:-}"; shift 2 ;;
    --containerd-address=*) CONTAINERD_ADDRESS="${1#*=}"; shift ;;
    --nerdctl)             NERDCTL_BIN="${2:-}"; shift 2 ;;
    --nerdctl=*)           NERDCTL_BIN="${1#*=}"; shift ;;
    --keep-local)          KEEP_LOCAL=1; shift ;;
    --dry-run)             DRY_RUN=1; shift ;;
    -h|--help)             usage; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done

[[ -n "$SOURCE" ]] || die "--source 不能为空"
[[ -n "$TARGET" ]] || die "--target 不能为空"
[[ "$ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die "--attempts 必须是正整数"
[[ "$BASE_DELAY" =~ ^[0-9]+$ ]] || die "--base-delay 必须是非负整数"
[[ "$MAX_DELAY" =~ ^[0-9]+$ ]] || die "--max-delay 必须是非负整数"
[[ "$SPLIT_BY_ARCH" == "1" && "$ALL_PLATFORMS" == "1" ]] && die "--split-by-arch 与 --all-platforms 不能同时使用"
[[ "$TARGET" == */* ]] || die "--target 必须是完整镜像地址（registry/namespace/repo:tag）"
[[ "$TARGET" == *:* ]] || die "--target 必须带 tag"

TARGET_HOST="${TARGET%%/*}"
TARGET_REST="${TARGET#*/}"
TARGET_REPO="${TARGET_REST%:*}"
TARGET_TAG="${TARGET_REST##*:}"
[[ -n "$TARGET_HOST" && -n "$TARGET_REPO" && -n "$TARGET_TAG" ]] || die "无法解析目标地址: $TARGET"

TMP_DIR=$(mktemp -d /tmp/image-sync-ytj.XXXXXX)
chmod 700 "$TMP_DIR"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

if [[ -z "$NERDCTL_BIN" ]]; then
  if command -v nerdctl >/dev/null 2>&1; then
    NERDCTL_BIN=$(command -v nerdctl)
  elif [[ -x /usr/local/bin/nerdctl ]]; then
    NERDCTL_BIN=/usr/local/bin/nerdctl
  else
    die "nerdctl 未安装。请先在本地执行 .agents/skills/image-sync/scripts/bootstrap-ytj-nerdctl.sh"
  fi
fi
[[ -x "$NERDCTL_BIN" ]] || die "nerdctl 不可执行: $NERDCTL_BIN"
[[ -S "$CONTAINERD_ADDRESS" ]] || die "containerd socket 不存在: $CONTAINERD_ADDRESS"

NERDCTL=( "$NERDCTL_BIN" --address "$CONTAINERD_ADDRESS" --namespace "$NAMESPACE" )
if ! "${NERDCTL[@]}" version >/dev/null 2>&1; then
  die "nerdctl 无法连接 containerd（${CONTAINERD_ADDRESS}）。ytj 上应使用 nerdctl 1.7.7。"
fi
NERDCTL_VERSION=$("$NERDCTL_BIN" --version 2>/dev/null | awk '{print $3}')
case "$NERDCTL_VERSION" in
  1.*) ;;
  *) warn "当前 nerdctl 版本为 ${NERDCTL_VERSION:-unknown}；ytj 的 Docker 内置 containerd 建议使用 1.7.7，2.x 可能报 transfer service 不存在" ;;
esac

get_auth() {
  local cfg="$1" host="$2"
  jq -r --arg h "$host" '
    (.auths // {}) as $a
    | ($a[$h].auth // $a["https://" + $h].auth // $a["http://" + $h].auth // empty)
  ' "$cfg" 2>/dev/null || true
}

registry_auth_ok() {
  local auth="$1" code
  code=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' \
    -H "Authorization: Basic ${auth}" \
    "https://${TARGET_HOST}/v2/" 2>/dev/null || true)
  [[ "$code" == "200" ]]
}

setup_auth() {
  local orig_dir="${DOCKER_CONFIG:-/root/.docker}"
  local orig="$orig_dir/config.json"
  local work_dir="$TMP_DIR/docker-config"
  local work="$work_dir/config.json"
  local auth alt

  mkdir -p "$work_dir"
  chmod 700 "$work_dir"
  if [[ -f "$orig" ]]; then
    cp "$orig" "$work"
  else
    printf '{}\n' > "$work"
  fi
  chmod 600 "$work"

  if jq -e '.credsStore or .credHelpers' "$work" >/dev/null 2>&1; then
    warn "检测到 Docker credential helper；临时配置将只使用 auths，可能无法读取 helper 中的源仓库凭据"
    jq 'del(.credsStore, .credHelpers)' "$work" > "$work.tmp" && mv "$work.tmp" "$work"
    chmod 600 "$work"
  fi

  auth=$(get_auth "$work" "$TARGET_HOST")
  if [[ -z "$auth" ]]; then
    if [[ -n "${HARBOR_USERNAME:-}" && -n "${HARBOR_PASSWORD:-}" ]]; then
      auth=$(printf '%s:%s' "$HARBOR_USERNAME" "$HARBOR_PASSWORD" | base64 -w0)
      log "使用 HARBOR_USERNAME/HARBOR_PASSWORD 为目标仓库配置临时认证"
    elif [[ "$TARGET_HOST" == "hub-pub.jdcloud.com" ]]; then
      alt=$(get_auth "$work" "hub.jdcloud.com")
      if [[ -n "$alt" ]] && registry_auth_ok "$alt"; then
        auth="$alt"
        log "复用 ytj 已有 hub.jdcloud.com 凭据访问 hub-pub.jdcloud.com（仅临时配置，不落仓库）"
      fi
    fi
  fi

  [[ -n "$auth" ]] || die "目标仓库 ${TARGET_HOST} 未配置认证。请先在 ytj 执行 nerdctl login ${TARGET_HOST}，或通过环境变量传入 HARBOR_USERNAME/HARBOR_PASSWORD。"
  registry_auth_ok "$auth" || die "目标仓库认证校验失败（${TARGET_HOST}/v2/ 未返回 200）"

  jq --arg h "$TARGET_HOST" --arg a "$auth" \
    '.auths = (.auths // {}) | .auths[$h] = {"auth": $a}' \
    "$work" > "$work.tmp" && mv "$work.tmp" "$work"
  chmod 600 "$work"
  export DOCKER_CONFIG="$work_dir"
  TARGET_AUTH="$auth"
}

setup_auth

PLATFORM_LIST=()
TARGET_LIST=()
if [[ "$SPLIT_BY_ARCH" == "1" ]]; then
  [[ -n "$PLATFORMS" ]] || die "--split-by-arch 需要 --platforms（如 linux/amd64,linux/arm64/v8）"
  for p in ${PLATFORMS//,/ }; do
    [[ -n "$p" ]] && PLATFORM_LIST+=("$p")
  done
  [[ ${#PLATFORM_LIST[@]} -gt 0 ]] || die "--platforms 为空"
  for p in "${PLATFORM_LIST[@]}"; do
    arch="${p#*/}"
    arch="${arch%%/*}"
    [[ -n "$arch" ]] || die "无法解析平台架构: $p"
    TARGET_LIST+=("${TARGET%:*}-${arch}:${TARGET##*:}")
  done
elif [[ "$ALL_PLATFORMS" == "1" ]]; then
  PLATFORM_LIST=("all")
  TARGET_LIST=("$TARGET")
else
  PLATFORM_LIST=("$PLATFORM")
  TARGET_LIST=("$TARGET")
fi

log "源镜像: $SOURCE"
log "目标镜像: ${TARGET_LIST[*]}"
log "平台: ${PLATFORM_LIST[*]}"
log "nerdctl: $NERDCTL_BIN (${NERDCTL_VERSION:-unknown}), namespace=$NAMESPACE"
log "containerd: $CONTAINERD_ADDRESS"
log "重试: attempts=$ATTEMPTS base_delay=${BASE_DELAY}s max_delay=${MAX_DELAY}s"

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN: 认证与工具检查通过，不执行 pull/tag/push"
  exit 0
fi

LOCK_FILE="${IMAGE_SYNC_LOCK_FILE:-/tmp/image-sync-ytj.lock}"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "另一个 ytj 镜像同步任务正在运行（锁: ${LOCK_FILE}）"
fi

is_deterministic_error() {
  local file="$1"
  grep -qiE 'manifest unknown|not found|404 Not Found|401 Unauthorized|unauthorized|403 Forbidden|denied|no such image|invalid reference format|unsupported media type|412 Precondition Failed|configured as immutable|no matching platform|no match for platform|invalid platform|unknown service containerd\.services\.transfer\.v1\.Transfer' "$file"
}

run_with_retry() {
  local desc="$1"; shift
  local attempt=1 delay="$BASE_DELAY" logfile rc
  logfile="$TMP_DIR/retry-$(printf '%s' "$desc" | tr -c 'A-Za-z0-9_.-' '_').log"
  while :; do
    log "[$desc] 第 $attempt/$ATTEMPTS 次"
    if "$@" >"$logfile" 2>&1; then
      LAST_ATTEMPTS="$attempt"
      return 0
    else
      rc=$?
    fi
    if is_deterministic_error "$logfile"; then
      warn "[$desc] 确定性错误，不重试（rc=${rc}）"
      tail -n 30 "$logfile" >&2 || true
      LAST_ATTEMPTS="$attempt"
      return "$rc"
    fi
    if (( attempt >= ATTEMPTS )); then
      warn "[$desc] 已尝试 $ATTEMPTS 次仍失败（rc=${rc}）"
      tail -n 40 "$logfile" >&2 || true
      LAST_ATTEMPTS="$attempt"
      return "$rc"
    fi
    warn "[$desc] 失败（rc=${rc}），${delay}s 后重试"
    tail -n 5 "$logfile" >&2 || true
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
    if (( delay > MAX_DELAY )); then delay="$MAX_DELAY"; fi
  done
}

inspect_source() {
  local plat="$1"
  if [[ -n "$plat" && "$plat" != "all" ]]; then
    "${NERDCTL[@]}" image inspect --mode native --format '{{json .}}' --platform "$plat" "$SOURCE" 2>/dev/null
  else
    "${NERDCTL[@]}" image inspect --mode native --format '{{json .}}' "$SOURCE" 2>/dev/null
  fi
}

find_platform_digest() {
  local body="$1" desired="$2"
  local os arch variant
  os=$(printf '%s' "$desired" | cut -d/ -f1)
  arch=$(printf '%s' "$desired" | cut -d/ -f2)
  variant=$(printf '%s' "$desired" | cut -d/ -f3-)
  jq -r --arg os "$os" --arg arch "$arch" --arg variant "$variant" '
    .manifests[]?
    | select(.platform.os == $os and .platform.architecture == $arch)
    | select(
        ($variant == "" and (.platform.variant == null or .platform.variant == ""))
        or ($variant != "" and .platform.variant == $variant)
        or ($arch == "arm64" and ($variant == "v8" or $variant == "")
            and (.platform.variant == "v8" or .platform.variant == null or .platform.variant == ""))
      )
    | .digest
  ' <<<"$body" | head -1
}

fetch_manifest_ref() {
  local host="$1" repo="$2" reference="$3" out="$4" hdr="$5"
  local url="https://${host}/v2/${repo}/manifests/${reference}"
  local code
  local -a auth_args=()
  if [[ -n "$TARGET_AUTH" ]]; then
    auth_args=(-H "Authorization: Basic ${TARGET_AUTH}")
  fi
  code=$(curl -sS -m "$CURL_TIMEOUT" -o "$out" -D "$hdr" -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "${auth_args[@]}" "$url" 2>/dev/null || true)
  [[ "$code" == "200" ]]
}

fetch_target_manifest() {
  local target="$1" out="$2" hdr="$3"
  local host="${target%%/*}" rest="${target#*/}" repo tag
  if [[ "$rest" == *:* ]]; then
    repo="${rest%:*}"
    tag="${rest##*:}"
  else
    repo="$rest"
    tag="latest"
  fi
  fetch_manifest_ref "$host" "$repo" "$tag" "$out" "$hdr"
}

verify_target() {
  local target="$1" plat="$2" all="$3"
  local src_json src_manifest_digest src_config_digest
  local body="$TMP_DIR/verify-body.json" hdr="$TMP_DIR/verify-headers.txt"
  local child="$TMP_DIR/verify-child.json"
  local target_host="${target%%/*}" target_rest="${target#*/}" target_repo
  if [[ "$target_rest" == *:* ]]; then
    target_repo="${target_rest%:*}"
  else
    target_repo="$target_rest"
  fi

  if [[ "$all" == "1" ]]; then
    src_json=$(inspect_source "all")
  else
    src_json=$(inspect_source "$plat")
  fi
  if [[ -z "$src_json" ]] || ! jq -e . >/dev/null 2>&1 <<<"$src_json"; then
    warn "无法 inspect 源镜像: $SOURCE"
    return 1
  fi
  src_manifest_digest=$(jq -r '.ManifestDesc.digest // empty' <<<"$src_json")
  src_config_digest=$(jq -r '.ImageConfigDesc.digest // empty' <<<"$src_json")

  if ! fetch_target_manifest "$target" "$body" "$hdr"; then
    warn "目标 manifest 尚不可读: $target"
    return 1
  fi

  if jq -e '.manifests | type == "array"' "$body" >/dev/null 2>&1; then
    if [[ "$all" == "1" ]]; then
      local src_digests tgt_digests missing
      src_digests=$(jq -r '.Index.manifests[]? | select(.platform != null and .platform.os != "unknown" and .platform.architecture != "unknown") | .digest' <<<"$src_json" | sort -u)
      tgt_digests=$(jq -r '.manifests[]? | select(.platform != null and .platform.os != "unknown" and .platform.architecture != "unknown") | .digest' "$body" | sort -u)
      missing=$(comm -23 <(printf '%s\n' "$src_digests") <(printf '%s\n' "$tgt_digests") | head -1)
      if [[ -n "$missing" ]]; then
        warn "目标 index 缺少源平台 manifest: $missing"
        return 1
      fi
      return 0
    fi

    local tgt_digest
    tgt_digest=$(find_platform_digest "$(cat "$body")" "$plat")
    if [[ -z "$tgt_digest" ]]; then
      warn "目标 index 中找不到平台 $plat: $target"
      return 1
    fi
    if [[ -n "$src_manifest_digest" && "$tgt_digest" == "$src_manifest_digest" ]]; then
      return 0
    fi

    if ! fetch_manifest_ref "$target_host" "$target_repo" "$tgt_digest" "$child" "$hdr"; then
      warn "无法读取目标平台 manifest: $tgt_digest"
      return 1
    fi
    local tgt_config
    tgt_config=$(jq -r '.config.digest // empty' "$child")
    if [[ -n "$src_config_digest" && "$tgt_config" == "$src_config_digest" ]]; then
      return 0
    fi
    warn "目标平台内容与源不一致: target_manifest=$tgt_digest target_config=$tgt_config src_manifest=$src_manifest_digest src_config=$src_config_digest"
    return 1
  fi

  if [[ "$all" == "1" ]] && jq -e '.Index.manifests | type == "array"' >/dev/null 2>&1 <<<"$src_json"; then
    warn "源为多架构，但目标不是 index: $target"
    return 1
  fi

  local tgt_digest tgt_config
  tgt_digest=$(grep -i '^docker-content-digest:' "$hdr" | head -1 | awk '{print $2}' | tr -d '\r')
  if [[ -z "$tgt_digest" ]]; then
    tgt_digest="sha256:$(sha256sum "$body" | awk '{print $1}')"
  fi
  if [[ -n "$src_manifest_digest" && "$tgt_digest" == "$src_manifest_digest" ]]; then
    return 0
  fi
  tgt_config=$(jq -r '.config.digest // empty' "$body")
  if [[ -n "$src_config_digest" && "$tgt_config" == "$src_config_digest" ]]; then
    return 0
  fi
  warn "目标内容与源不一致: target_manifest=$tgt_digest target_config=$tgt_config src_manifest=$src_manifest_digest src_config=$src_config_digest"
  return 1
}

verify_with_retry() {
  local attempt=1
  while (( attempt <= VERIFY_RETRIES )); do
    if verify_target "$@"; then
      return 0
    fi
    if (( attempt < VERIFY_RETRIES )); then
      warn "目标校验失败，${VERIFY_DELAY}s 后重试（${attempt}/${VERIFY_RETRIES}）"
      sleep "$VERIFY_DELAY"
    fi
    attempt=$((attempt + 1))
  done
  return 1
}

declare -a SUCCESS=()
declare -a FAILED=()

if [[ "$ALL_PLATFORMS" == "1" ]]; then
  log "===== 全平台模式: $SOURCE -> $TARGET ====="
  if ! run_with_retry "pull all-platforms" "${NERDCTL[@]}" pull --quiet --all-platforms --unpack=false "$SOURCE"; then
    FAILED+=("$SOURCE (all-platforms) -> $TARGET (pull failed)")
  elif ! run_with_retry "tag $TARGET" "${NERDCTL[@]}" tag "$SOURCE" "$TARGET"; then
    FAILED+=("$SOURCE (all-platforms) -> $TARGET (tag failed)")
  elif ! run_with_retry "push $TARGET" "${NERDCTL[@]}" push --quiet --all-platforms "$TARGET"; then
    FAILED+=("$SOURCE (all-platforms) -> $TARGET (push failed)")
  elif ! verify_with_retry "$TARGET" "all" "1"; then
    FAILED+=("$SOURCE (all-platforms) -> $TARGET (verify failed)")
  else
    SUCCESS+=("$SOURCE (all-platforms) -> $TARGET (attempts=$LAST_ATTEMPTS)")
    if [[ "$KEEP_LOCAL" != "1" ]]; then
      "${NERDCTL[@]}" rmi "$TARGET" >/dev/null 2>&1 || true
      "${NERDCTL[@]}" rmi "$SOURCE" >/dev/null 2>&1 || true
    fi
  fi
else
  total=${#TARGET_LIST[@]}
  for idx in "${!TARGET_LIST[@]}"; do
    plat="${PLATFORM_LIST[$idx]}"
    tgt="${TARGET_LIST[$idx]}"
    log "===== [$((idx + 1))/$total] $SOURCE ($plat) -> $tgt ====="
    if ! run_with_retry "pull $plat" "${NERDCTL[@]}" pull --quiet --platform "$plat" --unpack=false "$SOURCE"; then
      FAILED+=("$SOURCE ($plat) -> $tgt (pull failed)")
      continue
    fi
    if ! run_with_retry "tag $tgt" "${NERDCTL[@]}" tag "$SOURCE" "$tgt"; then
      FAILED+=("$SOURCE ($plat) -> $tgt (tag failed)")
      continue
    fi
    if ! run_with_retry "push $tgt" "${NERDCTL[@]}" push --quiet --platform "$plat" "$tgt"; then
      FAILED+=("$SOURCE ($plat) -> $tgt (push failed)")
      continue
    fi
    if ! verify_with_retry "$tgt" "$plat" "0"; then
      FAILED+=("$SOURCE ($plat) -> $tgt (verify failed)")
      continue
    fi
    SUCCESS+=("$SOURCE ($plat) -> $tgt (attempts=$LAST_ATTEMPTS)")
    if [[ "$KEEP_LOCAL" != "1" ]]; then
      "${NERDCTL[@]}" rmi "$tgt" >/dev/null 2>&1 || true
      "${NERDCTL[@]}" rmi "$SOURCE" >/dev/null 2>&1 || true
    fi
  done
fi

echo
echo "===== Summary ====="
echo "Success: ${#SUCCESS[@]}"
for x in "${SUCCESS[@]}"; do echo "  [OK]   $x"; done
echo "Failed:  ${#FAILED[@]}"
for x in "${FAILED[@]}"; do echo "  [FAIL] $x"; done

[[ "${#FAILED[@]}" -eq 0 ]]
