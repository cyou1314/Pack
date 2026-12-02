# 设计：登录页容器接入（UI-DESIGN §12.6 落地，分发线第 1 件）

## 现状（已实证）
- §12.6 定稿齐全：添加成员（名字→参数化头像→发起）→「接入中 · 等待登录」
  → App 内嵌服务方登录页（密码只提交给服务方）→ 会话存成员独立本地分区
  → 过期从详情「重新登录」。
- App 壳已在：成员详情「成员本人登录 / 重新登录」按钮 + 登录 sheet 占位
  （Views.swift 约 1439 行「登录页容器 · 尚未接入」）；状态文案「接入中 ·
  等待登录」已接（PackApp.swift pendingMembers）。
- 头像占用登记已在中枢侧就绪（H3 + member_avatar_set）。

## 缺口（本设计补）
1. **WebView 本体**：WKWebView 包装 + 每成员一个持久 WKWebsiteDataStore
   （成员间隔离、随成员名命名）；非持久模式禁用。
2. **登录页注册表**：成员对应的服务方登录 URL 从哪来——按「脑源」登记：
   成员登记时带 provider 字段（中枢 member_register 可选参数，向后兼容），
   App 内置 provider→登录 URL 映射表（首批只放引擎已支持的服务）。
3. **完成判定**：登录页 URL 离开登录路由 **或** 成员点「我已登录」确认
   （双通道，防各家路由规则不一）；判定后成员状态由「接入中」转
   「已登录 · 待引擎接入」，App 把 login_state 写回中枢成员资料
   （只写状态枚举，不写任何会话内容）。
4. **引擎消费会话（关键决策点）**：
   - A 案（v1 建议）：App 在成员确认登录后，把该分区会话 cookie 导出给
     本机引擎的会话存储（仅本机、走钥匙串中转、导出动作在成员详情页
     显式可见），引擎沿用现有驱动方式。改动小、当天能通。
   - B 案（成品形态）：自动化收进 App 本体，由 App 驱动自家 WebView
     执行任务——即 §12.6 说的「内嵌会话收进 App 本体」。工程量大，
     需引擎重构，列为后续阶段，不挡 v1 分发。
5. **过期与重登**：引擎心跳/任务失败报会话失效 → 成员状态回「等待登录」，
   详情页「重新登录」重走同一容器（复用分区、不清数据）。

## 红线
- 密码/验证码只出现在服务方页面里，App 代码不读不存表单内容；
  WebView 禁 JS 注入读取表单。
- 会话数据永不进中枢、不进房间、不出本机；中枢只存 login_state 枚举。
- 每成员独立分区，删成员时连同分区一并清除（member_remove 联动，
  App 侧执行并回报）。

## 切片（拟）
- L1：WebView 容器 + 分区 + 注册表 + 完成判定 + 状态回写（纯 App +
  中枢一个可选字段），不接引擎——先让「加成员→登录→在线」全链走通。
- L2：A 案 cookie 交接给本机引擎 + 一张实卡验收。
- L3：过期检测与重登闭环、删成员清分区。

## Agent 原生账号会话（与 Muse 成员登录分离）

Agent 管理设置另有 `AgentNativeSessionView.swift`：ChatGPT、Gemini、豆包各自创建 `nativeAccount` Profile，并使用 Profile UUID 对应的独立持久 `WKWebsiteDataStore`。这条链路不复用 Muse 的 `MemberLoginWebView` Cookie 导出或 `MemberHandoff`，也不把站点数据交给 L2 Engine。删除 Agent Profile 前先关闭会话窗口，再清理对应 WebKit 分区和 Registry 元数据。当前提供本人交互式网页登录；ChatGPT/Gemini 另有固定页面适配器支持的用户确认文本发送及本次新回复读取，不读取历史消息文本、不导出 Cookie、不接入 Hub/群聊或无人值守任务。豆包保持手动网页交互。该 WebKit 控制不调用独立 Playwright Browser Driver；后者仍未接入 App/IPC。Google 登录是否允许 WKWebView 内嵌环境需在真实 Mac 验证，受限时不得绕过安全检查。
