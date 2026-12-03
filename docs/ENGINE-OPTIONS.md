# Engine 开源替代方案初步评估

日期：2026-11-25。以下为公开文档评估，不代表已经集成或运行验收。

| 项目 | 许可证 | 建议定位 |
| --- | --- | --- |
| [Playwright](https://github.com/microsoft/playwright) | Apache-2.0 | 浏览器底层优先：持久化独立 BrowserContext、确定性操作和测试 |
| [agent-browser](https://github.com/vercel-labs/agent-browser) | Apache-2.0 | 可替换 CLI 驱动候选，评估 CDP 和进程隔离 |
| [browser-use](https://github.com/browser-use/browser-use) | MIT | 可选高层自主浏览器代理，不作为原生账号凭证管理器 |
| [Stagehand](https://github.com/browserbase/stagehand) | MIT | 可选语义操作层，需区分本地与云端执行 |
| [Peekaboo](https://github.com/openclaw/Peekaboo) | MIT | macOS 桌面控制候选，需验证 TCC 与系统版本 |

决策：先评估 Playwright 作为 Pack Browser Driver 基础，agent-browser 作为 CLI 候选，Peekaboo 作为独立桌面工具。不要引入完整的第三方 Agent 编排栈替换 Pack Hub。现有 Muse Engine 保留，不删除，不以开源组件声称兼容其 IPC。

## 现有 Muse Engine 与 MuseLink（2026-12-03）

Pack DMG 中的 `pack-headless-l2` 是在 Muse4AI 桌面核心上加入 Pack 无头入口和本机 L2 会话交接后的派生载荷。历史施工记录将 `desktop/src/main/headless.ts` 列为项目新增文件。此次核对的 Muse4AI 上游 commit `696877f87` 中没有这一入口，Pack 的构建脚本还检查入口的初始化与关闭钩子。实际打包用的派生源码版本和产物锁仍需找回并审核。[无头入口施工记录](history/HEADLESS-STEP1-BRIEF.md) · [Pack 构建脚本](../runtime/l2-handoff/build-headless.mjs) · [Muse4AI 上游快照](https://github.com/andrew-babo/muse4ai/tree/696877f877e6363ade5b67589f171c985f6fba63)

| 候选 | 擅长的链路 | 在 Pack 中的用途 |
|---|---|---|
| [Muse4AI](https://github.com/andrew-babo/muse4ai/tree/696877f877e6363ade5b67589f171c985f6fba63) | 通过 REST/MCP 将聊天、生成、作业查询和取消交给 Muse。上游 README 以 Windows 为目标平台。 | 继续作为现有 Muse 执行链的源码基础。发布前应固定包含 Pack 无头入口的派生版本，并验证 macOS 构建、签名和 L2 交接。 |
| [MuseLink v0.5.0](https://github.com/Aenvo/MuseLink/releases/tag/v0.5.0) | 让 Muse 按设备和授权目录访问电脑上的文件。支持每个 Muse 独立令牌，并发布了 macOS 通用 DMG。上游文档把沙箱命令执行列在 Windows 能力下。 | 可作为日后跨设备文件连接的候选。本次查阅的上游接口与发行说明未提供 Pack 安装器所需的 Muse 作业执行及 L2 交接契约。 |

**判断：** 延续 Pack 现有 Muse 执行链，优先找回并固化 Muse4AI 派生 Engine。若 Pack 后续需要让 Muse 跨机器整理授权目录中的素材，再单独评估 MuseLink 的文件能力与权限模型。当前结论来自 GitHub 源码、历史记录和发行说明，真机运行待验收。

## 接入边界

- Pack Registry 用 UUID 分配每个 Native Profile 的独立浏览器目录；用户自行登录，不导入默认个人浏览器 Cookie，不绕过服务商登录或访问限制。
- 原生网页端的历史、记忆和工具仍归 Provider 管理，网页自动化不保证这些能力可用；官方 API 由独立 Adapter 和 Keychain 凭证引用管理。
- 新驱动必须实现受限的启动、停止、健康检查、取消与超时；默认仅本地 IPC，不开放调试端口给网络，不默认授予桌面控制。
- 验收先使用本地测试网页，验证两账号隔离、重启持久化、退出清理、取消、输出上限与权限拒绝，再按 Provider 官方支持方式试验。
- 锁定上游版本、依赖及许可证 NOTICE；检查下载与发布产物哈希。不得自动下载未固定版本的代码。
- 原有 Engine 源码及真实产物锁仍缺失，以上候选不消除现有 DMG 发布阻塞；新 Engine 必须通过独立验收才可替换。

## codex-cu-bridge 桌面控制候选（2026-11-29）

评估版本：[36c1633 / v0.5.1](https://github.com/DASungta/codex-cu-bridge/tree/36c1633260e4e17ba350cdf5e3960a84d989bb65)。已阅读 README、MIT LICENSE、package.json 和 src/bridge.mjs 关键代码；未安装、未执行上游代码、未完成真机验证。MIT 许可覆盖该桥接项目，不代表 OpenAI 运行时可以再分发或非预期调用方式受到官方长期支持。

适合参考的内容：macOS AX 树、屏幕截图、操作合批、中文输入、输出大小控制、健康检查及最小可重复桌面测试。它依赖本机安装及授权的 Codex/ChatGPT、Node.js 和 macOS 原生组件，不支持其 README 所述内置浏览器能力的独立调用。项目的性能与零模型 Token 声明是上游自报，未在 Pack 验证。

源码评估发现隔离不可用时回退 ambient 配置（src/bridge.mjs 约 1160–1215 行）、可自动接受应用访问审批及 allow-all 模式（约 1345–1411 行）、常驻共享 JS 会话与本地 socket 请求入口（约 1790–1875 行）。其控制提示清理行为及回合重启也需要独立安全审查。Pack 不应直接采用这些实现，不应隐藏控制提示、自动恢复用户已停止的控制会话、绕过服务商授权或暴露原始 JS 给群聊成员。不得将该桥接当作已确认受支持的官方接口。

决策：仅作为桌面后端研究候选，默认关闭，不加入安装器，不替换现有 Muse Engine 或 Playwright。先确认官方支持的调用及授权边界；若不能确认则不接入该运行时，优先采用受支持的独立 macOS 控制后端。Pack 自己的统一 ComputerUseDriver 应在能力层实施每 Agent / 任务身份、默认拒绝、用户可见控制状态、停止优先、单桌面执行租约、只读观察与写操作区分、脱敏审计、时限、输出边界和临时截图清理。所有外部驱动均须在专用测试账号和合成数据中验收，不修改宿主 Agent 配置，不自动扩大系统权限。
