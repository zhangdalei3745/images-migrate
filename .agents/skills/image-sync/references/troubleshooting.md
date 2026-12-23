# 镜像同步排障

| 日志特征 | 原因 | 处置 |
|---|---|---|
| `401 Unauthorized` / `unauthorized to access repository` | 目标或源凭据无权限 / 未登录 | GitHub 改 Secrets；ytj 执行 `nerdctl login <host>` 或传 `HARBOR_USERNAME`/`HARBOR_PASSWORD`；确认账号在 Harbor 项目有 push 权限 |
| `412 Precondition Failed` + `configured as immutable` | 目标 tag 已存在且被不可变规则保护 | 让用户放开规则/删 tag，或换 tag；不要重试 |
| `stream error ... INTERNAL_ERROR` / `PROTOCOL_ERROR` | Harbor 侧 HTTP/2 流中断 | 脚本会自动重试；GitHub 路线可 `gh run rerun --failed` |
| `dial tcp [2600:...]: connect: network is unreachable` | 源 registry 解析到 IPv6，runner/主机无 IPv6 路由 | 重试或换可达源/镜像源 |
| `manifest unknown` / `not found` | 源 tag 不存在或拼错 | 先核实 tag，再改配置；不要重试 |
| `no match for platform` / `no matching platforms` | 源镜像没有请求的平台 | 检查 `--platform` / `target.platforms` / 源 manifest |
| `unknown service containerd.services.transfer.v1.Transfer` | ytj 上用了 nerdctl 2.x，containerd 太老 | 运行 `bootstrap-ytj-nerdctl.sh` 安装 1.7.7 |
| `nerdctl: command not found` | ytj 尚未安装 nerdctl | 运行 `bootstrap-ytj-nerdctl.sh` |
| `target manifest 尚不可读` / digest mismatch | 推送未完成、目标 tag 被覆盖、或 registry 最终一致性 | 等几秒重试；脚本会校验 5 次；仍失败看 push 日志与目标 tag |
| `split_by_arch requires target.platforms` | 多架构拆分但未配置平台白名单 | 在 `images.yaml` 配 `target.platforms` 或传 `--platforms` |
| `源为多架构，但目标不是 index` | ytj `--all-platforms` 推送结果异常 | 改用 GitHub Actions，或检查 nerdctl 版本/源 manifest |
| `另一个 ytj 镜像同步任务正在运行` | 并发触发被 flock 挡住 | 等前一个任务结束；不要删锁文件硬闯 |
| `gh pr merge` 失败 | 分支保护 / 冲突 / 权限 | 看 PR 页面；解决后重跑或手动合并 |
| workflow 一直 `queued` / 超时 | runner 排队或大镜像上传慢 | 用后台 job 轮询；默认超时 4h，可调 `--timeout` |
| 本地 `Keychain Error (-67674)` / `error getting credentials` | 本机 Docker credential helper 不可用，无法直接 inspect Harbor | `sync-github.sh` 会自动改走 ytj 的 registry API 校验目标；也可在 ytj 上手动 `curl` |

## 快速定位

```bash
# GitHub：最近 runs
gh api "repos/zhangdalei3745/images-migrate/actions/runs?per_page=5" \
  --jq '.workflow_runs[] | "#\(.run_number) \(.status)/\(.conclusion) sha=\(.head_sha[0:7])"'

# GitHub：失败日志关键行
gh run view <run_id> --repo zhangdalei3745/images-migrate --log-failed \
  | grep -E '401|403|412|manifest unknown|not found|stream error|no matching|Failed:|Success:'

# ytj：查看本次 namespace 的本地镜像
ssh ytj 'nerdctl --address /var/run/docker/containerd/containerd.sock --namespace image-sync images'

# ytj：直接读目标 manifest（需先有认证）
ssh ytj 'curl -sS -m 15 -H "Authorization: Basic <auth>" \
  -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json" \
  https://hub-pub.jdcloud.com/v2/tpaas-test/<repo>/manifests/<tag>'
```

> 不要把 `<auth>` 替换成真实凭据后写进任何仓库文件或日志。
