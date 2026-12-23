# ytj + nerdctl 环境说明

## 实测环境（2026-12-23）

- SSH：`ssh ytj`（`~/.ssh/config` 中 `Host ytj`，root）
- 主机：`likui34-node01`，openEuler 22.03 LTS SP1，`x86_64`
- Docker：19.03.15，Docker Root Dir `/export/docker`，overlay2
- containerd：Docker 内置，版本 `ea765ab`，socket
  `/var/run/docker/containerd/containerd.sock`
- 初始状态（bootstrap 前）：没有 `nerdctl`，也没有独立 `containerd` 服务；
  bootstrap 后 `/usr/local/bin/nerdctl` 为 1.7.7
- 根分区：约 173 GB 可用
- 网络：`quay.io` 可达；`registry-1.docker.io` 直连超时；Harbor 可达
- Harbor 认证：`/root/.docker/config.json` 中已有 `hub.jdcloud.com`；
  同一凭据可访问 `hub-pub.jdcloud.com`（脚本用临时 `DOCKER_CONFIG` 复用，不写入仓库）

## 为什么固定 nerdctl 1.7.7

实测 nerdctl 2.4.4 连接 ytj 的 Docker 内置 containerd 时，`pull` 可以工作，
但 `push` 报：

```text
level=fatal msg="unknown service containerd.services.transfer.v1.Transfer"
```

nerdctl 1.7.7 的 pull/tag/push 均可用：

- `pull --unpack=false --platform linux/amd64` 成功
- `pull --unpack=false --platform linux/arm64/v8` 成功（在 amd64 主机上）
- `push --platform linux/amd64` 成功，目标为单平台 OCI index
- 目标 registry API 可读回 manifest，平台 manifest digest 与源一致

`bootstrap-ytj-nerdctl.sh` 会把 1.7.7 安装到 `/usr/local/bin/nerdctl` 并校验 sha256。

## namespace 与 socket

```bash
nerdctl \
  --address /var/run/docker/containerd/containerd.sock \
  --namespace image-sync \
  images
```

- 不要用 `--namespace moby`：那是 Docker 的 namespace，混用会干扰 Docker 镜像记录。
- `image-sync` 是独立 namespace，与 Docker 的镜像列表隔离；containerd content store 共享。
- 默认成功后清理本地源/目标镜像；`--keep-local` 可保留，便于排查或续传。

## 认证

脚本按以下顺序解析目标认证：

1. 原始 Docker config（`DOCKER_CONFIG` 或 `/root/.docker/config.json`）里目标 host 的 `auths`；
2. 环境变量 `HARBOR_USERNAME` / `HARBOR_PASSWORD`；
3. 目标为 `hub-pub.jdcloud.com` 时，复用已有 `hub.jdcloud.com` 的 auth（先用 `/v2/` 验证 200）。

解析结果写入本次运行的临时 `DOCKER_CONFIG`，权限 600，退出时删除。
仓库内不保存任何凭据。

## 源镜像可达性

ytj 直连 Docker Hub 会超时。可选：

- 使用 quay.io / ghcr.io 等可达源；
- 使用已有镜像源地址作为 `--source`，例如 `docker.1ms.run/lmsysorg/sglang:v1`；
- 或改走 GitHub Actions（runner 可访问 Docker Hub）。

## 长任务

大镜像 push 可能持续数小时。建议：

- 在后台 job 中执行，定期看日志；
- SSH 已带 `ServerAliveInterval=30` / `ServerAliveCountMax=20`；
- 不要用短超时杀进程；失败后重跑会复用 containerd 已下载内容。
