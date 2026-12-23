#!/usr/bin/env bash
#
# 通过当前 images-migrate 仓库的 GitHub Actions 同步镜像：
#   改 images.yaml -> dry-run -> 分支/PR -> 合并 -> 等 workflow
#   -> 失败自动 rerun（确定性错误不重跑）-> 校验目标 manifest。
#
# 依赖：git、gh（已登录且有 repo 权限）、yq、jq、docker buildx。
#
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/../../../.." && pwd)
GIT_REMOTE="${GIT_REMOTE:-zhang}"
GH_REPO="${GH_REPO:-zhangdalei3745/images-migrate}"
YTJ_HOST="${YTJ_HOST:-ytj}"

SOURCE=""
TARGET=""
REGISTRY=""
NAMESPACE=""
PLATFORMS=""
MULTIARCH=0
SPLIT_BY_ARCH=0
ATTEMPTS=5
POLL_INTERVAL=20
TIMEOUT=14400
DRY_RUN=0
NO_MERGE=0
RUN_ID=""
RUN_URL=""
RUN_ATTEMPTS=0
SRC_RAW=""

usage() {
  cat <<'EOF'
Usage: sync-github.sh --source REF [--target PATH] [options]

Options:
  --source REF          源镜像
  --target PATH         目标路径（images.yaml 里的 target，如 ascend/vllm-ascend:v1；
                        也接受完整 registry/namespace/repo:tag）；缺省保留源仓库前缀
  --namespace NAME      Harbor 项目名；缺省沿用 images.yaml 的 target.namespace
  --registry HOST       Harbor 域名；缺省沿用 images.yaml 的 target.registry
  --multiarch           多架构源（走 imagetools inspect + create）
  --singlearch          单架构源（默认）
  --split-by-arch       多架构按平台拆成独立仓库（隐含 --multiarch）
  --platforms LIST      平台白名单，逗号分隔；缺省沿用 images.yaml 的 target.platforms
  --attempts N          workflow 最大尝试次数（含首次），默认 5
  --poll-interval SEC   轮询间隔，默认 20
  --timeout SEC         等待 workflow 完成的总超时，默认 14400（4h）
  --dry-run             只生成临时 images.yaml 并跑 scripts/sync.sh --dry-run
  --no-merge            只创建 PR，不合并、不等待 workflow
  --repo OWNER/REPO     GitHub 仓库，默认 zhangdalei3745/images-migrate
  --git-remote NAME     git remote，默认 zhang
  -h, --help            显示帮助
EOF
}

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)          SOURCE="${2:-}"; shift 2 ;;
    --source=*)        SOURCE="${1#*=}"; shift ;;
    --target)          TARGET="${2:-}"; shift 2 ;;
    --target=*)        TARGET="${1#*=}"; shift ;;
    --namespace)       NAMESPACE="${2:-}"; shift 2 ;;
    --namespace=*)     NAMESPACE="${1#*=}"; shift ;;
    --registry)        REGISTRY="${2:-}"; shift 2 ;;
    --registry=*)      REGISTRY="${1#*=}"; shift ;;
    --multiarch)       MULTIARCH=1; shift ;;
    --singlearch)      MULTIARCH=0; shift ;;
    --split-by-arch)   SPLIT_BY_ARCH=1; MULTIARCH=1; shift ;;
    --platforms)       PLATFORMS="${2:-}"; shift 2 ;;
    --platforms=*)     PLATFORMS="${1#*=}"; shift ;;
    --attempts)        ATTEMPTS="${2:-}"; shift 2 ;;
    --attempts=*)      ATTEMPTS="${1#*=}"; shift ;;
    --poll-interval)   POLL_INTERVAL="${2:-}"; shift 2 ;;
    --poll-interval=*) POLL_INTERVAL="${1#*=}"; shift ;;
    --timeout)         TIMEOUT="${2:-}"; shift 2 ;;
    --timeout=*)       TIMEOUT="${1#*=}"; shift ;;
    --dry-run)         DRY_RUN=1; shift ;;
    --no-merge)        NO_MERGE=1; shift ;;
    --repo)            GH_REPO="${2:-}"; shift 2 ;;
    --repo=*)          GH_REPO="${1#*=}"; shift ;;
    --git-remote)      GIT_REMOTE="${2:-}"; shift 2 ;;
    --git-remote=*)    GIT_REMOTE="${1#*=}"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done

[[ -n "$SOURCE" ]] || die "--source 不能为空"
[[ "$ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die "--attempts 必须是正整数"
[[ "$POLL_INTERVAL" =~ ^[1-9][0-9]*$ ]] || die "--poll-interval 必须是正整数"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "--timeout 必须是正整数"

for cmd in git gh yq jq docker; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done
docker buildx version >/dev/null 2>&1 || die "docker buildx 不可用"
gh auth status >/dev/null 2>&1 || die "gh 未登录或无权限"
git -C "$REPO_DIR" remote get-url "$GIT_REMOTE" >/dev/null 2>&1 || die "git remote 不存在: $GIT_REMOTE"

log "fetch ${GIT_REMOTE}/master"
GIT_TERMINAL_PROMPT=0 git -C "$REPO_DIR" fetch "$GIT_REMOTE" master || die "git fetch 失败"

TMP_DIR=$(mktemp -d /tmp/image-sync-github.XXXXXX)
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
mkdir -p "$TMP_DIR/gh-cache"
export XDG_CACHE_HOME="$TMP_DIR/gh-cache"

REMOTE_FETCH_SCRIPT="$SCRIPT_DIR/remote-fetch-manifest.sh"
if [[ -f "$REMOTE_FETCH_SCRIPT" ]]; then
  cp "$REMOTE_FETCH_SCRIPT" "$TMP_DIR/remote-fetch-manifest.sh"
  REMOTE_FETCH_SCRIPT="$TMP_DIR/remote-fetch-manifest.sh"
fi

BASE_YAML="$TMP_DIR/base-images.yaml"
GIT_TERMINAL_PROMPT=0 git -C "$REPO_DIR" show "${GIT_REMOTE}/master:images.yaml" > "$BASE_YAML" 2>/dev/null || {
  die "无法读取 ${GIT_REMOTE}/master:images.yaml，请确认已 fetch 且 remote 正确"
}

BASE_REGISTRY=$(yq -r '.target.registry // ""' "$BASE_YAML")
BASE_NAMESPACE=$(yq -r '.target.namespace // ""' "$BASE_YAML")
BASE_PLATFORMS=$(yq -r '.target.platforms[]?' "$BASE_YAML" | tr '\n' ',' | sed 's/,$//')

REGISTRY="${REGISTRY:-$BASE_REGISTRY}"
NAMESPACE="${NAMESPACE:-$BASE_NAMESPACE}"
[[ -n "$REGISTRY" ]] || die "target.registry 为空"
[[ -n "$NAMESPACE" ]] || die "target.namespace 为空"

if [[ -n "$PLATFORMS" ]]; then
  PLATFORMS=$(printf '%s' "$PLATFORMS" | tr ' ' ',' | sed 's/,,*/,/g; s/^,//; s/,$//')
else
  PLATFORMS="$BASE_PLATFORMS"
fi
if [[ "$SPLIT_BY_ARCH" == "1" && -z "$PLATFORMS" ]]; then
  die "--split-by-arch 需要 --platforms 或 images.yaml 中已有 target.platforms"
fi

default_target_from_source() {
  local src="$1" rest first
  [[ "$src" != *@* ]] || return 1
  rest="$src"
  first="${rest%%/*}"
  if [[ "$rest" == */* ]] && { [[ "$first" == *.* ]] || [[ "$first" == *:* ]] || [[ "$first" == "localhost" ]]; }; then
    rest="${rest#*/}"
  fi
  if [[ "$rest" == library/* ]]; then
    rest="${rest#library/}"
  fi
  printf '%s' "$rest"
}

if [[ -z "$TARGET" ]]; then
  TARGET=$(default_target_from_source "$SOURCE") || die "无法从 source 推导 target，请显式传 --target"
fi

TARGET="${TARGET#https://}"
TARGET="${TARGET#http://}"
if [[ "$TARGET" == "$REGISTRY/"* ]]; then
  TARGET="${TARGET#$REGISTRY/}"
  if [[ "$TARGET" == "$NAMESPACE/"* ]]; then
    TARGET="${TARGET#$NAMESPACE/}"
  fi
elif [[ "$TARGET" == */* ]]; then
  first="${TARGET%%/*}"
  if [[ "$first" == *.* || "$first" == *:* || "$first" == "localhost" ]]; then
    die "target 的 registry 与 images.yaml 不一致: ${first}（期望 ${REGISTRY}）"
  fi
fi
[[ "$TARGET" != *@* ]] || die "target 必须是 tag，不能是 digest"
[[ "$TARGET" == *:* ]] || TARGET="${TARGET}:latest"
TARGET_PATH="$TARGET"

generate_config_file() {
  local out="$1"
  cp "$BASE_YAML" "$out"
  REGISTRY="$REGISTRY" NAMESPACE="$NAMESPACE" yq -i '
    .target.registry = strenv(REGISTRY) |
    .target.namespace = strenv(NAMESPACE)
  ' "$out"
  if [[ -n "$PLATFORMS" ]]; then
    yq -i '.target.platforms = []' "$out"
    local p
    for p in ${PLATFORMS//,/ }; do
      [[ -n "$p" ]] || continue
      P="$p" yq -i '.target.platforms += [strenv(P)]' "$out"
    done
  fi
  yq -i '.images = []' "$out"
  SRC="$SOURCE" TGT="$TARGET_PATH" yq -i '
    .images[0].source = strenv(SRC) |
    .images[0].target = strenv(TGT)
  ' "$out"
  if [[ "$MULTIARCH" == "1" ]]; then
    yq -i '.images[0].multiarch = true' "$out"
  fi
  if [[ "$SPLIT_BY_ARCH" == "1" ]]; then
    yq -i '.images[0].split_by_arch = true' "$out"
  fi
}

run_dry_run() {
  local cfg="$1"
  echo "----- generated images.yaml -----"
  cat "$cfg"
  echo "----- scripts/sync.sh --dry-run -----"
  CONFIG_FILE="$cfg" bash "$REPO_DIR/scripts/sync.sh" --dry-run
}

generate_config_file "$TMP_DIR/images.yaml"
log "源: $SOURCE"
log "目标路径: $TARGET_PATH"
log "目标仓库: ${REGISTRY}/${NAMESPACE}"
log "模式: multiarch=$MULTIARCH split_by_arch=$SPLIT_BY_ARCH platforms=${PLATFORMS:-<all>}"

run_dry_run "$TMP_DIR/images.yaml" || die "本地 dry-run 失败"

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN 完成，未修改仓库、未创建 PR"
  exit 0
fi

cd "$REPO_DIR" || die "无法进入仓库目录: $REPO_DIR"
if ! git diff --quiet || ! git diff --cached --quiet; then
  die "工作区有未提交的已跟踪改动，请先提交或 stash 后再运行"
fi

slug=$(printf '%s' "$TARGET_PATH" | tr '/:@' '---' | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g; s/--*/-/g; s/^-//; s/-$//' | cut -c1-60)
[[ -n "$slug" ]] || slug="image"
BRANCH="sync/${slug}"
if git show-ref --verify --quiet "refs/heads/$BRANCH" || git ls-remote --exit-code --heads "$GIT_REMOTE" "$BRANCH" >/dev/null 2>&1; then
  BRANCH="${BRANCH}-$(date +%Y%m%d%H%M%S)"
fi

log "创建分支 ${BRANCH}（基于 ${GIT_REMOTE}/master）"
git checkout -b "$BRANCH" "${GIT_REMOTE}/master" || die "创建分支失败"
cp "$TMP_DIR/images.yaml" images.yaml
bash scripts/sync.sh --dry-run || die "实际 images.yaml 的 dry-run 失败"

git add images.yaml
git commit -m "task: sync ${SOURCE} to ${NAMESPACE}" >/dev/null || die "git commit 失败"
GIT_TERMINAL_PROMPT=0 git push -u "$GIT_REMOTE" "$BRANCH" >/dev/null || die "git push 失败"

PR_BODY=$(cat <<EOF
## 镜像同步请求

- source: \`${SOURCE}\`
- target: \`${REGISTRY}/${NAMESPACE}/${TARGET_PATH}\`
- multiarch: \`${MULTIARCH}\`
- split_by_arch: \`${SPLIT_BY_ARCH}\`
- platforms: \`${PLATFORMS:-<all>}\`
- route: GitHub Actions / \`scripts/sync.sh\`

本地 \`scripts/sync.sh --dry-run\` 已通过。合并后由 workflow 执行；失败自动 rerun（最多 ${ATTEMPTS} 次），完成后校验目标 manifest。
EOF
)

PR_URL=$(gh pr create --repo "$GH_REPO" --base master --head "$BRANCH" \
  --title "task: sync ${SOURCE} to ${NAMESPACE}" --body "$PR_BODY") || die "gh pr create 失败"
PR_NUM="${PR_URL##*/}"
log "PR: $PR_URL"

if [[ "$NO_MERGE" == "1" ]]; then
  log "--no-merge：PR 已创建，未合并"
  exit 0
fi

log "合并 PR #${PR_NUM}"
gh pr merge "$PR_NUM" --repo "$GH_REPO" --merge || die "gh pr merge 失败"

MERGE_SHA=$(gh pr view "$PR_NUM" --repo "$GH_REPO" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)
[[ -n "$MERGE_SHA" ]] || die "无法获取 PR merge commit"
log "merge commit: ${MERGE_SHA:0:12}"

get_run_info() {
  local sha="$1"
  gh api "repos/${GH_REPO}/actions/runs?head_sha=${sha}&per_page=20" \
    --jq '.workflow_runs[] | select(.path == ".github/workflows/sync.yml") | [.id, .status, (.conclusion // ""), (.run_attempt | tostring), (.html_url // "")] | join("|")' \
    2>/dev/null | head -1
}

is_deterministic_log() {
  printf '%s' "$1" | grep -qiE '401 Unauthorized|unauthorized to access repository|412 Precondition Failed|configured as immutable|manifest unknown|no matching platforms|split_by_arch requires target.platforms|inspect failed|skopeo missing|no such image|invalid reference format'
}

print_failed_log() {
  local run_id="$1"
  warn "最近失败日志:"
  gh run view "$run_id" --repo "$GH_REPO" --log-failed 2>/dev/null | tail -n 80 >&2 || true
}

wait_for_run() {
  local sha="$1" deadline run_info run_id status conclusion attempt url
  deadline=$(( $(date +%s) + TIMEOUT ))
  log "等待 workflow run 出现（commit ${sha:0:7}）"
  while :; do
    run_info=$(get_run_info "$sha")
    [[ -n "$run_info" ]] && break
    if (( $(date +%s) >= deadline )); then
      warn "超时：未找到 workflow run"
      return 1
    fi
    sleep 5
  done
  IFS='|' read -r run_id status conclusion attempt url <<< "$run_info"
  log "workflow run: $url (id=$run_id)"
  local rerun_count=1
  while :; do
    if [[ "$status" == "completed" ]]; then
      if [[ "$conclusion" == "success" ]]; then
        RUN_ID="$run_id"
        RUN_URL="$url"
        RUN_ATTEMPTS="$attempt"
        return 0
      fi
      if (( rerun_count >= ATTEMPTS )); then
        warn "workflow 失败（${conclusion}），已达到最大尝试次数 $ATTEMPTS"
        print_failed_log "$run_id"
        return 1
      fi
      local failed_log
      failed_log=$(gh run view "$run_id" --repo "$GH_REPO" --log-failed 2>/dev/null || true)
      if is_deterministic_log "$failed_log"; then
        warn "workflow 日志命中确定性错误，不重跑"
        printf '%s\n' "$failed_log" | tail -n 80 >&2
        return 1
      fi
      warn "workflow 失败（${conclusion}），准备第 $((rerun_count + 1))/$ATTEMPTS 次尝试"
      printf '%s\n' "$failed_log" | tail -n 20 >&2
      local old_attempt="$attempt"
      gh run rerun "$run_id" --repo "$GH_REPO" --failed >/dev/null || {
        warn "gh run rerun 失败"
        return 1
      }
      rerun_count=$((rerun_count + 1))
      local rerun_deadline=$(( $(date +%s) + 600 ))
      while :; do
        run_info=$(get_run_info "$sha")
        if [[ -n "$run_info" ]]; then
          IFS='|' read -r run_id status conclusion attempt url <<< "$run_info"
          if (( attempt > old_attempt )); then break; fi
        fi
        if (( $(date +%s) >= rerun_deadline )); then
          warn "等待 workflow 重跑启动超时"
          return 1
        fi
        sleep 5
      done
      continue
    fi
    if (( $(date +%s) >= deadline )); then
      warn "等待 workflow 完成超时（${TIMEOUT}s）"
      return 1
    fi
    sleep "$POLL_INTERVAL"
    run_info=$(get_run_info "$sha")
    if [[ -n "$run_info" ]]; then
      IFS='|' read -r run_id status conclusion attempt url <<< "$run_info"
    fi
  done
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

fetch_raw_with_retry() {
  local ref="$1" attempt=1 raw
  while (( attempt <= 8 )); do
    raw=$(docker buildx imagetools inspect --raw "$ref" 2>/dev/null || true)
    if [[ -n "$raw" ]]; then
      printf '%s' "$raw"
      return 0
    fi
    if [[ "${YTJ_VERIFY:-1}" == "1" && -f "$REMOTE_FETCH_SCRIPT" ]] && command -v ssh >/dev/null 2>&1; then
      raw=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=6 \
        "$YTJ_HOST" "bash -s -- --target $(printf '%q' "$ref")" < "$REMOTE_FETCH_SCRIPT" 2>/dev/null || true)
      if [[ -n "$raw" ]]; then
        printf '%s' "$raw"
        return 0
      fi
    fi
    sleep 5
    attempt=$((attempt + 1))
  done
  return 1
}

verify_github_target() {
  local target="$1" plat="$2"
  local tgt_raw tgt_digest src_digest
  tgt_raw=$(fetch_raw_with_retry "$target") || {
    warn "目标 manifest 不可读: $target"
    return 1
  }
  if [[ -z "$plat" ]]; then
    if [[ "$MULTIARCH" == "1" ]]; then
      jq -e '.manifests | type == "array"' >/dev/null 2>&1 <<<"$tgt_raw" || {
        warn "目标不是多架构 index: $target"
        return 1
      }
    fi
    if [[ -n "$SRC_RAW" ]] && jq -e '.config.digest' >/dev/null 2>&1 <<<"$SRC_RAW" && jq -e '.config.digest' >/dev/null 2>&1 <<<"$tgt_raw"; then
      local sc tc
      sc=$(jq -r '.config.digest' <<<"$SRC_RAW")
      tc=$(jq -r '.config.digest' <<<"$tgt_raw")
      if [[ "$sc" != "$tc" ]]; then
        warn "目标 config digest 与源不一致: src=$sc target=$tc"
        return 1
      fi
    fi
    echo "  [OK] $target"
    return 0
  fi

  if jq -e '.manifests | type == "array"' >/dev/null 2>&1 <<<"$tgt_raw"; then
    tgt_digest=$(find_platform_digest "$tgt_raw" "$plat")
    [[ -n "$tgt_digest" ]] || {
      warn "目标缺少平台 $plat: $target"
      return 1
    }
    if [[ -n "$SRC_RAW" ]] && jq -e '.manifests | type == "array"' >/dev/null 2>&1 <<<"$SRC_RAW"; then
      src_digest=$(find_platform_digest "$SRC_RAW" "$plat")
      if [[ -n "$src_digest" && "$src_digest" != "$tgt_digest" ]]; then
        warn "平台 $plat digest 不一致: src=$src_digest target=$tgt_digest"
        return 1
      fi
    fi
    echo "  [OK] $target ($plat)"
    return 0
  fi

  if [[ -n "$SRC_RAW" ]] && jq -e '.manifests | type == "array"' >/dev/null 2>&1 <<<"$SRC_RAW"; then
    src_digest=$(find_platform_digest "$SRC_RAW" "$plat")
    if [[ -n "$src_digest" ]]; then
      local src_child sc tc
      src_child=$(docker buildx imagetools inspect --raw "${SOURCE}@${src_digest}" 2>/dev/null || true)
      if [[ -n "$src_child" ]]; then
        sc=$(jq -r '.config.digest // empty' <<<"$src_child")
        tc=$(jq -r '.config.digest // empty' <<<"$tgt_raw")
        if [[ -n "$sc" && "$sc" == "$tc" ]]; then
          echo "  [OK] $target ($plat, config digest match)"
          return 0
        fi
        warn "平台 $plat config digest 不一致: src=$sc target=$tc"
        return 1
      fi
    fi
  fi
  echo "  [OK] $target ($plat)"
  return 0
}

verify_github_targets() {
  local -a target_refs=()
  local -a expected_platforms=()
  local p arch
  if [[ "$SPLIT_BY_ARCH" == "1" ]]; then
    for p in ${PLATFORMS//,/ }; do
      [[ -n "$p" ]] || continue
      arch="${p#*/}"
      arch="${arch%%/*}"
      target_refs+=("${REGISTRY}/${NAMESPACE}/${TARGET_PATH%:*}-${arch}:${TARGET_PATH##*:}")
      expected_platforms+=("$p")
    done
  else
    target_refs+=("${REGISTRY}/${NAMESPACE}/${TARGET_PATH}")
    if [[ "$MULTIARCH" == "1" && -n "$PLATFORMS" ]]; then
      for p in ${PLATFORMS//,/ }; do
        [[ -n "$p" ]] && expected_platforms+=("$p")
      done
    else
      expected_platforms+=("")
    fi
  fi

  SRC_RAW=$(docker buildx imagetools inspect --raw "$SOURCE" 2>/dev/null || true)
  if [[ -z "$SRC_RAW" ]]; then
    warn "本地无法读取源 manifest，将只校验目标存在性与平台"
  fi

  local i target plat
  for i in "${!target_refs[@]}"; do
    target="${target_refs[$i]}"
    plat="${expected_platforms[$i]}"
    verify_github_target "$target" "$plat" || return 1
  done
  return 0
}

verify_workflow_log() {
  local logfile="$TMP_DIR/run.log"
  if gh run view "$RUN_ID" --repo "$GH_REPO" --log > "$logfile" 2>/dev/null; then
    echo "----- workflow summary -----"
    grep -E 'Success: [0-9]+|Failed:  [0-9]+|\[OK\]|\[FAIL\]' "$logfile" | tail -n 30 || true
    if ! grep -Eq 'Failed:[[:space:]]+0' "$logfile"; then
      warn "workflow 日志中未找到 Failed: 0"
      return 1
    fi
  else
    warn "无法读取 workflow 日志，跳过日志汇总校验"
  fi
  return 0
}

wait_for_run "$MERGE_SHA" || die "workflow 未成功完成"
log "workflow 成功（attempt=${RUN_ATTEMPTS}）: $RUN_URL"

verify_workflow_log || die "workflow 日志汇总校验失败"
verify_github_targets || die "目标 manifest 校验失败"

echo
echo "===== Summary ====="
echo "PR:       $PR_URL"
echo "Run:      $RUN_URL"
echo "Attempts: $RUN_ATTEMPTS"
echo "Source:   $SOURCE"
echo "Targets:  ${REGISTRY}/${NAMESPACE}/${TARGET_PATH}"
echo "Status:   SUCCESS"
