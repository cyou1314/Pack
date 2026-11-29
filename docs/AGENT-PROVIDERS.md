# Provider 接入与 Credential Vault

## 候选 Provider

- ChatGPT / OpenAI API：独立 nativeAccount 与 officialAPI Profile。
- Gemini / Gemini API：分别使用 gemini 与 gemini-api ID。原生模式由用户在服务商允许的界面自行登录 Google 账号；官方 API 模式使用 Google AI Studio / Gemini Developer API 的 API key，不以个人网页登录态替代 API 凭证。
- 豆包 / 火山引擎 API：独立 Profile。
- Muse：保留现有 Engine。

Google 文档：[Gemini Apps](https://support.google.com/gemini/answer/13275745)、[Gemini 记忆](https://support.google.com/gemini/answer/16598469)、[Gemini API](https://ai.google.dev/gemini-api/docs)。个人历史、Gems、工具及关联应用的能力由服务商及账号资格决定，不承诺第三方自动化或 API 可访问这些能力。不得绕过登录、账号安全检查或访问限制。

## 凭证边界

新增 AgentCredentialVault，API Profile 使用 AgentCredentialReference.forProfile 生成 UUID 引用。Keychain generic-password service 为 com.cyou.pack.agent-api.v1，account 为 providerID:profileUUID。使用 Data Protection Keychain、非同步、WhenUnlockedThisDeviceOnly。不得以明文 JSON、命令行参数、环境变量或日志传输 API key。Native Profile 只使用独立浏览器会话存储，不把 Cookie/Google 密码录入 Vault。

插入不覆盖已有值；轮换和删除为独立显式操作。旧任意字符串引用不自动迁移，Vault 拒绝访问，Registry 兼容读取仍保留。后续 UI 必须使用 UUID 工厂和受信任的内部 Adapter；尚未实现 UI 接入与完整生命周期事务、实际 API 请求、浏览器 IPC、账号登录。Keychain backend 实际访问受签名及系统权限影响；CI 只验证编译和内存 backend，不声称签名 App 的实机 Keychain 已验证。失败时不降级到文件。

## API Profile 创建流程

新 API Profile 使用单一 AgentRegistryStore 实例的 provisionAPIProfile：先验证 Registry，原子保存创建意图日志，再插入 Keychain，最后原子持久化 Registry 并清理日志。写入失败或提交前检测到取消时，只回滚本次成功插入的凭证；重复凭证不会被删除。跨 await 期间阻止同一 Store 的其他元数据写操作。回滚失败返回 credentialCleanupRequired(profileID:)；调用方应保留该身份并显式处理，不得盲目重试或覆盖已有凭证。

该流程不是跨 Keychain 与文件系统的原子事务。单一 Store 的中断创建现在可凭持久化意图检查；跨进程写入、外部凭证写入、任意孤立凭证发现和签名 App 实机验收仍不在保证范围内。后续 UI 必须统一写入入口。现有 metadata-only insert 保留用于兼容导入，不用于新的 API Profile 创建。

## 已注册 API Profile 的凭证轮换

通过同一 Store 的 rotateAPICredential(id:apiKey:vault:) 操作：仅允许已登记的 officialAPI Profile，使用登记时的不可变身份及凭证引用；不覆盖其他 Profile，不创建缺失凭证，不改变 Registry 内容。与创建及元数据写操作共用互斥门。轮换前检查取消；Keychain 成功替换后不以取消为由回滚旧密钥。此操作仅替换本地保存的凭证，不代表服务商已撤销旧 Key，也不验证新 Key 在线有效性。

所有生命周期写操作应由同一 Store 所有者统一调用；直接调用 Vault 写接口或不同 Store 实例不受该门保护。崩溃后的孤立凭证恢复与 UI 接入仍待完成。测试使用内存 backend 注入重入及清理失败，不接触真实 Keychain。

## 本地凭证断开与恢复

统一由同一个 AgentRegistryStore 提供 apiCredentialAvailability、disconnectAPICredential、restoreAPICredential。三者只接受登记的 officialAPI Profile UUID，与创建、轮换、元数据操作共用操作门。状态检查只返回 available 或 missing，不返回 Key；仅 Keychain 确认不存在时才返回 missing，锁定、权限或数据错误继续抛出。

断开是明确的本地删除动作，保留 Profile、模型配置和身份引用，不删除原生会话、历史或其他 Profile。重复断开不存在的凭证为成功。恢复只能插入缺失的凭证，存在时拒绝覆盖；主动替换仍使用 rotateAPICredential。UI 应要求用户明确触发断开，并在执行 API 前检查本地凭证；本地 available 不代表远端认证成功。

此流程不撤销服务商侧 Key，不取消已经取得凭证的运行中请求，也不自动删除 Profile。元数据永久删除、孤立凭证发现、崩溃恢复、跨进程写入隔离及真机签名环境验证另行验收。

## 永久删除 API Profile 与异常恢复设计

永久删除已登记 API Profile 使用 removeDisconnectedAPIProfile：先显式断开本地凭证，再确认 Vault 返回明确的 missing，最后原子提交元数据删除。已存在密钥、Keychain 不可访问、非法引用、Native Profile 或未知身份均不能通过该入口。操作门仍仅保护同一 Store 实例。兼容性的 metadata-only remove 尚保留；新 UI 不得用于 API Profile 永久删除。

该顺序使中断后的已登记 Profile 仍可检查、恢复或重新删除，且不会为了删除元数据而自动撤销密钥。用户需明确确认永久删除；真实历史、运行中的任务及服务商侧密钥的清理由各自策略管理。

### 创建过程的持久化恢复日志

AgentRegistryStore 在私有 Registry 目录使用单条版本化 agent-provisioning.json。日志只包含 schemaVersion、operationID、providerID 和 profileID，不含 API Key、Cookie 或 Profile 自定义字段。Keychain 写入前原子保存意图；成功提交 Registry 或成功回滚后清理。已知重复插入、确定性参数校验失败清理意图且不删除密钥；不确定 backend 错误、回滚失败或清理失败保留恢复信息。Registry 已成功提交时，日志清理失败不会触发凭证回滚。

启动读取日志，拒绝异常类型、超大文件、未知版本或未知 API Provider。pendingProvisioningIntent 返回身份；inspectPendingProvisioning 只检查该身份与当前 Registry、Vault 的对应关系，区分 credentialAbsent、orphanCredentialPresent、registeredCredentialAvailable、registeredCredentialMissing、identityConflict。Keychain 非 missing 的错误仍然抛出，不视为不存在。恢复检查不会自动删除、接管或向远端发送凭证。

acknowledgeResolvedProvisioning 必须匹配 operationID 并重新检查状态，仅在凭证确认不存在或对应 Profile 已登记时清理日志。疑似孤立凭证与身份冲突保留日志，等待用户核验；仅疑似孤立凭证可进入下述显式处置。待处理日志阻止新的 API 创建以及同一身份的生命周期修改，其他身份仍可执行允许的操作。

这是中断检测和安全恢复入口，不是完整的跨存储事务。尚未提供孤立凭证的 UI 处置、跨进程锁、断电持久性保证或扫描未知来源的历史孤立凭证；真实 Keychain 及进程终止测试待 Mac 验收。新增测试使用内存 backend 和模拟重启状态，不操作真实密钥。

### 孤立凭证显式处置

resolveOrphanedProvisioning 只允许当前待处理 operationID 对应的 orphanCredentialPresent 状态。用户必须明确选择 adopt(profile) 或 discard，并重新输入与本地 Vault 中现有凭证完全匹配的 API Key。操作不返回或记录密钥，不向服务商发出请求。身份冲突、已登记 Profile、密钥不匹配及 Keychain 错误均不允许处置。

adopt 必须匹配日志中的 Provider、Profile UUID、officialAPI 模式和规范化凭证引用，并通过 Registry 校验；成功后保存元数据，不重写原密钥。保存失败时保留密钥及日志。discard 必须由用户明确确认，仅删除匹配的本地孤立密钥，不撤销服务商密钥，不影响其他 Agent。完成后清理意图日志；清理失败不得回滚已经成功的操作。

该机制以单一 Store 和受信任的 Vault 为前提；不提供跨进程原子性或证明日志本身的来源。不能重新提供匹配密钥时保留待核验状态，不能自动接管或删除。UI 与实机验收待完成。后续 Provider Adapter 只能使用已登记、模式一致、未被恢复流程阻塞的身份，且须独立实施调用授权。
