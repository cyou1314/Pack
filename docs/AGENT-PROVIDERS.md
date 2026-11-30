# Provider 接入与 Credential Vault

## 候选 Provider

- ChatGPT / OpenAI API：独立 nativeAccount 与 officialAPI Profile。
- Gemini / Gemini API：分别使用 gemini 与 gemini-api ID。原生模式由用户在服务商允许的界面自行登录 Google 账号；官方 API 模式使用 Google AI Studio / Gemini Developer API 的 API key，不以个人网页登录态替代 API 凭证。
- 豆包 / 火山引擎 API：独立 Profile。
- Muse：保留现有 Engine。

Google 文档：[Gemini Apps](https://support.google.com/gemini/answer/13275745)、[Gemini 记忆](https://support.google.com/gemini/answer/16598469)、[Gemini API](https://ai.google.dev/gemini-api/docs)。个人历史、Gems、工具及关联应用的能力由服务商及账号资格决定，不承诺第三方自动化或 API 可访问这些能力。不得绕过登录、账号安全检查或访问限制。

## 凭证边界

新增 AgentCredentialVault，API Profile 使用 AgentCredentialReference.forProfile 生成 UUID 引用。Keychain generic-password service 为 com.cyou.pack.agent-api.v1，account 为 providerID:profileUUID。使用 Data Protection Keychain、非同步、WhenUnlockedThisDeviceOnly。不得以明文 JSON、命令行参数、环境变量或日志传输 API key。Native Profile 只使用独立浏览器会话存储，不把 Cookie/Google 密码录入 Vault。

插入不覆盖已有值；轮换和删除为独立显式操作。旧任意字符串引用不自动迁移，Vault 拒绝访问，Registry 兼容读取仍保留。本机 API Agent 管理 UI 已接入；完整生命周期事务、群聊/Runtime 调度、浏览器 IPC、原生账号登录及签名 App 的实机 Keychain 验收仍待完成。API Key 不降级到文件、命令行参数或日志。

## Provider Adapter 第一阶段

统一入口为 AgentProviderClient.send(request, profileID:)。调用前必须从 AgentRegistryStore 读取已登记 Profile，验证 officialAPI 模式、chat capability、模型 ID，并阻止同一 Profile 存在未解决的凭证恢复日志；随后从 AgentCredentialVault 读取 API Key。未实现 Adapter 的 Provider 在读取密钥前拒绝，不进行网络请求。

| Profile providerID | Adapter | HTTP API | 状态 |
|---|---|---|---|
| openai | OpenAIResponsesAdapter | POST https://api.openai.com/v1/responses | 第一阶段文本请求已实现 |
| gemini-api | GeminiInteractionsAdapter | POST https://generativelanguage.googleapis.com/v1/interactions | 第一阶段文本请求已实现 |
| volcengine | — | — | 仅登记候选，尚无 Adapter |
| 其他 | — | — | 不允许通过 API Client |

OpenAI 使用 Responses API 的 Bearer Header、role/content input 和 max_output_tokens，并显式设置 store=false。Gemini 新项目使用官方推荐的 Interactions API（稳定 v1），API Key 通过 x-goog-api-key Header 传递；system_instruction、user_input/model_output 历史步骤及 generation_config.max_output_tokens 按官方协议映射，并显式设置 store=false。两个 Adapter 都由 Pack 提供完整消息历史，不依赖服务商保存的远端会话。store=false 仅关闭响应存储/后续检索功能，不等同于服务商的 Zero Data Retention；仍须遵守服务商关于安全监控、滥用检测和数据保留的适用政策。Gemini GenerateContent 仍有官方文档；Pack 新接入优先采用 Google 当前推荐的 Interactions API，第一阶段暂不实现 GenerateContent Adapter。

公共消息协议当前只支持 system/user/assistant 纯文本。统一响应包含 provider/model/text/token usage/request ID。HTTP 401/403、429、重定向、其他非成功状态、传输失败、无文本和不完整响应被分类；不会自动重试，避免未知幂等性导致重复计费。请求使用 HTTPS 固定官方 Host、无 URL 查询密钥、无 Cookie 的临时 URLSession；重定向被拒绝。请求和响应体不写日志，API Key 不进入请求 Body；OpenAI 与 Gemini 的服务端响应存储均关闭，避免默认保留服务商侧的对话响应。

当前不支持 streaming、tool/function calling、MCP、图像/音频/视频输入输出、JSON Schema、Provider 原生长期对话状态或远端会话恢复。Responses/Interactions API 虽具备更多能力，Pack 暂不开放工具执行权限；后续工具调用必须由 Pack 的独立授权/审批层接管，不能把模型输出的工具请求直接执行。API 调用仍需用户配置有效 Key、模型 ID 和账户额度；CI 的模拟 HTTP 测试不代表真实 API Key、账单或在线连通性已验证。

官方接口依据：[OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create)、[Gemini Interactions API](https://ai.google.dev/api/interactions)。Google 当前文档推荐 Interactions API 用于新项目，且说明稳定 v1 可用。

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

这是中断检测和安全恢复入口，不是完整的跨存储事务。尚未提供跨进程锁、断电持久性保证或扫描未知来源的历史孤立凭证；真实 Keychain 及进程终止测试待 Mac 验收。新增测试使用内存 backend 和模拟重启状态，不操作真实密钥。

### 孤立凭证显式处置

resolveOrphanedProvisioning 只允许当前待处理 operationID 对应的 orphanCredentialPresent 状态。用户必须明确选择 adopt(profile) 或 discard，并重新输入与本地 Vault 中现有凭证完全匹配的 API Key。操作不返回或记录密钥，不向服务商发出请求。身份冲突、已登记 Profile、密钥不匹配及 Keychain 错误均不允许处置。

adopt 必须匹配日志中的 Provider、Profile UUID、officialAPI 模式和规范化凭证引用，并通过 Registry 校验；成功后保存元数据，不重写原密钥。保存失败时保留密钥及日志。discard 必须由用户明确确认，仅删除匹配的本地孤立密钥，不撤销服务商密钥，不影响其他 Agent。完成后清理意图日志；清理失败不得回滚已经成功的操作。

该机制以单一 Store 和受信任的 Vault 为前提；不提供跨进程原子性或证明日志本身的来源。不能重新提供匹配密钥时保留待核验状态，不能自动接管或删除。恢复 UI 已接入，实机验收待完成。Provider Adapter 只能使用已登记、模式一致、未被恢复流程阻塞的身份，且须独立实施调用授权。

## Mac App 本机 Agent 管理（第一版）

入口：设置 → Agent 管理 · 本机。AgentSettingsModel.shared 在一个 App 进程内统一持有 Registry、Vault 和操作状态；配置目录为当前用户 Application Support/com.cyou.pack.agent-profiles（新建目录权限 0700），不修改 ~/.pack/config.json 或已有存储权限。目录或快照异常时停止并提示，不自动重置。尚未实现跨进程互斥，勿同时运行多个独立 Pack 实例操作同一目录。

支持 OpenAI、Gemini 官方 API Profile 添加（名称、账户实际可用的模型 ID、SecureField 密钥）、编辑名称及模型、查看本地凭证状态、恢复缺失密钥、显式轮换、断开及断开后的永久配置删除。密钥不写入 UserDefaults、Registry、Hub 或日志，操作输入清理；SecureField 不是内存清零保证。凭证读取失败不等同于缺失，永久删除必须由 Store 再次验证不存在。孤立凭证仅在当前操作身份及原密钥匹配时恢复或经用户确认删除；身份冲突不自动修复。

在线测试明确确认后才发出一次固定合成文本 Reply with OK.，最大输出 128 tokens、请求超时参数 60 秒，不发送群聊、历史、文件或记忆，不自动重试，不承诺停止远端处理或费用。成功仅表示服务商返回文本；响应仅保留在当前 App 进程内。API 账户额度、签名与系统 Keychain 权限需在 Mac 验证。原生账号显示但不由本页配置；火山引擎未实现调用；该界面不会自动注册 Hub 成员或绑定 Runtime。

### Mac 实机验收清单（未执行）

1. 打开设置，确认空存储提示；添加两个 API Profile，重启 App 后列表与模型仍在。
2. 同进程两个窗口查看同一状态，禁止操作期间重复写入；取消确认不发出网络请求、不删除凭证。
3. 使用专用测试账号密钥，检查钥匙串保存、轮换、断开、恢复和删除；检查配置中没有明文密钥。拒绝系统访问或锁定钥匙串时不显示为缺失，不允许永久删除。
4. 显式确认固定文本测试，分别验证 OpenAI/Gemini 的成功、无效密钥、无效模型、额度限制、取消和超时；确认无自动重试、不发送群聊内容。
5. 使用合成恢复记录验证安全清理、密钥不匹配、孤立恢复、确认删除和身份冲突。不要使用生产凭证制造故障。
6. 检查设置页窗口尺寸、键盘输入、中文名称、深色模式及重复打开；确认 Muse、成员、群聊和现有 Hub 设置不受影响。

CI 的 PackCore 单元测试覆盖已有 Registry/Vault/Adapter 契约，App 构建验证 SwiftUI 编译；不替代以上 GUI、签名 Keychain 或真实服务商验收。
