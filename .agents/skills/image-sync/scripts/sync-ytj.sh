#!/usr/bin/env bash
#
# 本地入口：通过 SSH 在 ytj 上用 nerdctl 执行 pull -> tag -> push。
# 真正的重试与校验逻辑在 remote-sync-ytj.sh 中，脚本会被复制到 ytj 临时目录执行。
#
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REMOTE_SCRIPT="$SCRIPT_DIR/remote-sync-ytj.sh"
SSH_HOST="${YTJ_HOST:-ytj}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=20)
BOOTSTRAP=0
FORWARD_ARGS=()

usage() {
  cat <<'EOF'
Usage: sync-ytj.sh [--host ytj] [--install-nerdctl] --source REF --target REF [remote options]

本地选项:
  --host HOST            SSH 主机，默认 ytj（也可用 YTJ_HOST）
  --install-nerdctl      同步前在 ytj 安装/校验 nerdctl 1.7.7
  -h, --help             显示帮助

其余参数原样传给 remote-sync-ytj.sh，例如:
  --platform linux/amd64
  --split-by-arch --platforms linux/amd64,linux/arm64/v8
  --all-platforms
  --attempts 5 --base-delay 15
  --dry-run
  --keep-local
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)             SSH_HOST="${2:-}"; shift 2 ;;
    --host=*)           SSH_HOST="${1#*=}"; shift ;;
    --install-nerdctl)  BOOTSTRAP=1; shift ;;
    -h|--help)          usage; exit 0 ;;
    *)                  FORWARD_ARGS+=("$1"); shift ;;
  esac
done

[[ -f "$REMOTE_SCRIPT" ]] || { echo "remote script not found: $REMOTE_SCRIPT" >&2; exit 1; }
command -v ssh >/dev/null 2>&1 || { echo "ssh not found" >&2; exit 1; }
command -v scp >/dev/null 2>&1 || { echo "scp not found" >&2; exit 1; }

if [[ "$BOOTSTRAP" == "1" ]]; then
  bash "$SCRIPT_DIR/bootstrap-ytj-nerdctl.sh" --host "$SSH_HOST" || exit $?
fi

REMOTE_TMP="/tmp/image-sync-ytj-$$.sh"
cleanup() {
  ssh "${SSH_OPTS[@]}" "$SSH_HOST" "rm -f $(printf '%q' "$REMOTE_TMP")" >/dev/null 2>&1 || true
}
trap cleanup EXIT

scp -q "${SSH_OPTS[@]}" "$REMOTE_SCRIPT" "${SSH_HOST}:${REMOTE_TMP}" || {
  echo "failed to copy remote script to ${SSH_HOST}" >&2
  exit 1
}

REMOTE_CMD="bash $(printf '%q' "$REMOTE_TMP")"
for arg in "${FORWARD_ARGS[@]}"; do
  REMOTE_CMD+=" $(printf '%q' "$arg")"
done

ssh "${SSH_OPTS[@]}" "$SSH_HOST" "$REMOTE_CMD"
