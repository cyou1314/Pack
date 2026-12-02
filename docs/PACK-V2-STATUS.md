# Pack v2 状态与实施基线

更新时间：2026-12-02。以下状态覆盖基于 PR #74 与 PR #75 的开发分支。

## 1. 产品目标

Pack v2 的目标是专业级 macOS AI 工作台，而不是单一模型的聊天壳。

Agent 接入必须保留两种明确模式，添加 Agent 时由用户选择：

1. **原生个人 Agent**：使用用户在对应服务商中的个人账号、登录态、服务商侧记忆与原生工具。Pack 不应声称能够把不同服务商的私有记忆自动合并。
2. **官方 API Agent**：使用用户明确提供的官方 API 凭证、模型和权限配置。API 模式的上下文与记忆由 Pack 明确管理，不能冒充服务商个人账号中的原生记忆。

两种模式共用任务、会话编排、权限、审计和本地工作区，但凭证、上下文来源、工具能力与记忆边界必须分离。

## 2. 当前仓库实际状态

| 验收项 | 已有证据与状态 | 正式验收缺口 |
|---|---|---|
| Hub 基础能力 | 默认注册 79 个 MCP 工具。SQLite、任务生命周期、备份和 staging 回归已有 CI 覆盖 | 专用 Mac 安装后的服务健康与通信 |
| Runtime 执行 | CI 通过。执行、超时、取消及退出处理有自动化覆盖 | 与固定 Engine 的实装联动 |
| 本机持久化与恢复 | CI 通过。Journal、结果完整性、请求归档和进程互斥 | 签名 App 的异常退出恢复与跨版本验收 |
| API 预算与成本 | CI 通过。精确模型价格、预留、结算和未知用量控制 | 实际账单及并行运行预算验收 |
| 多 Agent 协作 | 默认关闭的实验能力。DAG、签名认领、开工、交活、超时、取消及协作 UI 有测试 | 全局及 Provider 限流、崩溃恢复、真实协作验收 |
| Agent Registry | Profile、模式、能力与凭证引用的隔离有测试。AgentHubMemberBinding 将 Profile 绑定到指定 Hub 的成员身份 | 实际签名环境中的注册和凭证生命周期 |
| Native Account | 已实现入口。ChatGPT 与 Gemini 网页对话路径为受限实验，豆包为手动入口 | 真实登录、独立账号、站点变更及退出验收 |
| Official API | CI 通过。OpenAI、Gemini 和火山引擎文本 Adapter 支持 SSE；火山引擎真实请求仍受未核准 USD 费率阻断，Vault、用量结算和断流恢复有模拟测试 | 真实模型、凭证及用量验收 |
| Provider 兼容性 | 开发中。Muse 兼容路径保留，其他候选按实际支持情况登记 | 服务商官方接口核对及各账号路径验收 |
| Browser Driver | Chromium 隔离 CI 通过 | 已安装环境与真实 Provider 账号验收 |
| Computer Use | 模拟 Hub、Runtime 与 Swift App 集成已通过 CI。独立只读辅助进程属于实验开发 | 原生授权连接、AX 双窗口 GUI 验收、截图身份映射 |
| 用户授权 | 模拟 Profile、任务、claim、锁代次、窗口实例和动作绑定有测试 | 原生可信授权界面、签名身份与 TCC 验收 |
| 群聊隐私 | 本机结果、显式依赖授权及元数据传输有自动化覆盖。现有手动转发可预览确切内容并提交一次 | 真机验证手动转发，完成协作结果专用出口及跨重启未知回执核对 |
| 文件与工作区 | 本机结果、请求、锁及文件权限有自动化覆盖 | 素材工作区与长期归档策略 |
| App 基础 UI | Agent 管理、独立测试对话、执行历史及协作审阅已实现 | 签名安装及真实账号端到端验收 |
| Installer | 路径、锁和安全重装流程有自动化测试。完整 DMG 阻塞 | 固定 Engine，Runtime 打包，真实安装及卸载 |
| Engine 依赖 | 阻塞。干净克隆没有外部源码或 `installer/engine.lock.json` | 可访问的固定源码或受审核产物与锁 |
| macOS 真机 | 构建与模拟集成可用 CI 验证 | 专用测试用户下的 TCC、真桌面、实际 Keychain 与签名验收 |
| 数据迁移 | Hub 迁移、备份与执行结果迁移有自动化测试 | 真实升级、降级与凭证恢复 |
| 发布与回滚 | 阻塞。已有安装器部分回滚和备份保护 | 完整 DMG、稳定签名、公证、安装与发布验收 |

交接基线 CI 在父分支 `a6e7500` 和子分支 `f61ad84` 均完成四个作业。两条 PR 仍采用堆叠目标。
[PR #74 基线](https://github.com/cyou1314/Pack/actions/runs/46783502270) · [PR #75 基线](https://github.com/cyou1314/Pack/actions/runs/46817548463)

## 3. 目标架构

### App 层

- Agent Registry：统一管理 Agent Profile、Provider、模式、模型、账号、能力和状态。
- Provider Catalog：声明登录入口、域名范围、支持的认证方式、能力和限制。
- Credential Vault：所有 API Key、原生会话交接票据和 Hub 凭证进入 macOS Keychain。
- Workspace：统一会话、任务、素材、文件、Prompt 和项目上下文。
- Policy UI：由用户明确授权工具、文件、网络、浏览器和本机操作权限。

当前 App 已接入 AgentRegistry、候选 Provider Catalog、版本化 Profile 存储、Keychain Vault 及 Agent 管理界面。Native Account 使用 Provider Account 上下文，Official API 使用 Pack Workspace 上下文。实际账号和签名环境仍待验收。

`AgentHubMemberBinding` 保存本地 Profile 与规范化 Hub 地址、成员 ID 和成员名的绑定。配对和解绑由用户显式操作。成员令牌按绑定保存在设备专属 Keychain。协作审阅和模拟桌面授权复用已验证的成员身份。

### Agent Adapter 层

统一接口至少应表达：

- `provider_id`、`agent_id`、`mode`；
- 原生账号 Profile 或 API Credential Reference；
- 模型、上下文窗口和能力声明；
- 工具清单、权限范围和执行环境；
- 记忆来源、读写权限与保留策略；
- 超时、并发、取消和重试策略。

Native Adapter 与 API Adapter 必须是不同实现，不得用 API Key 冒充原生个人账号，也不得假设 API 可以读取服务商网页账号的私人记忆。

- Native Account：每个 Provider 账号使用独立、持久化的 WebKit 数据目录；登录态、历史、个性化记忆和服务商原生工具留在该账号内，不跨 Agent 共享 Cookie，不把网页端私有记忆抓取后伪装成 Pack 记忆。
- Official API：只使用官方数据面 API 和 API 凭证；凭证仅存 Keychain，Profile 只保存引用。上下文和可持久化记忆由 Pack Workspace 管理，工具调用必须显式声明并经过 Pack 权限策略。
- 两种模式可以并存于同一 Provider，但必须创建不同 Profile；用户添加时明确选择模式，不能自动把 Native Profile 静默降级为 API Profile。

### Hub / Runtime / Engine 层

- Hub 负责身份、任务状态机、协作、审计、配置和持久化。默认工具包含 `collaboration_run_create`、`collaboration_run_get` 和 `collaboration_run_cancel`。
- `collaboration_policy` 生成受限 DAG，`collaboration_store` 保存计划和步骤，`collaboration_task_adapter` 维护原生阻塞占位及签名执行回执。签名执行器通道默认关闭。提示词和结果正文保存在本机。
- Runtime 负责 Agent 生命周期、任务执行、超时、重试和恢复。
- Engine 负责隔离的浏览器/桌面自动化及本机 IPC。
- Provider 业务逻辑不得散落在 SwiftUI View 或通用任务状态机中。

## 4. 当前已完成的安全与可靠性整改

- Installer：LaunchAgent 所有权校验、独占写入、失败回滚、卸载保护、验证数据根目录后的安全重装。
- Runtime：有界子进程、执行超时、输入/输出限制、取消和 Hub 瞬时错误重试分类。
- Hub：任务取消/审核/转交/接力的状态比较更新；自动接力 Savepoint；附件哈希校验、原子写入和权限收紧；可搬迁备份清单与完整备份集轮换。
- App：Hub URL 主机白名单、禁止 Hub 请求重定向、迁移凭证使用 device-only Keychain；原生会话交接增加数据上限和过期票据清理。

这些改动仍需通过完整 CI 和 macOS 真机验收；代码提交或单元测试通过不等于端到端部署已验收。

## 5. 下一阶段优先级

执行可靠性详细规格见 [PACK-EXECUTION-RELIABILITY.md](PACK-EXECUTION-RELIABILITY.md)。已有本机执行记录、费用预留、结果完整性、请求归档和实验协作调度。协作编排的旧任务入口仍拒绝执行占位任务。

1. **完成 Computer Use 只读验证**。在独立辅助进程上验证可信通信、停止排空及合成窗口 AX 隔离，截图继续等待可靠窗口映射。
2. **验证执行与预算**。在签名 Mac 上检查实际 Keychain、运行级预算、失败恢复与跨进程独占。
3. **收尾多 Agent 调度**。检查跨运行并发、Provider 限流、持久化运行计划及失败传播。
4. **验证群聊出口**。实现确切内容预览、群主授权、单次提交与不确定回执核对。

后续基础设施与发布工作：

5. **锁定 Engine 源码依赖**：将 `pack-headless-l2` 纳入组织仓库并固定 commit，或以受控 submodule/vendor 方式纳入；验证 IPC 与 App/L2 handoff 契约一致。
6. **完成 App / Hub / Engine 端到端验收**：登录、会话交接、任务执行、取消、超时、崩溃恢复、卸载和安全重装。
7. **统一任务与记忆边界**：为 Native 与 API 定义明确的上下文来源、记忆读写权限和可审计的上下文传递。
8. **完整迁移与恢复**：设计包含数据库、附件、配置和受保护凭证的安全迁移流程；当前 DB+附件备份不是完整迁移包。

## 6. 发布验收底线

- 从固定 commit 的干净克隆可构建 App 和 DMG。
- Engine 依赖有可追溯版本，不能依赖开发者家目录中的未固定源码。
- 所有外部 Hub 请求都验证 URL，禁止把凭证转发到未授权主机或重定向目标。
- Native 与 API 凭证、账号、记忆和工具权限相互隔离。
- 任务状态转换具备并发保护；进程有超时、输出/输入上限和可恢复策略。
- 安装、升级、卸载、重装和数据迁移均有自动化测试与 macOS 真机验收记录。

## 开源 Engine 候选

详见 [ENGINE-OPTIONS.md](ENGINE-OPTIONS.md)。已完成文档初筛，未引入第三方依赖，也未替换现有 Engine。

## Provider 扩展与 API 凭证

Agent UI 已接入 ChatGPT、Gemini、豆包的原生会话入口。OpenAI、Gemini 与火山引擎已有官方文本 API Adapter 和 API-only Keychain Vault（火山引擎尚待核准预算计价），真实账号及签名环境仍待验收。详见 [AGENT-PROVIDERS.md](AGENT-PROVIDERS.md)。
