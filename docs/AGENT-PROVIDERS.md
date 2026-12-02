# Provider 接入与 Credential Vault

## 候选 Provider

- ChatGPT / OpenAI API：独立 nativeAccount 与 officialAPI Profile。
- Gemini / Gemini API：分别使用 gemini 与 gemini-api ID。原生模式由用户在服务商允许的界面自行登录 Google 账号；官方 API 模式使用 Google AI Studio / Gemini Developer API 的 API key，不以个人网页登录态替代 API 凭证。
- 豆包 / 火山引擎 API：独立 Profile。
- Muse：保留现有 Engine。

Google 文档：[Gemini Apps](https://support.google.com/gemini/answer/13275745)、[Gemini 记忆](https://support.google.com/gemini/answer/16598469)、[Gemini API](https://ai.google.dev/gemini-api/docs)。个人历史、Gems、工具及关联应用的能力由服务商及账号资格决定，不承诺第三方自动化或 API 可访问这些能力。不得绕过登录、账号安全检查或访问限制。

## 凭证边界

新增 AgentCredentialVault，API Profile 使用 AgentCredentialReference.forProfile 生成 UUID 引用。Keychain generic-password service 为 com.cyou.pack.agent-api.v1，account 为 providerID:profileUUID。使用 Data Protection Keychain、非同步、WhenUnlockedThisDeviceOnly。不得以明文 JSON、命令行参数、环境变量或日志传输 API key。Native Profile 只使用独立浏览器会话存储，不把 Cookie/Google 密码录入 Vault。

插入不覆盖已有值；轮换和删除为独立显式操作。旧任意字符串引用不自动迁移，Vault 拒绝访问，Registry 兼容读取仍保留。macOS 设置页已接入第一阶段 API Profile 管理和原生账号会话容器；原生网页对话目前仅有 ChatGPT/Gemini 的用户确认文本操作，Browser Driver IPC、主群聊自动调度及签名 App 的真实 Keychain 实机验收仍待完成。API Key 不降级到文件、命令行参数或日志。

## macOS Agent 管理界面第一阶段

设置页的 Agent 管理区当前支持 OpenAI、Gemini 与火山引擎官方 API Profile：添加配置、手动填写模型 ID、更新显示名称/模型 ID、轮换或恢复本机 API Key、显式断开本机密钥、在确认密钥缺失后删除 Profile，以及独立文本测试对话。Provider 选择和模型 ID 由用户确认；本阶段不调用模型列表接口、不自动猜测模型名称。

Agent Registry 元数据存放于 `~/Library/Application Support/Pack/Agents/`，专用目录创建时设置 0700 权限；发现目录为符号链接或权限不满足要求时拒绝读写，不自动 chmod 或迁移现有数据。API Key 仅写入 Data Protection Keychain。测试对话默认只存在当前设置窗口的内存中；经群主另行审阅确认的单条助手回复可以发布至 Hub 群聊；每次真实请求前显示费用确认，成功后显示 token 用量。测试请求使用统一 AgentProviderClient，不读取 Pack 主群聊上下文，不共享 Muse 或原生账号的上下文和记忆。

UI 的“本机密钥已保存”只表示 Keychain 中存在，不代表服务商已认证。断开只删除本机密钥副本，不撤销服务商侧 Key；删除 Profile 必须先断开且确认凭证缺失。安全恢复 UI 只允许用户确认 credentialAbsent / registeredCredentialAvailable / registeredCredentialMissing 状态；orphanCredentialPresent 和 identityConflict 保留并阻止写操作，不会自动接管或删除。

## macOS 原生账号会话第一阶段

设置页支持创建 ChatGPT（`chatgpt`）、Gemini（`gemini`）和豆包（`doubao`）原生账号 Profile。Profile 使用 `nativeAccount`、`nativeSession` UUID 引用、`providerAccount` 上下文边界及 `providerManaged` 记忆边界；不需要 API Key，不读取或写入 API Credential Vault。账号登录入口分别为：

- ChatGPT：`https://chatgpt.com/`（[OpenAI 官方网页入口](https://learn.chatgpt.com/docs/web)）
- Gemini：`https://gemini.google.com/`（[Google 官方 Gemini 网页入口与登录说明](https://support.google.com/gemini/answer/13278668)）
- 豆包：`https://www.doubao.com/chat/`

每个 Agent 使用以 Profile UUID 为标识的独立持久化 `WKWebsiteDataStore`。WebKit 管理该分区的站点数据；Pack 不读取密码、验证码、Cookie 或网页历史；发送前仅检查当前消息输入框是否为空，不导出 Cookie 到 Muse Engine、Browser Driver、Hub 或其他进程。用户可单独清除某个 Profile 的本机 WebKit 分区并保留配置，便于退出或切换账号；删除 Profile 前要求关闭对应会话窗口，显式删除会先清除本机 WebKit 分区，再删除 Registry 元数据。以上操作均不注销或删除服务商云端账号，也不删除服务商云端历史。用户确认登录状态只保存在本机偏好中，是用户自报状态，不是服务商认证或连通性验证。

本阶段的原生会话由用户在独立网页窗口中登录和交互；Profile 当前不启用任何 Pack Agent capability，仍不能被后台调度为聊天 Agent。服务商账号自己的历史、记忆、Gems/工具等能力仍由服务商网页及账号资格决定。Pack 不导入历史或记忆，不把这些能力暴露为 Pack Agent 工具，也不参与主群聊自动调度；仅支持用户审阅后的单条回复转发。

### 群聊回复转发（第一阶段）

官方 API 独立测试对话以及 ChatGPT/Gemini 原生会话的最新助手回复使用同一审阅窗口。用户点击“审阅并转发到群聊”，会冻结当前已加载的房间 ID、名称、Hub 地址和连接/房间代数，预览完整消息（包含群主转发标记、Agent 显示名、provider ID、连接模式；API 使用本次响应报告的模型 ID）。再次明确确认后才发送。群聊作者仍为真实的 owner，标记不代表经过服务商认证的 Agent 成员身份。

新 Hub 工具 `room_publish_agent_reply` 仅允许 owner，复用访问模式和外部成员闸门；写入时原子校验房间 ID/名称/未归档状态及 owner 当前凭证与访问模式。以普通 chat 写入，审计只记录房间和消息 ID，不记录回复内容。正文与来源标记合计最多 20,000 Unicode scalar（与 Python 字符长度一致），超长直接拒绝，不截断、不分拆。Pack 不附带请求 Prompt、账户标签、凭证引用、Cookie、其他历史或工具输出；回复本身可能包含敏感信息，仍需用户完整审阅。普通群聊消息遵循现有成员可见性和处理规则。

目标或连接在确认前变化则不发送；提交使用单次调用，不重试可能已写入的请求。没有可靠回执时提示结果不确定，必须到目标房间核对。该机制不是跨重启幂等协议，也不授予 Agent Hub token、成员身份、任务认领或自动广播能力；旧 Hub 缺少新工具时不会回退到其他写接口。仍需真实 Mac 验证两个入口的确认、取消和回执体验。

### 本机网页对话控制（受限实验）

Agent 会话窗口为 ChatGPT 与 Gemini 提供一条用户主动触发的文本操作路径：用户在 Pack 中编辑 Prompt，查看二次确认，再由固定的 WebKit 页面适配器填写输入框并点击发送；Pack 只等待并读取本次新出现的最后一条助手回复。基线只统计回复容器数量，不提取既有历史文本。操作只允许精确的 HTTPS 主聊天 Origin（`https://chatgpt.com` 或 `https://gemini.google.com`）；遇到页面控件缺失、重复、输入框已有非空草稿、Origin 不符或回复超限时失败关闭。发送分为预填、有限等待发送按钮启用、再次校验后点击三个阶段；等待最多 5 秒，超时不点击，保留一个明确标记的待处理草稿，并提供只在会话/输入内容仍匹配时才生效的清除动作。取消发生在预填操作期间时，会先收回等待并记录网页草稿；发送点击的执行结果若无法确认，会保留重试锁，直到在同一会话中识别到本次用户消息，避免盲目重复发送；新会话发送后会暂时屏蔽页面交互，并先用消息节点数量绑定服务商新分配的路由；绑定前不读取任何消息文本。绑定后每次快照及草稿清理都会先验证精确会话路由，再读取本次消息文本；无法绑定时失败关闭，要求用户人工检查并通过明确的二次确认解除本机草稿锁（不会修改网页内容）。确认点击成功后，取消只停止 Pack 本机等待，不保证终止服务商网页中已经开始的生成。Prompt 上限 16 KiB，回复上限 64 KiB。

这不是任意浏览器控制 API，不接受模型生成的 JavaScript、CSS Selector、URL 或点击指令；不读取 Cookie、密码、验证码、历史消息、页面快照或工具清单，不上传页面内容。回复默认显示在本机窗口，可由用户手动复制或另行确认转发；不会自动发布到 Hub/群聊，也不启用 `chat`、`browserAutomation` 或其他 Agent capability。ChatGPT 与 Gemini 页面 DOM 会变化，选择器不匹配时必须停止，不得猜测控件。豆包暂时只支持用户手动浏览。该功能不承诺可调用账号内的文件、Gems、扩展或其他工具；这些仍由服务商页面和账号资格控制。

CI 可以验证 Swift 编译、策略单测和包构建，但不能证明真实账号登录、WKWebView 兼容性、页面选择器或服务商响应流程。需要在真实 Mac 上分别验证 ChatGPT/Gemini 登录和文本往返；Google 登录若拒绝 WKWebView，不能伪造浏览器身份或绕过安全检查。后续要接入自动群聊调度，必须另设每次任务授权、可见执行、取消/超时和结果审阅步骤。

**嵌入式登录限制：** Google 当前列出的 Gemini 网页支持浏览器包括 Chrome、Safari、Firefox、Opera 和 Edge；其帮助文档没有明确承诺 WKWebView 内嵌登录可用。若服务商拒绝嵌入式浏览器或要求额外安全检查，Pack 不尝试伪造 User-Agent、注入 Cookie 或绕过登录检查；须在真实 Mac 上验证，必要时再设计独立浏览器配置接入。登录状态按钮只表示用户手动确认，不自动判断登录成功。

## Provider Adapter 第一阶段

统一入口为 `AgentProviderClient.send(request, profileID:, executionID:)`，调用方必须为每次逻辑请求提供稳定的执行 ID，不再由 Provider Client 隐式生成。调用前读取已登记 Profile，验证 officialAPI 模式、chat capability 和模型 ID；然后通过本机 `AgentExecutionJournal` 持久化请求指纹与状态。发送前先写入 `dispatching`，成功响应先落本机再返回；相同执行 ID 和相同请求会读取本机完成结果，指纹冲突会被拒绝。进程重启后遗留的 `dispatching` 和发送后的不确定传输错误会进入 `outcomeUnknown`，绝不自动重发。未实现 Adapter 的 Provider 在读取密钥前拒绝，不进行网络请求。

| Profile providerID | Adapter | HTTP API | 状态 |
|---|---|---|---|
| openai | OpenAIResponsesAdapter | POST https://api.openai.com/v1/responses | 第一阶段文本请求已实现 |
| gemini-api | GeminiInteractionsAdapter | POST https://generativelanguage.googleapis.com/v1/interactions | 第一阶段文本请求已实现 |
| volcengine | VolcengineChatAdapter | POST https://ark.cn-beijing.volces.com/api/v3/chat/completions | 文本及 SSE 流式 Adapter、Profile UI 已接入；真实请求仍需核准 USD 费率 |
| 其他 | — | — | 不允许通过 API Client |

OpenAI 使用 Responses API 的 Bearer Header、role/content input 和 max_output_tokens，并显式设置 store=false。Gemini 新项目使用官方推荐的 Interactions API（稳定 v1），API Key 通过 x-goog-api-key Header 传递；system_instruction、user_input/model_output 历史步骤及 generation_config.max_output_tokens 按官方协议映射，并显式设置 store=false。两个 Adapter 都由 Pack 提供完整消息历史，不依赖服务商保存的远端会话。store=false 仅关闭响应存储/后续检索功能，不等同于服务商的 Zero Data Retention；仍须遵守服务商关于安全监控、滥用检测和数据保留的适用政策。Gemini GenerateContent 仍有官方文档；Pack 新接入优先采用 Google 当前推荐的 Interactions API，第一阶段暂不实现 GenerateContent Adapter。

本机预算只按已核对的标准档结算。OpenAI 显式选择标准档，使用显式缓存模式且不设置断点，并拒绝超出短上下文定价范围的预算请求。Gemini 显式选择标准档，账务输出 token 包括单列的思考 token。服务商回执档位不符或用量不完整时保留预留金额，已成功的文本结果仍可在本机读取。
[OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create) · [Gemini Interactions API](https://ai.google.dev/api/interactions)

公共消息协议当前只支持 system/user/assistant 纯文本。统一响应包含 provider/model/text/token usage/request ID。HTTP 401/403、429、重定向、其他非成功状态、传输失败、无文本和不完整响应被分类；不会自动重试，避免未知幂等性导致重复计费。请求使用 HTTPS 固定官方 Host、无 URL 查询密钥、无 Cookie 的临时 URLSession；重定向被拒绝。请求和响应体不写日志，API Key 不进入请求 Body；OpenAI 与 Gemini 的服务端响应存储均关闭，避免默认保留服务商侧的对话响应。

当前独立测试对话支持 SSE 文本流式预览；不支持 tool/function calling、MCP、图像/音频/视频输入输出、JSON Schema、Provider 原生长期对话状态或远端会话恢复。Responses/Interactions API 虽具备更多能力，Pack 暂不开放工具执行权限；后续工具调用必须由 Pack 的独立授权/审批层接管，不能把模型输出的工具请求直接执行。API 调用仍需用户配置有效 Key、模型 ID 和账户额度；CI 的模拟 HTTP 测试不代表真实 API Key、账单或在线连通性已验证。

官方接口依据：[OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create)、[Gemini Interactions API](https://ai.google.dev/api/interactions)。Google 当前文档推荐 Interactions API 用于新项目，且说明稳定 v1 可用。

## API Profile 创建流程

新 API Profile 使用单一 AgentRegistryStore 实例的 provisionAPIProfile：先验证 Registry，原子保存创建意图日志，再插入 Keychain，最后原子持久化 Registry 并清理日志。写入失败或提交前检测到取消时，只回滚本次成功插入的凭证；重复凭证不会被删除。跨 await 期间阻止同一 Store 的其他元数据写操作。回滚失败返回 credentialCleanupRequired(profileID:)；调用方应保留该身份并显式处理，不得盲目重试或覆盖已有凭证。

该流程不是跨 Keychain 与文件系统的原子事务。单一 Store 的中断创建现在可凭持久化意图检查；跨进程写入、外部凭证写入、任意孤立凭证发现和签名 App 实机验收仍不在保证范围内。Agent 管理 UI 统一经同一个 Store 执行创建；现有 metadata-only insert 保留用于兼容导入，不用于新的 API Profile 创建。

## 已注册 API Profile 的凭证轮换

通过同一 Store 的 rotateAPICredential(id:apiKey:vault:) 操作：仅允许已登记的 officialAPI Profile，使用登记时的不可变身份及凭证引用；不覆盖其他 Profile，不创建缺失凭证，不改变 Registry 内容。与创建及元数据写操作共用互斥门。轮换前检查取消；Keychain 成功替换后不以取消为由回滚旧密钥。此操作仅替换本地保存的凭证，不代表服务商已撤销旧 Key，也不验证新 Key 在线有效性。

所有生命周期写操作应由同一 Store 所有者统一调用；直接调用 Vault 写接口或不同 Store 实例不受该门保护。管理 UI 已提供轮换入口和孤立凭证人工处置入口；真实 Keychain 的签名 App 实机验收仍待完成。测试使用内存 backend 注入重入及清理失败，不接触真实 Keychain。

## 本地凭证断开与恢复

统一由同一个 AgentRegistryStore 提供 apiCredentialAvailability、disconnectAPICredential、restoreAPICredential。三者只接受登记的 officialAPI Profile UUID，与创建、轮换、元数据操作共用操作门。状态检查只返回 available 或 missing，不返回 Key；仅 Keychain 确认不存在时才返回 missing，锁定、权限或数据错误继续抛出。

断开是明确的本地删除动作，保留 Profile、模型配置和身份引用，不删除原生会话、历史或其他 Profile。重复断开不存在的凭证为成功。恢复只能插入缺失的凭证，存在时拒绝覆盖；主动替换仍使用 rotateAPICredential。UI 要求用户明确触发断开，并在执行测试 API 前检查本地凭证；本地 available 不代表远端认证成功。

此流程不撤销服务商侧 Key，不取消已经取得凭证的运行中请求，也不自动删除 Profile。元数据永久删除、孤立凭证发现、崩溃恢复、跨进程写入隔离及真机签名环境验证另行验收。

## 永久删除 API Profile 与异常恢复设计

永久删除已登记 API Profile 使用 removeDisconnectedAPIProfile：先显式断开本地凭证，再确认 Vault 返回明确的 missing，最后原子提交元数据删除。已存在密钥、Keychain 不可访问、非法引用、Native Profile 或未知身份均不能通过该入口。操作门仍仅保护同一 Store 实例。兼容性的 metadata-only remove 尚保留；管理 UI 仅在本机密钥明确 missing 时开放永久删除。

该顺序使中断后的已登记 Profile 仍可检查、恢复或重新删除，且不会为了删除元数据而自动撤销密钥。用户需明确确认永久删除；真实历史、运行中的任务及服务商侧密钥的清理由各自策略管理。

### 创建过程的持久化恢复日志

AgentRegistryStore 在私有 Registry 目录使用单条版本化 agent-provisioning.json。日志只包含 schemaVersion、operationID、providerID 和 profileID，不含 API Key、Cookie 或 Profile 自定义字段。Keychain 写入前原子保存意图；成功提交 Registry 或成功回滚后清理。已知重复插入、确定性参数校验失败清理意图且不删除密钥；不确定 backend 错误、回滚失败或清理失败保留恢复信息。Registry 已成功提交时，日志清理失败不会触发凭证回滚。

启动读取日志，拒绝异常类型、超大文件、未知版本或未知 API Provider。pendingProvisioningIntent 返回身份；inspectPendingProvisioning 只检查该身份与当前 Registry、Vault 的对应关系，区分 credentialAbsent、orphanCredentialPresent、registeredCredentialAvailable、registeredCredentialMissing、identityConflict。Keychain 非 missing 的错误仍然抛出，不视为不存在。恢复检查不会自动删除、接管或向远端发送凭证。

acknowledgeResolvedProvisioning 必须匹配 operationID 并重新检查状态，仅在凭证确认不存在或对应 Profile 已登记时清理日志。疑似孤立凭证与身份冲突保留日志，等待用户核验；仅疑似孤立凭证可进入下述显式处置。待处理日志阻止新的 API 创建以及同一身份的生命周期修改，其他身份仍可执行允许的操作。

这是中断检测和安全恢复入口，不是完整的跨存储事务。孤立凭证的显式 UI 处置已接入；跨进程锁、断电持久性保证和扫描未知来源的历史孤立凭证仍未实现。真实 Keychain 及进程终止测试待 Mac 验收。新增测试使用内存 backend 和模拟重启状态，不操作真实密钥。

### 孤立凭证显式处置

resolveOrphanedProvisioning 只允许当前待处理 operationID 对应的 orphanCredentialPresent 状态。用户必须明确选择 adopt(profile) 或 discard，并重新输入与本地 Vault 中现有凭证完全匹配的 API Key。操作不返回或记录密钥，不向服务商发出请求。身份冲突、已登记 Profile、密钥不匹配及 Keychain 错误均不允许处置。

adopt 必须匹配日志中的 Provider、Profile UUID、officialAPI 模式和规范化凭证引用，并通过 Registry 校验；成功后保存元数据，不重写原密钥。保存失败时保留密钥及日志。discard 必须由用户明确确认，仅删除匹配的本地孤立密钥，不撤销服务商密钥，不影响其他 Agent。完成后清理意图日志；清理失败不得回滚已经成功的操作。

该机制以单一 Store 和受信任的 Vault 为前提；不提供跨进程原子性或证明日志本身的来源。不能重新提供匹配密钥时保留待核验状态，不能自动接管或删除。管理 UI 已提供显式 adopt/discard 入口：接管需要填写显示名称和模型 ID，接管或删除都必须重新输入与孤立凭证逐字节匹配的 API Key，删除还需二次确认。真实 Keychain 的签名 App 实机验收仍待完成。后续 Provider Adapter 只能使用已登记、模式一致、未被恢复流程阻塞的身份，且须独立实施调用授权。

### 火山方舟文本 Adapter

官方 [Chat API](https://docs.volcengine.com/docs/ark/chat-api?lang=zh) 使用固定中国区 HTTPS 数据面地址、Bearer API Key、system/user/assistant 文本消息、max_completion_tokens（含思考 token）、service_tier=default。流式请求使用 stream_options.include_usage；仅展示 content，不展示 reasoning_content，需收到 stop 及 [DONE] 才接受完整响应；usage 缺失或不一致时不猜测用量。复用私有 journal、Vault 和禁止重定向的 transport；断流仍为 outcomeUnknown，不自动重发，现有 UI 清理临时预览。不会自动落盘请求正文或原始 SSE，已完成文本仅由现有本机执行日志保存。方舟定价为人民币及分档计费，当前 USD 预算目录尚未核准方舟模型费率；不虚构转换或绕过预算，生产 UI 请求会在调用前被拒绝，待核准计价后才能实际调用。模拟测试不代表真实账号验收。

#### 人民币计价计算基础（未开放真实请求）

`AgentArkTextPricing` 保存 2026-12-02 核对的官方常规在线推理文本价格快照（[官方模型价格](https://docs.volcengine.com/docs/ark/model-pricing?lang=zh)）。分档按输入长度选择整次请求的费率，金额用整数 micro-CNY（1 元 = 1,000,000）向上取整，不进入旧 USD 账本。仅为文本 token 报价上界，不包含缓存存储、其他服务或计费模式；模型版本、接入点身份与缓存策略尚待独立确认。未知名称或超出表内上下文拒绝。未引入汇率，也未开放真实付费请求。下一步需要明确币种的持久化预算、运行范围及账本兼容性、服务商实际计费档位和回执验证，完成后再启用。
