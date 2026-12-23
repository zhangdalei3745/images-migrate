---
name: image-sync
description: "把外部镜像同步到 Harbor。支持提交 MR 到当前 images-migrate 仓库由 GitHub Actions 执行，也支持 SSH ytj 用 nerdctl 直接 pull -> tag -> push。包含路由选择、双架构拆仓库、分阶段重试、目标 digest 校验与交付自验。当用户要求同步/搬运镜像、加 images.yaml、重跑 workflow，或用 ytj/nerdctl 直传时使用。"
---

# 镜像同步（GitHub Actions / ytj nerdctl）

把公网或私有 registry 的镜像搬到自建 Harbor。两条路径共用同一套命名、校验和重试口径；
按用户要求、镜像形态和网络可达性选一条执行，不要把“提交成功”当成“同步完成”。

## 默认值与命名

- 仓库：当前 `images-migrate` 仓库（`git rev-parse --show-toplevel`）
- 默认 registry：`hub-pub.jdcloud.com`
- 默认 namespace：`tpaas-test`（以用户当次说明或 `images.yaml` 为准）
- 最终地址：`<registry>/<namespace>/<target_path>`
- 未显式给 target 时保留源仓库前缀：
  - `quay.io/ascend/vllm-ascend:v1` → `ascend/vllm-ascend:v1`
  - `lmsysorg/sglang:v1` → `lmsysorg/sglang:v1`
  - `docker.io/library/alpine:3.19` → `alpine:3.19`
- 双架构（用户要求 amd64 + arm64 都要）必须拆成独立仓库：
  - GitHub 路线：`target` 写基础名，`split_by_arch: true`，由 `scripts/sync.sh` 追加 `-amd64` / `-arm64`
  - ytj 路线：`--target` 同样写基础名，加 `--split-by-arch --platforms linux/amd64,linux/arm64/v8`，脚本追加后缀
  - 示例：`ascend/vllm-ascend-openeuler24:v1` →
    `.../ascend/vllm-ascend-openeuler24-amd64:v1` +
    `.../ascend/vllm-ascend-openeuler24-arm64:v1`
- `split_by_arch` 只对多架构源有意义；不要手写 `-amd64` / `-arm64` 到 `target` 或 `--target` 里。

## 选路线

| 场景 | 选择 | 原因 |
|---|---|---|
| 用户说“提交到当前项目 / 提 MR / 走 Actions / 重跑 workflow” | GitHub Actions | 可审计、走仓库既有 `scripts/sync.sh` |
| 用户说“ssh ytj / nerdctl / 直连 / 不等 Actions” | ytj | 本机直连 Harbor，pull/tag/push 可控 |
| 多架构且要保留 manifest list（不拆仓库） | 优先 GitHub Actions | `imagetools inspect --raw` + `create` 是仓库既有路径 |
| 双架构拆仓库 | 两条都支持；默认 GitHub，急用可 ytj | ytj 逐平台 pull/push 并校验 |
| 单架构 | 两条都支持；源在 ytj 可达且认证就绪时 ytj 更快 | 少一次 PR/runner 排队 |
| 源是 Docker Hub，且 ytj 直连超时 | GitHub Actions，或改用 ytj 可达的镜像源 | ytj 实测直连 `registry-1.docker.io` 超时 |
| 源需要私有凭据 | GitHub Secrets，或 ytj 已有 Docker config | 不把凭据写进仓库 |
| 目标 tag 已存在且开了不可变规则 | 停止并让用户放开规则/换 tag | 412 是确定性错误，重试无意义 |

> 路线切换要显式说明。不要 GitHub 失败后静默改走 ytj，反之亦然。

## 执行前检查

1. **源 tag 存在**：用 registry API 或 `docker buildx imagetools inspect` 核实；不要拿不存在的 tag 去重试。
2. **目标 tag 状态**：已存在且项目开了 immutable 时，先让用户处理；否则会 412。
3. **网络可达**：
   - GitHub：`gh auth status`、remote `zhang` 可 push。
   - ytj：`ssh -o BatchMode=yes ytj 'curl -sS -m 10 -o /dev/null -w "%{http_code}\n" https://<源registry>/v2/'`
   - ytj 上 Docker Hub 直连不可用；quay.io 可达。可用镜像源（如 `docker.1ms.run/...`、`docker.m.daocloud.io/...`）作为 `--source`。
4. **认证**：
   - GitHub：Secrets `HARBOR_USERNAME` / `HARBOR_PASSWORD`；本地 `gh` 已登录。
   - ytj：`/root/.docker/config.json` 或 `DOCKER_CONFIG`；脚本会自动复用 `hub.jdcloud.com` 凭据访问 `hub-pub.jdcloud.com`（临时配置，不落仓库），也支持 `HARBOR_USERNAME`/`HARBOR_PASSWORD` 环境变量。
5. **工作区干净**（GitHub 路线）：已跟踪文件不能有未提交改动；脚本会基于 `zhang/master` 新建分支。

## 路线 A：GitHub Actions（提 MR）

### 自动脚本（推荐）

```bash
# 只生成临时 images.yaml 并跑 scripts/sync.sh --dry-run，不改仓库
bash .agents/skills/image-sync/scripts/sync-github.sh \
  --source quay.io/ascend/vllm-ascend:v1 \
  --target ascend/vllm-ascend:v1 \
  --multiarch --split-by-arch --dry-run

# 真同步：建分支 -> PR -> 合并 -> 等 workflow -> 失败自动 rerun -> 校验目标
bash .agents/skills/image-sync/scripts/sync-github.sh \
  --source quay.io/ascend/vllm-ascend:v1 \
  --target ascend/vllm-ascend:v1 \
  --multiarch --split-by-arch --attempts 5

# 只开 PR 不合并，便于人工 review
bash .agents/skills/image-sync/scripts/sync-github.sh \
  --source lmsysorg/sglang:v1.0.1 \
  --target lmsysorg/sglang:v1.0.1 \
  --multiarch --split-by-arch --no-merge
```

脚本行为：

1. 读取 `zhang/master:images.yaml` 的 registry/namespace/platforms。
2. 生成临时 `images.yaml`，先跑 `scripts/sync.sh --dry-run`。
3. 新建 `sync/<slug>` 分支，只改 `images.yaml`，提交并 push。
4. `gh pr create` → `gh pr merge --merge`。
5. 等待该 merge commit 的 `sync.yml` run；失败时检查日志，确定性错误不重跑，其余 `gh run rerun --failed`，最多 `--attempts` 次。
6. workflow 成功后校验日志 `Failed: 0` 与目标 manifest/平台 digest。

### 手动兜底

```bash
export PATH="/opt/homebrew/bin:$PATH"
GIT_TERMINAL_PROMPT=0 git fetch zhang master
git checkout master && git merge --ff-only zhang/master
git checkout -b sync/<简短描述>

# 编辑 images.yaml：images 列表只保留本次要同步的条目
bash scripts/sync.sh --dry-run
git add images.yaml && git commit -m "task: sync <source> to <namespace>"
GIT_TERMINAL_PROMPT=0 git push zhang <branch>
gh pr create --repo zhangdalei3745/images-migrate --base master --head <branch> \
  --title "task: sync ..." --body "..."
gh pr merge <PR号> --repo zhangdalei3745/images-migrate --merge
```

合并到 master 后由 `.github/workflows/sync.yml` 执行。不要改 workflow 的 `paths` 触发范围。

## 路线 B：SSH ytj + nerdctl（pull → tag → push）

### 一次性准备

```bash
bash .agents/skills/image-sync/scripts/bootstrap-ytj-nerdctl.sh
```

- 在 ytj 安装固定版本 **nerdctl 1.7.7** 到 `/usr/local/bin/nerdctl`。
- 必须用 1.7.7：ytj 的 Docker 内置 containerd 较老，nerdctl 2.x 会报
  `unknown service containerd.services.transfer.v1.Transfer`。
- 使用 Docker 的 containerd socket：`/var/run/docker/containerd/containerd.sock`；
  独立 namespace：`image-sync`（不要用 `moby`，避免和 Docker 镜像/容器混在一起）。
- 若 nerdctl 已在 PATH，脚本会跳过安装；可用 `NERDCTL_TARBALL` 指定本地 tarball。

### 单平台

```bash
# 先 dry-run：检查 SSH、nerdctl、containerd、目标认证
bash .agents/skills/image-sync/scripts/sync-ytj.sh \
  --source quay.io/prometheus/busybox:latest \
  --target hub-pub.jdcloud.com/tpaas-test/probe/busybox:latest \
  --platform linux/amd64 --dry-run

# 真同步（默认最多 5 次，15s 起指数退避，上限 120s）
bash .agents/skills/image-sync/scripts/sync-ytj.sh \
  --source quay.io/prometheus/busybox:latest \
  --target hub-pub.jdcloud.com/tpaas-test/probe/busybox:latest \
  --platform linux/amd64 --attempts 5
```

### 双架构拆仓库

```bash
bash .agents/skills/image-sync/scripts/sync-ytj.sh \
  --source quay.io/ascend/vllm-ascend:v1 \
  --target hub-pub.jdcloud.com/tpaas-test/ascend/vllm-ascend:v1 \
  --split-by-arch --platforms linux/amd64,linux/arm64/v8 \
  --attempts 5
```

会依次产出：

- `hub-pub.jdcloud.com/tpaas-test/ascend/vllm-ascend-amd64:v1`
- `hub-pub.jdcloud.com/tpaas-test/ascend/vllm-ascend-arm64:v1`

### 保留全部平台

```bash
bash .agents/skills/image-sync/scripts/sync-ytj.sh \
  --source quay.io/.../image:tag \
  --target hub-pub.jdcloud.com/tpaas-test/.../image:tag \
  --all-platforms --attempts 5
```

> 多架构 manifest list 场景优先 GitHub Actions；ytj 的 `--all-platforms` 仅作直连兜底。

### ytj 脚本的重试与校验

- 阶段：`pull` → `tag` → `push` → `verify`，每阶段独立重试；失败时保留本地内容，重跑可复用已下载层。
- 默认 `--attempts 5`，退避 `15s → 30s → 60s → 120s`（上限 `--max-delay`）。
- 确定性错误（401/403、404/not found、manifest unknown、412 immutable、no matching platform、transfer service 不存在）快速失败，不空转。
- 成功后用 registry API 校验：目标平台 manifest digest 与源一致；不一致时回退比较 config digest。
- 默认成功后清理 `image-sync` namespace 里的本地源/目标镜像；`--keep-local` 可保留。
- 用 `/tmp/image-sync-ytj.lock` 串行化，避免并发抢带宽。
- 大镜像耗时可能数小时；在后台 job 里跑并持续看日志，不要用短超时杀进程。

## 重试与“最终完成”判据

### GitHub Actions

- 仓库 `scripts/sync.sh` 的 `retry_push` 已对 push 做最多 3 次、30s 起翻倍重试；
  412 / 401 / manifest unknown 等确定性错误不重试。
- 外层 `sync-github.sh` 对失败的 workflow 最多重跑 `--attempts` 次（默认 5，含首次）；
  命中确定性错误直接停止并输出失败日志。
- 只有同时满足以下条件才可报告成功：
  1. workflow `completed/success`；
  2. 日志出现 `Failed: 0` 和对应 `[OK]`；
  3. 目标 manifest 可读，平台 digest 与源一致（或 config digest 一致）。
     目标校验优先用本地 `docker buildx imagetools inspect`；本地 Harbor 凭据不可用时，
     自动通过 SSH ytj 调 registry API（`scripts/remote-fetch-manifest.sh`）兜底。

### ytj nerdctl

- 只有 `verify_target` 通过才算成功；脚本 summary 必须 `Failed: 0`。
- 达到最大尝试次数仍失败时，报告失败阶段、最后错误行、已尝试次数；
  不要用“已 push”或“命令返回 0”代替校验。
- 需要继续重试时，先修复确定性原因（认证/不可变 tag/源 tag/平台），再重跑脚本；
  已下载层会复用。

## 交付前自验（必做）

1. **dry-run 必须过**：`Failed: 0`，目标地址、平台、split 后缀逐条核对。
2. **真同步必须盯到终态**：
   - GitHub：run `completed/success`，日志 `Success: N` / `Failed: 0`，目标 manifest 校验通过。
   - ytj：脚本 summary `Failed: 0`，目标 digest 校验通过。
3. **失败要看具体错误行**：401 / 412 / stream error / IPv6 / inspect failed / transfer service / no match platform。
4. **不要只看“PR 已合并”或“push 命令返回 0”**。

## 交付报告模板

```text
同步完成
- 路线：GitHub Actions（run URL）/ ytj nerdctl
- 源：<source>
- 目标：<target1>、<target2>
- 平台：linux/amd64、linux/arm64/v8
- 重试：第 N 次成功（或：首次成功）
- 校验：目标 manifest digest / config digest 匹配；workflow Failed: 0
```

## 红线

- 仓库内任何文件不得出现明文密码/token。
- 不改 `.github/workflows/sync.yml` 的 `paths` 触发范围。
- 不把 `moby` namespace 当同步工作区，不删除 Docker 已有镜像/容器。
- 不在确定性错误上无限重试；不在未校验目标前宣称完成。
- 不并发跑多个大镜像同步（GitHub Actions 之间也会抢 Harbor 带宽）。
- 不为兼容旧用法保留废弃字段；改 schema 时同步升级 `images.yaml`。

更多环境细节与排障见 `references/ytj-nerdctl.md`、`references/troubleshooting.md`。
