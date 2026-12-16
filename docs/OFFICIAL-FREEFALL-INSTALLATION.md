# 官方 Freefall：安装检查与手动交接

Pack 菜单 → **官方 Freefall（本机检测）**。该入口不需要 Hub 或模型账号，也不启动 Freefall。只读标准位置中的 Freefall.app 元数据，不读取可执行文件内容，不扫描所有应用，不保存或发送路径、项目、聊天、账号或画面。点击官方链接仅打开网页。

| 看到的状态 | 含义 |
|---|---|
| 标准位置未发现 Freefall | 只看过系统和当前用户的“应用程序”文件夹。终端安装、改名和其他目录不在范围内。 |
| 检测到 Freefall 0.2.0（来源未验证） | 目标元数据匹配，且有常规可执行文件。不能证明官方来源、安装完整、可运行或已获权限。 |
| 无法核对版本、无法安全读取、多份候选 | 不猜版本、不自行选择、不启动。请在 Finder 核对。 |

[官方 v0.2.0](https://github.com/walidboulanouar/freefall/releases/tag/v0.2.0) 发布页说明这版未有 Apple Developer ID 签名和公证。App 标识 ai.freefall.app、版本 0.2.0、构建 1、可执行文件名称 Freefall 来自[固定发行标签的官方 plist](https://github.com/walidboulanouar/freefall/blob/e92774592e0f7502c630040acdf3fe2df6da1872/app/Resources/Freefall-Info.plist)。同名或 ad-hoc 签名不是来源凭据。上游发布页提供安装包校验说明；Pack 不下载、安装或验证该安装包，不自动更改系统设置或执行其命令。

## 手动交接

在该面板点 **准备手动交接…**，只输入或主动粘贴你希望带给 Freefall 的短指令（上限 1024 UTF-8 字节）。未填、超限或取消不会写剪贴板；点 **复制整段到剪贴板** 才把本栏的整段纯文本原样复制，不自动运行或发送。普通平台的粘贴动作只响应你自己按 ⌘V；Pack 不主动读取剪贴板，也不自动读取或添加聊天、任务、附件、路径或凭据。

关闭或清空仅丢弃栏内草稿，不保存、不入日志、不进入同步或备份。已确认复制的文字仍可能留在系统剪贴板。Pack 用 macOS 的“仅当前设备”范围写入，第三方本机剪贴板工具仍可能留存，你也不应把账号凭据、项目路径或私密资料填进来。Pack 不判断你填的内容是否敏感。

请自己打开官方 Freefall，在那里确认共享范围、权限和实际接收数据的模型，再亲自粘贴；只想听建议，可使用官方 Guide。没有安装或安装来源无法核对时，Pack 也只允许准备文字，不会替你启动或选择拷贝。

为什么没有“启动 Freefall”：该版本在[普通启动后](https://github.com/walidboulanouar/freefall/blob/e92774592e0f7502c630040acdf3fe2df6da1872/app/Sources/FreefallApp/main.swift#L102-L109)会进入 onboarding 或接回原会话环境；上游说明 dry-run 也会看真实屏幕。应先阅读[上游数据边界](https://github.com/walidboulanouar/freefall/blob/e92774592e0f7502c630040acdf3fe2df6da1872/README.md#what-leaves-your-computer)，由本人决定是否打开独立的官方应用、选择模型或授权。

这不是 Pack 调用官方 Freefall 的协议集成，不安装它、不嵌入模型，也不启动官方 MCP。上游确有[正式 MCP 文档](https://github.com/walidboulanouar/freefall/blob/e92774592e0f7502c630040acdf3fe2df6da1872/README.md#use-it-from-other-agents-mcp)，但当前默认工具可查看真实画面、提交任务或操作系统输入；安装/版本匹配不是对该协议的许可。只有独立审过可最小授权的本机接口和明确的用户操作范围后，再讨论加入。旧的离线演练是独立功能，不是正在运行的 Freefall。

CI 只写入临时的合成 bundle 和不是程序的占位内容，验证不存在、仅用户目录、元数据匹配/不匹配、重复候选、损坏/超限及符号链接拒绝。不拉官方 DMG，不接账户，不测试真实屏幕或点击。用户首次验收可只打开 Pack 检查窗口，在没有官方应用的情况下也可以核对状态和帮助链接。
