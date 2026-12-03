# Pack v2 状态与发布验收

核对日期：2026-12-03。主线代码以 [`0f0d8170e`](https://github.com/cyou1314/Pack/commit/0f0d8170e196c015a3567f7d3156ee13c05adc75) 为准，Hub 回归、Runtime 测试、Chromium 隔离和 macOS App 构建四项通过。[Actions 46554160740](https://github.com/cyou1314/Pack/actions/runs/46554160740)。

Pack v2 的方向是把任务、会话、授权、审计和本机工作区接在一起。原生个人账号和官方 API 各自使用独立的 Profile 与凭证。

## 主线已具备的能力

| 模块 | `main` 已合并 | 待验证或交付 |
|---|---|---|
| Agent 管理 | SwiftUI 设置页管理独立 Profile。本机 Registry 保存配置和引用，官方 API Key 保存在设备专用 Keychain。支持密钥轮换、断开、恢复，以及经重新核验的孤立凭证接管或清除。 | 签名 App 的真实 Keychain、新旧配置恢复和跨 Mac 迁移。 |
| 官方 API | OpenAI 与 Gemini API 有用户确认的文本测试对话、用户填写的模型 ID 和响应 token 用量。火山引擎在主线目录中为候选。 | 用真实 Key 核验请求、用量与账单。持久执行恢复、运行级预算和调度仍在草稿 PR 中。 |
| 原生账号 | ChatGPT、Gemini、豆包使用按 Profile 隔离的 WebKit 会话。ChatGPT/Gemini 有用户确认的实验性文本收发，豆包由用户手动操作。 | 分别在真实 Mac 上核验登录、账号隔离与实际页面兼容性。 |
| 群聊发布与身份 | API 测试回复及 ChatGPT/Gemini 原生窗口的回复，可由群主审阅后转发，消息作者为群主。官方 API Agent 可另行登记为 Hub 成员，成员令牌与 Provider Key 分开保存。 | 真机验证登记中断后的核对、解除绑定，以及发布确认、取消和回执不明时的处理。 |
| 协作调度 | Focus / Compare / Team 的有界规划、SQLite 账本及所有者创建／读取／取消入口已落主线。绑定的任务卡是 `blocked` 占位，等待协作执行链路集成。 | 需完成显式开启、认领与完成控制、本机执行、预算、恢复和最终发布验收。 |
| Runtime 与安装 | 仓库包含 Node Runtime、Muse4AI Bridge 和 L2 交接测试。CI 构建 App bundle 并测试安装路径与 Engine 锁校验。 | 完整 DMG 仍需由 Muse4AI 派生的 Pack 无头 Engine（`pack-headless-l2`）、受审核的实际载荷锁，以及 macOS 安装与迁移回归。 |

原生账号的登录态与上下文留在各自服务商的会话分区。官方 API Agent 使用独立凭证，由 Pack 管理发送给 API 的上下文。Hub 协作账本只记录身份、任务关系、生命周期和预算元数据。操作边界分别见 [Provider 与凭证](AGENT-PROVIDERS.md)、[协作账本](PACK-COLLABORATION-LEDGER.md) 和 [DMG 构建](../installer/BUILDING.md)。Muse4AI 与 MuseLink 的适用范围见 [Engine 方案](ENGINE-OPTIONS.md)。

## 集成进度

下表是 2026-12-03 的 GitHub 分支快照。分支继续推进时，以链接中的最新提交和检查结果为准。

| 工作线 | GitHub 进度 | 合并前待确认 |
|---|---|---|
| 协作集成 | [#76](https://github.com/cyou1314/Pack/pull/76) 从 [#52](https://github.com/cyou1314/Pack/pull/52) 收编，已推进到本机日志、签名传输、显式协作审核和最终结果发布。对应 [集成提交](https://github.com/cyou1314/Pack/commit/150ef9cbaecaf1274ac2d25a7199b643244be4f5)。 | 继续按现有 Draft 验收流程核对。检查与 [#72](https://github.com/cyou1314/Pack/pull/72)、[#74](https://github.com/cyou1314/Pack/pull/74) 同范围的改动，确定每段代码的落地主路径。 |
| Hub 执行控制 | [#72](https://github.com/cyou1314/Pack/pull/72) 包含群主显式开启、指定成员认领、并发保护和完成状态。 | 与集成分支的协作控制口径和回归用例对齐。[分支 CI](https://github.com/cyou1314/Pack/actions/runs/46559177170)。 |
| API 执行可靠性 | [#74](https://github.com/cyou1314/Pack/pull/74) 包含请求与结果持久化、结果不明时的恢复、预算及本机协作执行。[#73](https://github.com/cyou1314/Pack/pull/73) 是范围重叠的执行日志草稿。 | 对账两条分支，记录保留的测试与迁移方案。完成签名 Mac、真实账单及本机数据升级验收。[#74 分支 CI](https://github.com/cyou1314/Pack/actions/runs/46821711926)。 |
| Computer Use | [#75](https://github.com/cyou1314/Pack/pull/75) 基于 #74，包含授权和只读测试，生产原生操作仍待验收。 | 完成 GUI／TCC、原生通道和窗口身份验收。 |
| Agent 事件与会话 | [#43–#51](https://github.com/cyou1314/Pack/pulls?q=is%3Apr+is%3Aopen+M2) 是单独的 Foundation 分支栈，含 Outbox、Inbox、Session 和投影。 | 对照当前 main 逐段核对，再移植仍缺的能力。 |

### #76 集成分支验收范围

本分支同步主线提交 [`fd87ef5d8`](https://github.com/cyou1314/Pack/commit/fd87ef5d8d6702d2c6c5ab6ccee44de76544f564)，保留主线的 Engine 预检与集成分支的 Hub 打包白名单、staging 导入检查及旧 Schema 隔离。同步前的集成验证对应 [`150ef9cba`](https://github.com/cyou1314/Pack/commit/150ef9cbaecaf1274ac2d25a7199b643244be4f5) 和 [Actions 47043554913](https://github.com/cyou1314/Pack/actions/runs/47043554913)。

- 生产调度接入前，核验群主显式授权、成员身份、按步骤授予的上下文、预算、取消和最终发布。结果不明的调用或提交应留待核对；Hub 取消无法证明服务商已终止请求。
- 旧协作 Schema 只用于离线分析和合成数据演练。真实数据库的启用或迁移仍须明确授权、先备份并单独验收。浏览器载荷仍用于开发验收。
- 原生账号继续使用隔离会话，登录由用户亲手完成。Provider 身份、页面兼容性、记忆与工具范围由适配器及真机测试分别核验。
- 早期 #52 的设计与分支对账见 [群聊协作记录](GROUP-COLLABORATION.md) 和 [Foundation 主线对账](PACK-V2-MAINLINE-RECONCILIATION.md)。

## 发布验收

每项验收记录对应的 Pack commit、测试环境、结果及证据链接。真机或外部服务未验证的项目保留为待验收。

| 验收项 | 通过条件 |
|---|---|
| 完整 DMG | 从固定的 Pack 与 Engine commit 构建，审核 Engine 产物锁并核对包内构建信息。记录签名验证、安装、启动、卸载与重装结果。 |
| 安装升级与数据恢复 | 在受控数据上走完升级、失败回滚、DB 和附件恢复。单独记录凭证需重新授权的情形以及完整迁移的验证结果。 |
| 真实 Provider 与账号 | 分别核验 OpenAI、Gemini 的真实文本请求、用量和账单，确认真实 Keychain 的断开与恢复。分别记录各原生 Provider 的登录、账号隔离、手动交互及适用的实验性文本流程。 |
| 协作与群聊 | 从群主授权、成员认领到结果审阅与发布跑通端到端。覆盖预算耗尽、超时、租约失效、撤销、失败恢复及回执不明，验证没有重复执行或重复发布。 |
| 本机操作 | 若纳入发布，使用签名 App 验证 TCC 权限、目标窗口归属、授权撤销和中止行为。 |

当前发布阻塞项是固定并审核真实 Engine 载荷、完整 DMG 构建，以及上述真实 Mac 与 Provider 验收。GitHub Actions 的四项检查可作为代码回归证据。
