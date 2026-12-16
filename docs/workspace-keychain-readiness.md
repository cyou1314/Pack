# Pack 试用包：Google 登录持久化前置核验

此诊断仅在 GitHub 托管 macOS 测试机上的零费用脚本中运行。先校验试用包配对、版本和签名，再直接调用 App 的独立进程入口；不打开 SwiftUI，不建立试用工作区，不启动 Hub，不读写真实 Google 钥匙串条目、配置或凭据，不访问网络。普通启动不运行诊断。

探针用一个随机命名空间和内容固定的合成项检查与 Google 登录保存相同的 data-protection 钥匙串选项：设备专用、不随 iCloud 同步、锁定时拒绝。独立进程分别创建、读回、核对并删除该条目，最后再次证明缺失。不会修改钥匙串设置、弹出交互授权、改签名或退回明文/旧钥匙串。删除仅在读回字节恰好是本次合成值时尝试。

- `ROUNDTRIP_AND_CLEANUP_VERIFIED`：这个候选签名和当前测试环境中的合成写入、另起进程读取与清理通过，不证明 Google OAuth 或实体双 Mac 通过。
- `BLOCKED:missing-entitlement`：当前签名没有相应权益，未创建记录。不能把它当成自动登录可用。
- `BLOCKED:interaction-blocked`、`BLOCKED:authentication-blocked`、`BLOCKED:keychain-unavailable`：交互、ACL 或系统服务未提供条件，未创建记录，不假装功能通过。
- `REOPEN_BLOCKED`、`CLEANUP_NOT_CONFIRMED` 或未预期的操作会使该项测试失败，不尝试扩大权限。失败日志只记录分类，不带账号、合成 UUID、材料原文或授权信息。

正式“保持登录”还需验证有权限的签名、可用的 Google 账号与桌面 OAuth 客户端、真实登录后重启与续签、登出/锁定/撤销以及两台 Mac 之间的隔离。Mac 上的 data-protection 钥匙串权益条件参见 [Apple TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) 和 [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)。
