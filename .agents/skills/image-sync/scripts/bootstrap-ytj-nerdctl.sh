#!/usr/bin/env bash
#
# 在 ytj 上安装与 Docker 内置 containerd 兼容的 nerdctl 1.7.7。
# ytj 当前没有 nerdctl；nerdctl 2.x 会调用 containerd transfer service，
# 而 ytj 的 Docker 内置 containerd（ea765ab）没有该服务，因此固定 1.7.7。
#
set -uo pipefail

SSH_HOST="${YTJ_HOST:-ytj}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=20)
VERSION="1.7.7"
TARBALL_NAME="nerdctl-${VERSION}-linux-amd64.tar.gz"
URL="https://github.com/containerd/nerdctl/releases/download/v${VERSION}/${TARBALL_NAME}"
SHA256="298bb95aee485b24d566115ef7e4e90951dd232447b05de5646a652a23db70a9"
REMOTE_BIN="/usr/local/bin/nerdctl"
CONTAINERD_ADDRESS="/var/run/docker/containerd/containerd.sock"

usage() {
  cat <<'EOF'
Usage: bootstrap-ytj-nerdctl.sh [--host ytj]

在 ytj 安装 nerdctl 1.7.7 到 /usr/local/bin/nerdctl。
可用环境变量 NERDCTL_TARBALL 指定本地已下载的 tarball，避免重复下载。
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) SSH_HOST="${2:-}"; shift 2 ;;
    --host=*) SSH_HOST="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

echo "==> 检查 ${SSH_HOST} 上的 nerdctl"
REMOTE_CHECK=$(ssh "${SSH_OPTS[@]}" "$SSH_HOST" '
  set +e
  if command -v nerdctl >/dev/null 2>&1; then
    v=$(nerdctl --version 2>/dev/null | awk "{print \$3}")
    echo "INSTALLED:$v"
  else
    echo "MISSING"
  fi
  uname -m
' 2>/dev/null || true)

if printf '%s\n' "$REMOTE_CHECK" | grep -q "^INSTALLED:${VERSION}$"; then
  echo "nerdctl ${VERSION} 已安装，无需重复安装"
  exit 0
fi

ARCH=$(printf '%s\n' "$REMOTE_CHECK" | tail -1)
if [[ "$ARCH" != "x86_64" ]]; then
  echo "ERROR: 当前只支持 x86_64 ytj，检测到: ${ARCH:-unknown}" >&2
  exit 1
fi

TMP_DIR=$(mktemp -d /tmp/nerdctl-bootstrap.XXXXXX)
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

TARBALL="$TMP_DIR/$TARBALL_NAME"
if [[ -n "${NERDCTL_TARBALL:-}" && -f "${NERDCTL_TARBALL}" ]]; then
  cp "${NERDCTL_TARBALL}" "$TARBALL"
  echo "==> 使用本地 tarball: ${NERDCTL_TARBALL}"
else
  echo "==> 下载 nerdctl ${VERSION}"
  curl -fL --retry 3 --connect-timeout 15 -o "$TARBALL" "$URL" || {
    echo "ERROR: 下载失败: $URL" >&2
    exit 1
  }
fi

ACTUAL_SHA=$(sha256_file "$TARBALL")
if [[ "$ACTUAL_SHA" != "$SHA256" ]]; then
  echo "ERROR: sha256 不匹配: got=$ACTUAL_SHA want=$SHA256" >&2
  exit 1
fi
echo "==> sha256 校验通过"

REMOTE_TARBALL="/tmp/${TARBALL_NAME}.$$"
scp -q "${SSH_OPTS[@]}" "$TARBALL" "${SSH_HOST}:${REMOTE_TARBALL}" || {
  echo "ERROR: scp 到 ${SSH_HOST} 失败" >&2
  exit 1
}

ssh "${SSH_OPTS[@]}" "$SSH_HOST" "
  set -e
  got=\$(sha256sum $(printf '%q' "$REMOTE_TARBALL") | awk '{print \$1}')
  if [ \"\$got\" != \"$SHA256\" ]; then
    echo \"ERROR: remote sha256 mismatch: \$got\" >&2
    rm -f $(printf '%q' "$REMOTE_TARBALL")
    exit 1
  fi
  tmpdir=\$(mktemp -d /tmp/nerdctl-install.XXXXXX)
  tar -xzf $(printf '%q' "$REMOTE_TARBALL") -C \"\$tmpdir\" nerdctl
  install -m 0755 \"\$tmpdir/nerdctl\" $(printf '%q' "$REMOTE_BIN")
  rm -rf \"\$tmpdir\" $(printf '%q' "$REMOTE_TARBALL")
  $(printf '%q' "$REMOTE_BIN") --version
  $(printf '%q' "$REMOTE_BIN") --address $(printf '%q' "$CONTAINERD_ADDRESS") --namespace image-sync version >/dev/null
  echo 'nerdctl 安装并连接 containerd 校验通过'
" || {
  echo "ERROR: 远程安装失败" >&2
  exit 1
}

echo "==> 完成：${SSH_HOST}:${REMOTE_BIN} 已安装 nerdctl ${VERSION}"
