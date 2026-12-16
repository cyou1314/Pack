# Freefall 本机 2B 实验：仅审阅，尚未批准或运行

本分支没有批准标记，不会下载、安装或推理。此实验独立于 Pack、试用包和已验收的 #171，只尝试 Freefall 适配器与 Linux 容器内 2B 视觉模型。未验证个人 Mac、应用功能、屏幕采集、模型质量或费用。

## 一次执行需要什么

- **明确授权一次**：GitHub 公开仓库标准 Linux runner；候选 Ollama v0.40.22 及 Qwen3-VL 2B 下载合计约 3.57 GB，另有锁定 Python 镜像约 43.3 MB 和小型 wheel。同一镜像准备与执行二进制 wheel，双边核验 CPython 3.12.16 / x86_64 / cpython-312-x86_64-linux-gnu。公开标准 runner 不需要模型付费账号或 API key。不用个人 Mac、屏幕、麦克风或辅助功能权限。
- **固定且可检查的内容**：官方 2B manifest 及全部 layer 完整 SHA-256、Apache-2.0 许可、Ollama Linux amd64 发布 SHA-256、Docker Official Python amd64 manifest 和 image ID、Freefall MIT 固定切片及上游锁中的 HTTPX/Pillow。代码里的摘要是当前经读元数据核对的候选；下载后还必须验实际字节。公开标签发生漂移、找不到 CPU 运行依赖、磁盘不足、校验或权限失败，直接结束，不换模型、不去云端。
- **预算**：3.60 GB 只限模型与运行时压缩包，不包括约 43.3 MB 的基础镜像、wheel 或下载协议开销。wheel 的 20 MB 是**下载后的体积校验**，并非网络硬上限。仅准备阶段能连网，限 15 分钟。推理容器限 CPU 3 核、9 GiB 内存、512 MiB 不可执行临时盘和 7 分钟；全 job 25 分钟。失败不自动重跑；不把 Docker 镜像或缓存打进 Pack。

## 在默认分支之外授权（尚未进行）

**优先的保守备选是创建专用执行分支触发一次，不合并到主分支。** 草稿分支名与工作流登记的唯一执行分支 `fixtures/freefall-2b-offline-execute-20261216` 不同，草稿推送不会匹配。只有用户在此对话明确同意之后，任务负责人才能以审核过的 SHA 作**唯一父提交**，创建尚不存在的执行 ref。审批提交的**唯一文件变更**是：

```json
{"approval":"ONE_PUBLIC_2B_SYNTHETIC_CPU_PROBE","reviewed_sha":"<已审核父提交的完整 SHA>","max_model_and_runtime_bytes":3600000000,"expires_utc":"<审核者按实际许可填写 UTC YYYY-MM-DDTHH:MM:SSZ>"}
```

文件路径为 `tools/freefall-offline-2b-approved.json`。授权在校验 job 时必须还剩 25 至 60 分钟；进入准备以及镜像/ABI 检查之后、开始多 GB 下载之前都必须还剩至少 15 分钟。进入推理前还须覆盖完整 8 分钟窗口。排队或前置步骤耗完授权时直接拒绝，不拉模型。批准提交进入专用分支的**创建 push** 才会触发，普通更新、重跑、独立工作流的后续运行编号、错误仓库、非目标 ref、缺失/过期标记、父提交或文件差异不符均跳过或在下载前失败。这个 JSON 是执行意图和版本绑定，不是 GitHub 受保护环境的独立审批，也不能阻止其他具仓库权限的人自行形成有效提交。没有确认/修改仓库的环境或分支保护配置；若现有规则不允许操作，应停止。不要预创建该分支，也不要为重跑而重建。本仓库此前用于 #171 的固定分支计划已经由首次创建 ref 触发过 [push 事件](https://github.com/cyou1314/Pack/actions/runs/49721959185)；新执行分支仍可能受仓库规则限制，不能绕过。权限或规则不允许新增专用分支就保留草稿。需要停下时不要创建分支；若 GitHub 已排队或运行，可在 Actions 页面取消该次运行，不必合并或删除其他分支。

保留 `workflow_dispatch` 是便于审阅的备选，并非当前可直接启动。[GitHub 官方要求](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow) 该 workflow 已在默认分支登记；本新增文件没有登记。理论上可在另一个仅执行的版本复用默认分支已存在的 `.github/workflows/ci.yml` 路径并指定 `--ref`（[官方 CLI 文档](https://cli.github.com/manual/gh_workflow_run)），这也需要对复用路径的运行编号另行审阅。这里不改既有 CI，也不合入默认分支去开启它。GitHub 的 workflow 权限和执行分支规则需要操作者核实。

## 断网时实际会测什么

1. 独立准备步骤从固定 URL 取公开 bytes；只接受哈希匹配的小型元数据、权重、运行时和依赖。二进制依赖由同一已锁镜像在准备容器中装入专用目录；准备容器不见模型或仓库。随后同一批模型和程序以只读方式进入下一阶段。
2. 推理阶段使用 Docker `--network none`，只留容器 loopback；模型服务器和请求端在同一容器。固定非 root UID/GID、无 capabilities、no-new-privileges、只读根目录，无端口发布，不挂宿主 socket、凭据、工作区或用户文件，明确禁用 Ollama 云端。启动前与容器内分别核验隔离；无网络或权限绕行。
3. 同一短提示检查两个只存在于自造 JPEG 像素的随机代码和一张空白负例。请求端只连接容器内唯一地址，不拿模型内出现的指示去点击、写字或执行。只接受精确白名单标签，终止信号不完整、混合 tool 字段或意外标签即失败。只记录 PASS/固定错误类别；不留截图、原始提示、输出、模型或日志产物。

这不等同于 #171 的 MockTransport：若将来真正通过，会有离线 **2B Linux CPU** 推理证据；没运行前这只是一份可审计划与静态代码。
