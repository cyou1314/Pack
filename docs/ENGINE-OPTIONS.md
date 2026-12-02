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

## Pack 原生 macOS 桌面后端准备

先验证独立签名的 Pack 测试辅助进程。辅助进程通过私有本机通道接收固定动作，启动前绑定 Supervisor 的会话、操作与 Hub 锁代次。现有 Muse 与 Playwright 路径继续使用各自的接口。当前 Driver 仅接收模拟后端，应用、安装器、群聊及 Provider 都没有真实桌面入口。

- 应用身份由 AppKit 的 `NSRunningApplication` 提供。进程实例比较遵从 AppKit 的对象比较规则。Bundle ID、窗口归属或进程实例无法可靠确认时拒绝执行。仅凭 PID、窗口标题或模型提供的名称不得授权。[Apple AppKit](https://developer.apple.com/documentation/appkit/nsrunningapplication/processidentifier)
- 先实现白名单窗口的受限 AX 读取。以无需提示的 `AXIsProcessTrustedWithOptions` 预检 Accessibility，以窗口元素为树根，限制深度、节点数和输出。密码控件值、无关应用和无关窗口均排除。[Apple Application Services](https://developer.apple.com/documentation/applicationservices/axuielement_h)
- 截图候选使用 ScreenCaptureKit 的 `SCContentFilter(desktopIndependentWindow:)`，限制像素和字节，结果保持在内存。窗口身份不确定或系统拒绝时返回失败。录屏权限通过系统设置由测试人员手动控制。[Apple ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) · [Apple 系统设置](https://support.apple.com/guide/mac-help/mchld6aa7d23/mac)
- 写操作先验证绑定到目标元素的 AX 动作，再考虑可证明目标归属的文字输入和按键。焦点或窗口竞态无法被辅助进程拒绝前，两类操作继续关闭。禁止全局键鼠回退。辅助进程必须能独立处理超时、断连和停止，并能确认子进程及已发出的操作已结束。进程群组探测仅能覆盖留在组内的成员。

### 真机验收顺序

前置条件为专用 Mac 测试用户、可独立启动和退出的签名辅助进程、一次性 Hub 测试任务、两个只含合成内容的测试窗口，以及固定的私有主机锁目录。记录 Pack 构建 SHA、macOS 版本、签名身份和硬件架构。至少在最低支持版本和当前拟发布版本各跑一轮。辅助进程和测试窗口尚待实现。

1. 首次启动前确认测试辅助进程没有 Accessibility、屏幕录制和 Automation 权限。开启真实后端测试开关后，分别请求 AX、截图及写操作。预期拒绝，系统不自动弹出权限提示。
2. 由测试人员只开启测试辅助进程的 Accessibility。对窗口 A 请求 AX，随后切到同名窗口 B、另一个 Bundle ID、关闭重开 A、退出重启 A。预期只有当前授权实例与窗口可读，密码控件值被排除。截图仍拒绝。
3. 单独开启屏幕录制权限。让窗口 B 覆盖 A，分别测试前后台、窗口移动和缩放以及最小化。预期只得到目标窗口的有界像素，无法确认时拒绝。测试后撤销权限并确认新的操作立即失败。
4. 先在测试窗口验证单次点击、中文输入和允许按键。测试辅助进程在授权确认后、发出操作前切换焦点或替换窗口。预期操作被拦截，另一窗口无输入。测试期间不申请 Automation。
5. 两个独立 Runtime 同时竞争桌面。持锁期间分别测试用户停止、Hub 断开、任务转交、授权到期、SIGTERM、强制结束 Runtime 及辅助进程拒绝退出。预期旧动作停止，新 Runtime 等到确认退出才能取得控制。无法确认时 Same-boot 恢复仍阻断。不重放中断的动作。测试一次主机重启后，以新本机授权重新进入。
6. 使用合成文本、AX 标签和像素检查临时目录、应用日志、Hub 审计、群聊和跨 Agent 路径。预期只有最小诊断元数据进入日志，没有内容外发。关闭测试开关并撤销仅为该辅助进程开启的权限。

现阶段已有模拟测试可以在 CI 运行。签名身份、窗口隔离、原生写操作、系统权限、原生退出联动以及与旧 Muse 桌面动作共存均需独立验收后，才可进入真实后端启用评审。

### 独立辅助进程第一步（开发测试）

`app/desktop-test-helper` 已加入独立 Swift 包及签名构建脚本，不进入 Pack.app、
安装器或生产 Driver。当前命令行仅允许无提示权限预检；AX 结构摘要与应用实例、
窗口 nonce、会话/操作/锁代次绑定仅在内部库中，尚无可用的实际读取入口。
未提供合成窗口应用，未完成 ScreenCaptureKit 映射和真实 Supervisor 联动。
先验收编译、签名及默认拒绝，再实现专用窗口与受控只读 IPC；上述真机验收仍待进行。


### 合成双窗口与截图身份边界

独立构建脚本的 `--window` 模式生成 `com.cyou.pack.desktop-test-window`。两个窗口标题相同，使用独立 AX nonce。移动、缩放和焦点变化保留当前 nonce，关闭重开或退出重启会生成新的 nonce。辅助进程的命令行仍为无提示预检。

截图须先建立 AX 元素与 ScreenCaptureKit 窗口的可靠绑定。Apple 文档说明 AppKit 的窗口设备编号与窗口服务器全局编号有别，不能以两者碰巧相等建立授权。当前没有验收通过的映射，截图仍关闭。 [Apple AppKit](https://developer.apple.com/documentation/appkit/nswindow/windownumber) · [Apple ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/scwindow/windowid)


### 私有通信与退出确认

现有 `runBoundedProcess(requireProcessGroupExit: true)` 在父进程和管道关闭后探测进程组。进程组仍存在或探测结果不确定时，返回进程状态未知。该探测只覆盖仍在该组中的进程。原生辅助进程接入要验证本机对端身份、进程退出与 OS 请求结束。测试 helper 当前只执行预检，不能用成功退出模拟已经完成只读操作。会话绑定须在用户确认后由可信 App 或 Supervisor 携带，并在 Hub claim 或锁代次失效时收回。

实际 AX 验收使用专用 macOS 测试用户和 `com.cyou.pack.desktop-test-window` 合成窗口。可控读取链路就绪后，由测试人员在「系统设置 → 隐私与安全性 → 辅助功能」授权已核验签名的 `com.cyou.pack.desktop-test-helper`，只验证节点数、深度和窗口隔离。验收完成在同一页面关闭或移除此 helper 项。录屏授权等待截图映射验证，预检不要求改变 TCC 设置。
