# 官方 Freefall v0.2.0 一键安装候选（真实按钮禁用）

Pack 的 **官方 Freefall（本机检测）→ 安装官方版** 显示目标、限制和待验收原因。真实启用须独立修改源码发布门；没有设置、环境变量、CLI 或其他绕过入口。旧安装检测及文字手动交接不变。

## 已固定的对象

- 官方 [Freefall v0.2.0 发布](https://github.com/walidboulanouar/freefall/releases/tag/v0.2.0)，[GitHub 资产元数据](https://api.github.com/repos/walidboulanouar/freefall/releases/assets/887410912)：Apple 芯片 Freefall-macOS.dmg，151,004,886 字节，SHA-256 f0b67141e14a2848ac3d886cc4d5a43937eef42269bdf50be07e1dd6ce6d0eb2。
- [独立校验作业](https://github.com/cyou1314/Pack/actions/runs/49762802100/job/153301657538) 只取得官方 SHA256SUMS（资产 887424159，363 字节，自身 SHA-256 4c900bbd101381747b3ebbcca7121540ff9348785d152abe9af80daa7c2ffc20），严格确认唯一 DMG 行与官方资产元数据一致。没有下载 DMG。
- 这固定发布字节，不等于 Apple 已验明发布者。上游发布说明仍称当前版没有 Developer ID 签名与公证。不修改 macOS 的首次打开流程。

## 预备实现

1. 用户点明确写着版本和目标的按钮才启动，要求 Apple 芯片和 macOS 14+，先校验目标不存在、拒绝非本地/不安全目录。仅固定官方 HTTPS GET 或一次固定的 GitHub CDN 302，严格查响应与最大字节、无账户/令牌/下载脚本；先校验流和暂存文件的完整 SHA-256。
2. 在同卷私有暂存目录使用系统 hdiutil 只读隔离挂载；只识别该目录的设备与卷。只复制确定的 Freefall.app；验证镜像内外 App 标识、版本和 arm64、包内相对链接、文件指纹及原有签名资源。保留原有 quarantine，缺失时通过 Launch Services 标记；不删除、降低、重签或绕过。
3. 卸载只限自己已证实的卷且不强制。然后把完整 App 原子提交到当前用户 ~/Applications，使用无替换的系统原语，在提交后复核。安装不启动 Freefall，不链接 MCP、模型、账户，不申请录屏/麦克风/辅助功能。
4. 取消只发生在原子提交前。挂载、复制或卸载一旦进入未确认状态，只保留隔离暂存，不能靠一次看不到卷来判定已清理。跨窗口和重启的固定私有暂存门闩拒绝重试；不会接管或删除遗留目录。即使命令已结束，只移除可验证的固定叶子，不递归清理暂存的 App 或未知条目；若已提交但最终未能核对，即使目标路径已消失，也把固定暂存门闩留到复核；不删除可能已属用户的应用，也不重试。

## 验收边界

CI 使用固定自造字节、网络/挂载/文件替身，另用空的合成 App 目录验证实际系统原子重命名不会覆盖。没有下载、挂载、启动或安装官方 DMG。真机开放前另验：Apple 芯片 macOS 支持、真实官方盘卷/内部布局与签名资源、实际 Gatekeeper quarantine 跨复制保持、hdiutil 进程与所有挂载清理、磁盘满/取消/竞争目标的回滚、已装版本不覆盖。只在经授权的隔离 Mac/VM 用正式包验证；不请求任何 Freefall 权限、不启动应用。
