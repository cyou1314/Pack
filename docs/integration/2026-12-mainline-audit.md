<!-- 审计：gpt-6.2-astra（首席架构师）产出，数据由监督者 Muse 于 2026-12-02 用 git 对远端仓库逐文件核对；两处事实/路径笔误已由监督者修正。 -->

# 2026-12 Mainline 集成审计

## 目的与裁决

本审计依据远端 Git 文件级比对结果，修正对 PR #52 与当前 main 关系的判断，并据此确定 M2 集成路线。

**裁决：以 #52 作为集成载体。** 不关闭 #52，也不把它未经核对地原样并入。#52 是与 main 平行的实现线，包含一组已移植到该线上的 M2 能力；main 上 #53–#71 与其主题重叠，不代表其文件或实现已被替代。应将 #52 同步到集成基线后，逐个审查其 21 个分叉文件，并以切片方式验收其独有 PORT 成果。

## 基线与分支创建点

- #52 的 merge-base：`8458a50`（2026-11-25）。
- #52 相对 main：ahead 92 个提交、behind 17 个提交。
- 自 merge-base 起，#52 改动 205 个文件，累计 `+26,723 / −265` 行。
- 当前 Foundation 相对 main：ahead 29 个提交、behind 138 个提交。2026-11-26 审计时 Foundation behind 为 121；其后 main 又前进 17 个提交，与当前差值吻合。
- 集成同步目标：`0f0d817`。以 #52 为集成载体时，应先将其同步到该目标，再处理共享文件差异。
- 新建集成分支不再是独立 WP1；若需工作分支，应从收编后的 #52 工作基线派生，并记录其对应提交。

## CI 冻结清单

集成期间以 `ci.yml` 的四个 job 为冻结清单。不得静默删除、降级或绕过其中任一 job；变更须说明原因并获得审核。

| Job | 检查 | 运行环境 | 约束 |
|---|---|---|---|
| `hub` | Hub / regression | Ubuntu | 保留 Hub 回归检查 |
| `runtime` | Runtime / tests | Ubuntu | 保留 Runtime 测试 |
| `app` | macOS App / build | macOS | 保留 App 构建 |
| `browser` | Browser / Chromium isolation | macOS | 保留 Chromium 隔离检查；超时 15 分钟 |

## PR #52 文件级清点

对 #52 的 205 个文件逐一与当前 main 比对 blob，结果如下：

- **0 个**：内容完全相同。
- **21 个**：main 中存在，但 blob 内容不同，即共享路径全部分叉。
- **184 个**：main 中不存在，是 #52 的独有文件。

因此，不能以标题或主题相似度推断 #52 已被 #53–#71 取代。#52 的 184 个独有文件包括 Hub 侧模块及配套测试、Runtime 新实现、App 实现和移植文档等，形成一条独立的 M2 PORT 实现线。

### 21 个分叉文件

以下文件均在两条实现线上存在，但当前内容不同；集成时必须逐个比较并作出有记录的取舍，不得以整批覆盖代替审查。

1. `.github/workflows/ci.yml`
2. `app/Sources/PackApp/HubClient.swift`
3. `app/Sources/PackApp/PackApp.swift`
4. `app/Sources/PackApp/Views.swift`
5. `app/Sources/PackCore/AgentCredentialVault.swift`
6. `app/Sources/PackCore/AgentLocalAccountResolver.swift`
7. `app/Sources/PackCore/AgentRegistry.swift`
8. `app/Tests/PackCoreTests/AgentLocalAccountResolverTests.swift`
9. `docs/PACK-V2-STATUS.md`
10. `hub/collaboration_policy.py`
11. `hub/collaboration_store.py`
12. `hub/hub.py`
13. `hub/test_collaboration_policy.py`
14. `hub/test_collaboration_store.py`
15. `installer/BUILDING.md`
16. `installer/build-dmg.sh`
17. `installer/manager.py`
18. `installer/test_manager_paths.py`
19. `runtime/browser-driver/README.md`
20. `runtime/muse4ai-bridge/bridge.mjs`
21. `runtime/runtime.mjs`

184 个 main 不存在的文件包括但不限于：

- Hub：`hub/agent_events.py`、`hub/agent_event_gateway_boundary.py`、`hub/agent_event_consumers.py`、`hub/agent_session_projector.py`、`hub/agent_sessions.py`、`hub/registry_*_port.py` 系列、`hub/agent_registry_shadow.py`、`hub/collaboration_dispatch.py`，以及对应的 `test_*_port` 测试。
- Runtime：`runtime/agent-core/`（包括 `supervisor.mjs`、`sqlite-event-store.mjs`、`event-delivery-worker.mjs`、`registry.mjs`、`contract.mjs` 等）；`runtime/browser-driver/` 原生任务管道系列。
- App：`app/Sources/PackCore/` 下的 `AgentAccountManager`、`AgentAPICollaborationHost`、`NativeTaskExecutionController` 等，以及 App 侧 `CollaborationWorkspaceView` 等实现。
- 文档：约 40 份 `docs/PACK-V2-*-PORT.md` 移植文档。

以上独有文件作为待验收 PORT 成果保留；“独有”本身不等于已通过功能、安全或兼容性验收。

## Foundation 最新对账

当前 Foundation 相对 main：ahead 29、behind 138。双方重叠文件由 17 个增至 24 个。新增的 7 个重叠文件为：

- `app/Sources/PackApp/Views.swift`
- `hub/preflight.sh`
- `local/README.md`
- `local/install-local.sh`
- `local/uninstall-local.sh`
- `run-all-suites.sh`
- `tests/hub-staging56/run_tests.sh`

其余 17 个重叠文件与 2026-11-26 对账文档一致。Foundation 与 main 仍是大幅分叉的两条线；本次不以 Foundation 的整体合并作为 #52 集成步骤。只审查与当前目标直接相关的重叠文件和变更。

## M2 切片清单与依赖

下列切片以 #52 已有 PORT 文件作为现状基线。每个切片须先核对其依赖、接口和测试，再独立验收；不得把代码存在视作功能已验证。

| 切片 | #52 已有成果（代表性文件） | 主要依赖与验收顺序 |
|---|---|---|
| 1. 注册表接口与适配 | `hub/registry_*_port.py`、`hub/agent_registry_shadow.py`；Runtime `agent-core/registry.mjs`、`contract.mjs` | 先确定唯一注册表权威及兼容边界；再验证 Hub 端口契约与 Runtime 契约、错误处理及测试 |
| 2. Agent 事件与交付 | `hub/agent_events.py`、`hub/agent_event_gateway_boundary.py`、`hub/agent_event_consumers.py`；Runtime `event-delivery-worker.mjs`、`sqlite-event-store.mjs` | 依赖注册表/标识契约；先核对事件契约和持久化，再核对边界、消费者、重试与交付 |
| 3. Agent Session | `hub/agent_sessions.py`、`hub/agent_session_projector.py`；Runtime `supervisor.mjs` | 依赖事件模型和持久化；验证 session 状态投影、恢复语义及重复事件处理 |
| 4. Collaboration Hub | `hub/collaboration_dispatch.py`，以及 #52 对 collaboration 相关共享文件的改动 | 依赖前述注册表、事件与 session 边界；逐项处理 policy、store、hub 相关分叉文件，再验收 dispatch 与既有调用方 |
| 5. Runtime 原生任务管道 | `runtime/browser-driver/` 原生任务管道系列 | 依赖 Runtime contract、事件交付及 supervisor；验证任务生命周期、隔离与失败恢复 |
| 6. App 账户、协作与原生任务接入 | `app/Sources/PackCore/` 下的 `AgentAccountManager`、`AgentAPICollaborationHost`、`NativeTaskExecutionController` 等；App 侧 `CollaborationWorkspaceView` 等 | 依赖 Hub/Runtime 已冻结的契约；逐个处理 App 共享文件差异后，验证账户、协作与任务端到端路径 |
| 7. PORT 文档与发布/安装流程 | `docs/PACK-V2-*-PORT.md`；installer 相关改动 | 依赖各代码切片的验收结论；文档应反映实现事实，安装改动须通过 CI 中对应回归检查 |

以上依赖顺序是验收顺序，不表示必须把所有切片合并为一个发布批次。发现跨切片阻塞时，应明确记录依赖和未完成项。

## 注册表统一决定

采用**单一规范注册表接口**：注册表端口/契约是调用方依赖的边界；具体实现由该边界后的实现负责。Hub、Runtime 与 App 不得各自维护互不一致的权威注册表。

`agent_registry_shadow` 仅作为迁移期兼容/影子核对机制，不作为第二个生产事实源。验收前必须说明它读取、写入和退出的边界；不得让 shadow 与规范注册表双写后各自形成权威状态。注册表切换或清理应有测试和回滚方案。

## 修正后的工作包顺序

1. **收编 #52 为集成载体。** 建立工作分支并记录基线提交；不再从当前 main 另起一条与 #52 平行的空集成线。
2. **同步到 `0f0d817`。** 确认同步范围和提交关系；保持四个 CI job。
3. **逐个审查 21 个分叉文件。** 每个文件记录 main 侧、#52 侧、采用方案、兼容影响和相应测试；完成后复核其余独有 PORT 文件未被误删。
4. **按依赖分切片验收 M2 PORT 成果。** 依次处理注册表、事件与交付、session、collaboration、Runtime 任务管道、App 接入、文档与安装流程。
5. **有限对账 Foundation。** 仅审查与本次 M2 目标直接相关的共享文件和所需依赖；不把 Foundation 整体并入集成载体。
6. **发布前验证与记录。** 执行并记录四个 CI job 及切片相关测试；列明未完成项、风险、回滚方式和需人工批准的动作。

## 明确禁止事项

- **不整体合并 Foundation。** Foundation 的 ahead/behind 与重叠文件数据只用于对账，不构成整体并入授权。
- **不修改已发布 migration。** 已发布 migration 保持不可变；需要调整时新增 migration，并先核对既有升级路径。
- **生产迁移须群主确认。** 任何生产环境 migration、写入或切换操作，必须取得群主明确确认后执行；未确认不得操作。
- **Mac 离线不动生产库。** Mac 离线期间不得连接、修改或迁移生产数据库；本机验证仅限可控的本地/测试数据。
- 不因 PR 标题相似、文件主题相同或分支提交数多而宣告实现已被替代。
- 不以批量覆盖方式解决 21 个分叉文件；不得在无记录、无测试的情况下丢弃任一侧实现。
- 不把 CI job 删除、跳过或降级作为集成冲突的默认解决方案。
