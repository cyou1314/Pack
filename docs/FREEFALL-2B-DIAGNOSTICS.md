# 2B 只读模型目录与响应诊断（仅供审，不重跑）

已批准的唯一运行 [49729313311](https://github.com/cyou1314/Pack/actions/runs/49729313311) 下载、哈希、容器隔离和本机版本前检均通过。某次回环推理的响应头未过检查。日志没有记录这是第几次请求，也没有 HTTP 状态、实际内容类型或模型标签，不能反推该次返回了 500/404。

## 已证实的配置缺陷

Ollama v0.40.22 的 [按名称读取链](https://github.com/ollama/ollama/blob/v0.40.22/manifest/manifest.go#L1711-L1785) 会先尝试 [`V2Path()` 的 `MkdirAll`](https://github.com/ollama/ollama/blob/v0.40.22/manifest/paths.go#L43-L57)。获批配置只准备了旧版 `manifests/` 和 `blobs/`，而推理时模型目录是只读的。不预建 `manifests-v2/`，读取会在检查旧布局前因无法建立新目录而失败。新稿在准备阶段建立**空**的 `manifests-v2/`，推理前确认其为空且不是软链，旧版依旧只有已锁的模型清单。模型根仍只读。

### 只读路径核对

- [启动代码](https://github.com/ollama/ollama/blob/v0.40.22/server/routes.go#L2521-L2552) 的常规 prune 现在通过 `OLLAMA_NOPRUNE=1` 禁用。无条件运行的 [旧 blob 重命名](https://github.com/ollama/ollama/blob/v0.40.22/server/fixblobs.go#L9-L24) 和[分片别名清理](https://github.com/ollama/ollama/blob/v0.40.22/llm/model_split.go#L152-L177) 对这份固定清单不起作用：存储只允许四个规范 `sha256-` 普通文件，不接受其他目录、别名或软链。
- [分片物化](https://github.com/ollama/ollama/blob/v0.40.22/llm/model_split.go#L71-L95) 只有额外 shard 才会在权重旁创建临时目录。本验证固定的是单 model 层；不外推到分片或其他模型。读取元数据若发生可忽略的缓存写入失败，不改变只读挂载；不是开放模型目录、lock 或 staging 的理由。
- 不向容器挂载账号、密钥或令牌。运行时若在 HOME 初始化临时密钥，只在容器的临时盘里，不导出内容。保持 `OLLAMA_NO_CLOUD` 和容器 `--network none`。

## 下次已获准执行才会用的诊断

1. 合成图生成和提交之前，先对同一回环地址的 `/api/show` 查询已锁模型名。仅检查有界 JSON 的本机声明，必须有 `vision` 和 `completion`，不得返回远端模型元数据；声明不代表推理成功。已有版本预检与实际模型哈希检查不放宽。
2. SSE 响应不符合原门槛时，只报告数字 HTTP 状态、内容类型类别、内容编码类别。未知内容归类为 `other`；不打印原始头、正文、路径、图或模型输出。不跟随重定向、不切换端点、不降级、不重试。
3. 上一轮甚至没到 SSE 正文。固定 v0.40.22 的 [`include_usage` 尾帧](https://github.com/ollama/ollama/blob/v0.40.22/middleware/openai.go#L153-L179) 在终止 choice 之后含 `choices: []`、usage 和可选 [八个 timings 字段](https://github.com/ollama/ollama/blob/v0.40.22/openai/openai.go#L143-L176)。严格验证只允许唯一一次这种摘要，计数须明确整型，其他指标只接受有限非负数字；随后必须是 `[DONE]`。提前、重复、额外字段或工具、内容、非法数字仍拒绝。这是按源码预防后继兼容故障，不是上次的实测错误。
4. 本稿新增 **MockTransport** 测例：本机模型缺失 404、200 非 SSE、200 压缩、302、未知 MIME/编码、声明缺视觉/补全能力、远端元数据和超限，以及无磁盘写入的目录布局模拟。也验证官方形状的唯一数字尾帧以及提前/重复/混合等反例。此草稿工作流删除任何 push 触发且 job 显式恒拒；不会启动模型、真实服务器或新的 CI。在本稿之后，任何实际再次运行都要求重新审批一次新的执行配置；已消耗的执行 ref 不复用，原 #175 和获批执行提交不改。

## 本次证据边界

六组模拟测试在现有环境的 HTTPX 0.28.1 上通过，仅验证本稿的诊断分类、SSE 检查和目录形状。原来锁定的 HTTPX 0.29.0 未改；本稿没有重取依赖、也未在 0.29.0 上重跑这些测试。若将来需要固定版的诊断证据，应另行只跑 Mock，不下载模型。真实推理仍未通过。
