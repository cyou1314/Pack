# 第二阶段验收台账（GitHub 云端 CI）

本台账只记录 **GitHub Actions 云端结果**。它**不代表**双 Mac 真机验收、真实 Google/AI 账号、真实共享 Hub、付费调用、部署或正式发布。

## 分类定义

| 分类 | 含义 |
|---|---|
| 实跑通过 | 该 head 的四组作业全部 `success`，且作业确实执行了步骤 |
| 代码失败 | 至少一组作业以非零退出码结束 |
| 任务取消 | 作业被取消（常见于 macOS arm64 排队），**不算通过也不算失败** |
| 未运行 | 该 head 没有任何 check run |
| 范围跳过 | 作业因变更范围被 `skipped`，既不是通过也不是失败；只有 #198 的 `CI scope` 合入后才会出现 |

作业级结论由 GitHub API 核对。PR 描述里的测试计数（如“279 条 Swift 记录零失败”）除非注明“已复核日志”，否则只作为**声明**记录，不作为已核实结论。

## 一、已核实的历史验收条目

| 对象 | head SHA | run | Hub | Runtime | macOS | Chromium | 分类 |
|---|---|---|---|---|---|---|---|
| #142 | `349be8ca2e40a6b08064c8cf24d47aea0a908e95` | [49540504839](https://github.com/cyou1314/Pack/actions/runs/49540504839) attempt 2 | success | success | success | success | 实跑通过 |
| #143 | `2a73c9a93784902b8a10863e65fff0a59adc0141` | [49548859182](https://github.com/cyou1314/Pack/actions/runs/49548859182) attempt 2 | success | success | **failure** | success | 代码失败 |
| #147 | `7179a1fa12ad05214915832dc0bfcb043482fbab` | [49704575344](https://github.com/cyou1314/Pack/actions/runs/49704575344) | success | success | success | success | 实跑通过 |
| #149 | `3df78694315994642cc74fafaecc1031f11a5e9c` | [49704650626](https://github.com/cyou1314/Pack/actions/runs/49704650626) | success | success | success | success | 实跑通过 |
| #159 | `a7ddb2b7cb63940fdfc1e7d9a28bab168275e27b` | [49707336125](https://github.com/cyou1314/Pack/actions/runs/49707336125) | success | success | success | success | 实跑通过 |
| #154 综合候选 | `37c43ad35bb915d577d2a20939654340b5debf1d` | [49768829367](https://github.com/cyou1314/Pack/actions/runs/49768829367) | success | success | success | success | 实跑通过 |

要点：

- #143 的失败是**代码失败**，不是取消：macOS 组在 `Swift unit tests` 步骤退出码 1，原因是 fixture 的 `provision.json` 在 15 秒内不可用，6 个 Swift 测试在任何 TLS 结果之前失败。该细节来自当时的作业日志；日志现已过期（公开端点返回 404），**未复核**，可核实的只有“macOS 组以失败结束、退出码 1”。
- “Swift 只读诊断连接隔离回环 HTTPS”这一能力由 **#147 的 `7179a1f`** 完成并验收，不是 #143。
- #143 的 head 提交本身已被综合候选 `37c43ad` 包含（其上叠了 #147 的修复），因此**不要**因为候选里存在该提交就认为 #143 可单独合并。
- 2026-12-22 已在 #143 页面留下验收说明评论（账号 `cyou1314`），写明其 head 为代码失败、修复与验收在 #147，并声明云端 CI 不代表双 Mac 真机验收。

## 二、base 为综合候选分支的草稿（未并入 `37c43ad`）

| PR | head SHA | run（attempt） | Hub | Runtime | macOS | Chromium | 分类 |
|---|---|---|---|---|---|---|---|
| #164 | `0fa3dd1` | [49714797930](https://github.com/cyou1314/Pack/actions/runs/49714797930)（1） | success | success | success | success | 实跑通过；但 merge-base 为 `e1f8feeb`，落后候选 tip 67 个提交，需 rebase/merge 后证据才有当前意义 |
| #193 | `44993a3` | [49836238488](https://github.com/cyou1314/Pack/actions/runs/49836238488)（1） | success | success | success | success | 实跑通过 |
| #190 | `8751283` | [49835877739](https://github.com/cyou1314/Pack/actions/runs/49835877739)（2；attempt 3 已重跑） | success | success | success | **cancelled** | 任务取消：attempt 3 重跑后 Chromium 仍排队 18 分钟未获 runner 被取消 |
| #191 | `b2cab34` | [49836246944](https://github.com/cyou1314/Pack/actions/runs/49836246944)（2；attempt 3 已重跑） | success | success | success | **cancelled** | 任务取消（同上） |
| #194 | `9ec3d1d` | [49848031497](https://github.com/cyou1314/Pack/actions/runs/49848031497)（1；attempt 2 已重跑） | success | success | success | **cancelled** | 任务取消（同上） |
| #195 | `4bb2f70` | [49846438707](https://github.com/cyou1314/Pack/actions/runs/49846438707)（3） | success | success | success | success | 实跑通过（attempt 3 四组全绿） |
| #196 | `6e74c49` | 无 | — | — | — | — | 未运行 |

要点：

- #190 的 attempt 1 里 macOS 与 Chromium 都被取消（未获 runner），表中记录的是 attempt 2。
- 这些被取消的 Chromium 作业都是「排队约 18–20 分钟未获 runner → GitHub 取消」，`runner_name` 为空、`steps` 为 0；**run 级结论显示为 failure 而不是 cancelled**。
- 2026-12-22 08:02 UTC 由账号 `cyou1314` 逐作业重跑了 #190 / #191 / #194 / #195 的 Chromium 作业：只有 #195 通过，其余三个再次被取消。逐作业重跑会把整条运行的 attempt 加一。

## 三、拓扑体检

完整 122 行见 `docs/phase2-pr-topology.md`。汇总：

- 快照口径：取数于提交 `3084d0e`（约 07:53 UTC）之前，不含 #197 与 #198；线上开放 PR 现为 124 个、草稿 120 个，直接基于候选分支的为 9 个。

- 开放 PR 122 个，其中草稿 118 个。
- 54 个 PR 的 head 已在候选 `37c43ad` 中，内容已包含但 PR 仍开着。
- 68 个未包含；其中只有 7 个直接基于候选分支。
- 从未运行任何检查：23 个（#115、#116、#118–#122、#124–#128、#130–#133、#135–#138、#175、#180、#196）。
- 含代码失败：#73（`b455b75`）、#143（`2a73c9a`）。
- 含任务取消：#108、#109、#112、#190、#191、#194、#195。

## 四、仍未验证（不得当作已通过）

- Google 钥匙串持久登录、真实双 Mac 恢复
- 真实 AI 账号额度、真实付费防重
- 真实连接器、正式签名与公证、升级与卸载
- 一键安装（#186 未纳入当前候选）
- 真实共享 Hub（当前所有诊断都指向隔离回环 fixture）
- 仓库分支保护与必需检查配置（令牌没有 Administration 读权限，未核实；#198 合入后 docs-only 推送会跳过 macOS 与 Chromium 两组，是否影响必需检查需在 Settings → Branches 核对）
- `ci-cancelled-retry.yml` 的自动触发与 `workflow_dispatch`（两者都只认默认分支上的 workflow 文件，需进入 `main` 才能生效）
- #199 的 Swift 编译与测试：已在云端 macOS 作业实跑通过（run 51015365473 attempt 3）；这**不代表**双 Mac 真机验收，也不代表回环 fixture 在真机上的端到端表现
- 真实 Muse4AI 服务端对重复 `Idempotency-Key` 的去重与计费语义（#200 的“只计费一次”是测试内的模型，不是真实服务端）
- `runtime/muse4ai-bridge/tests/mock.mjs` 的其余三个场景（chat / approval / image）仍不在 CI 中；只有 recovery 场景由 `recovery.test.mjs` 驱动

## 五、维护规则

1. 任何“已验收”结论必须写明 **head SHA + run 链接 + 四组作业结论**。
2. 取消的作业只能记为“任务取消”，重跑并通过后才能改记为“实跑通过”。
3. 代码失败不得用重跑掩盖；必须先修再跑。
4. 本台账只增改条目，不删除历史条目；被取代的条目标注“已被 #N 取代”。

## 六、本阶段自身的运行（2026-12-22）

| 对象 | head SHA | run（attempt） | CI scope | Hub | Runtime | macOS | Chromium | 分类 |
|---|---|---|---|---|---|---|---|---|
| #197 文档 | `3084d0e` | [51005321493](https://github.com/cyou1314/Pack/actions/runs/51005321493)（1） | — | success | success | success | **cancelled** | 任务取消：Chromium 排队 20 分钟未获 runner |
| #198 CI | `6498509` | [51005987881](https://github.com/cyou1314/Pack/actions/runs/51005987881)（1） | success | success | success | success | success | 实跑通过（5 个作业） |
| #197 文档 | `a702501` | [51011903228](https://github.com/cyou1314/Pack/actions/runs/51011903228)（1） | — | success | success | **cancelled** | **cancelled** | 任务取消：macOS 排队约 19.5 分钟、Chromium 排队 15 分钟，均未获 runner |
| #198 CI | `0a5d251` | [51011715144](https://github.com/cyou1314/Pack/actions/runs/51011715144)（3） | success | success | success | success | success（attempt 3） | 实跑通过：五个作业全绿。Chromium 的 attempt 1 与 attempt 2 排队中未获 runner 被取消（任务取消，不是代码失败），attempt 3 拿到 runner |
| #199 签名 | `96ad9c9` | [51015365473](https://github.com/cyou1314/Pack/actions/runs/51015365473)（3） | — | success | success | success（attempt 3） | success | 实跑通过：四组全绿。macOS 作业 attempt 1、2 排队被取消，attempt 3 拿到 runner（09:51:00–09:58:13 UTC） |
| #200 幂等键 | `c472611` | [51015949224](https://github.com/cyou1314/Pack/actions/runs/51015949224)（2） | — | success | success | **cancelled**（未重跑：本 PR 不改 Swift） | success（attempt 2） | 任务取消：macOS 未获 runner；Node 测试（含新增的响应丢失用例）已在 Chromium 作业通过 |

#197 是纯文档 PR，它的 Chromium 作业本不该排队：这正是 #198 的 `CI scope` 要解决的问题。

排队取消的根因（2026-12-22 实测）：`macOS App / build` 与 `Browser / Chromium isolation` 两个作业都是 `runs-on: macos-latest`。Chromium 作业带 `timeout-minutes: 15`，排队满 15 分钟即被取消；App 作业没有 timeout，排队 15–19.5 分钟被取消。两者被取消时 `runner_name` 为空、`steps` 为 0，即从未拿到 runner。ubuntu 的 Hub / Runtime / CI scope 作业不受影响。

处理办法（已验证有效）：被取消的 macOS 作业立即逐作业重跑。#199 的 macOS 作业在 attempt 3 拿到 runner 并通过；#200 的 Chromium 作业在 attempt 2 通过。等待期间不向其它分支推送，避免自己的运行互相抢 runner。

## 七、减法（2026-12-22）

- 关闭 53 个 head 已在候选 `37c43ad` 中的草稿 PR，逐个复核后留评论关闭；#154 是候选 PR 本身，保留。线上开放 PR 由 126 个降为 73 个（见 `docs/phase2-pr-topology.md` 文末）。
- 草稿 PR #201（分支 `codex/pack-subtraction-20261222`，head `bf031a0`）：删 `runtime/contract-acceptance.mjs` 与 `runtime/contracts-test/`（零引用、需真实 Hub 令牌），以及 24 个不被任何回归链引用的 `tests/hub-stagingNN` 目录（150 个文件，约 11.9 万行）；CI 实际使用的 18 个套件目录原样保留。
- #201 云端 run [51029974382](https://github.com/cyou1314/Pack/actions/runs/51029974382)：`Hub / regression` **success**（默认回归链 16 个套件）、`Runtime / tests` **success**；`macOS App / build` 与 `Browser / Chromium isolation` 为**任务取消**（排队 15.5 分钟未获 runner，未重跑：本 PR 不改 Swift，Chromium 作业只跑 browser-driver 的 smoke）。
- 隔离环境验证：`PY=python3 ./run-all-suites.sh` 在本分支与未删除的候选树上逐套件结果完全相同（14 PASS / 28 FAIL，需要起服务的套件在隔离环境起不来），因此失败与删除无关。
- 独立审查（只读）：无阻断项；1 条应修（`SPEC.md` 丢了报告文件名 `REVIEW-DESKTOP-LOCK.md`）与 3 条提示已处理，未改 1 条（`.gitignore` 的 `mig53_*` 忽略规则保留，用于旧机器遗留目录）。head `ec6e81c` 云端 run [51033864654](https://github.com/cyou1314/Pack/actions/runs/51033864654)：`Hub / regression` **success**、`Runtime / tests` **success**、`Browser / Chromium isolation` **success**；`macOS App / build` 为任务取消（10:26:46–10:42:14 UTC 排队未获 runner，从未开始；本 PR 不改 Swift，未重跑），因此该 run 的运行级结论是 failure，三个实跑作业全部 success。
- 本节不改变任何验收结论：#142 / #143 / #147 / #149 / #159 的历史条目仍然有效，其 PR 只是被关闭，分支与运行记录都保留。

## 八、开放 PR 去留体检（2026-12-22）

- 只读体检 74 个开放 PR（`docs/phase2-pr-triage.md`），按五档依据给建议：关闭 51、保留 13、待定 10。
- 经确认后关闭 51 个。逐个先复核仍是 open 且 head 未变，再留说明评论后关闭；分支全部保留。开放 PR 由 74 降到 23。
- 保留：#154（候选本身）、#197–#201（本轮）、#164 #190 #191 #193 #194 #195 #196（候选上的后续草稿）。
- 待定 10 个需要产品判断：#103 #128（候选确实缺内容）、#72 #73（基线是 main）、#48 #51 #75 #88 #180 #192（基线是候选外的中间分支）。
- 与当天早些时候的减法合计：共关闭 104 个草稿 PR，开放 PR 由 126 降到 23。

## 九、集成线：把候选外的内容合入候选（2026-12-22，全部草稿 PR，不合并）

用户要求 10 条待定内容全部进入候选。做法：stacked 草稿 PR，每个以“候选 + 前一个”为基线，只推分支，不合并、不部署。

| PR | 来源 | 分支 | head | run | Hub | Runtime | macOS | Chromium |
|---|---|---|---|---|---|---|---|---|
| #202 | #128 设备钉住 | `codex/pack-next-device-pinned-20261222` | `b530ada` | [51054537379](https://github.com/cyou1314/Pack/actions/runs/51054537379) | success | success | success | 排队中 |
| #203 | #103 豆包 CLI 演练 | `codex/pack-next-doubao-cli-rehearsal-20261222` | `f055de9` | [51055275313](https://github.com/cyou1314/Pack/actions/runs/51055275313) | 进行中 | success | 排队中 | success |
| #204 | #180 Freefall 2B 评审 | `codex/pack-next-freefall-2b-review-20261222` | `5436e0d` | [51055363821](https://github.com/cyou1314/Pack/actions/runs/51055363821) | success | success | 排队中 | 排队中 |
| #205 | #192 Freefall 安装联锁 | `codex/pack-next-freefall-installer-interlock-20261222` | `eef3c19` | [51055419019](https://github.com/cyou1314/Pack/actions/runs/51055419019) | success | success | 进行中 | 排队中 |

本地验证：#103 分支隔离回归链 `PY=/home/user/pack-work/venv/bin/python ./run-all-suites.sh` 全绿（`REGRESSION: ALL GREEN`，exit=0）；Node 测试 39 项（#128 段）与 44 项（#103 段，含新增 5 项 doubao-task）全过。#192 全是 Swift 与文档，Linux 无法编译，只能等云端 macOS 作业。

隔离环境回归链此前 28 个失败的根因：系统 Python 的 fastmcp 是 2.14.7，`get_http_headers` 没有 `include` 参数，`hub/hub.py` 的 `authenticate()` 抛异常被吞掉，所有 hub HTTP 用例报 `unauthorized`；CI 固定 `fastmcp==4.1.8`。已建 `/home/user/pack-work/venv`（fastmcp 4.1.8），之后回归一律用它。

## 十、其余 6 条待定内容的缺口核实（2026-12-22）

#128 / #103 / #180 / #192 确实是候选没有的新内容（已做成 #202–#205）。其余 6 条里，4 条在候选中已有后继实现，2 条是真缺。

| 来源 | 候选里的现状 | 判定 |
|---|---|---|
| #72 | 候选的 `hub/collaboration_task_adapter.py` 已有绑定执行器的步骤控制（`bind_local_execution` / `claim_bound_step` / `recover_unstarted_claim` / `start_bound_step` / `finish_bound_step` / `pair_executor` / `execute_signed_command`），比 #72 的 `claim_linked_step` / `finish_linked_step` 更完整；#72 独有的是 `enable_run` 与 `collaboration_run_enable` / `collaboration_step_claim` / `collaboration_step_finish` 三个显式工具，候选把 `execution_enabled` 硬编码为 `False`，App 与 runtime 都不调用显式工具 | 已被后继实现覆盖；只缺“负责人手动开启执行”开关 |
| #73 | 候选已有 `AgentExecutionJournal.swift` 与 14 个测试，含“完成结果不重复派发”“中断结果可查看但不可重放”“结果缺失不得解释为可重试” | 已覆盖 |
| #75 | 候选已有 `AgentLocalDispatcher` / `AgentExecutorAuthenticator` / `AgentCredentialVault` / `AgentLongTaskProcessTests` / `WorkspaceDispatchEscrow` / `SingleWindowReadScope`；#75 另有 39 个候选没有的文件（如 `app/desktop-test-helper/` 只读桌面测试助手） | 大部分已覆盖；独立能力待挑 |
| #88 | 候选已有扩展中心（`AgentExtensionDefinition` / `Lab` / `Preparation` / `SubmissionStore` / `ReleaseReview` / `DemoPlan` 与 12 个测试文件）、`AgentMCPPublicAddress` / `AgentMCPResourceClient` / `AgentGitHubReview`；#88 另有 190 个候选没有的文件（账号管理、协作专用 Hub、原生浏览器开发包等） | 大部分已覆盖；独立能力待挑 |
| #48 / #51 | 候选的 hub 里没有 inbox / outbox / 会话投影模块 | 真缺（M2：Hub 事件投影、收件箱/发件箱、会话绑定） |

注意：#48 / #51 / #88 / #75 的“候选没有的文件”多数是旧版 App 架构（`AppState+*.swift` 拆分、`Networking/HubTransport.swift`、`Components.swift` 等），候选已重构为另一套结构；原样合并等于把 App 改回旧架构。

## 十一、执行开启开关与显式步骤工具（2026-12-22）

- 用户决定：其余 6 条按“只补真缺的”处理；#72 独有的“负责人手动开启执行”开关**加回**。
- #73 判定为已被候选覆盖：候选的 `AgentExecutionJournal.swift` 与 14 个测试已含“完成结果不重复派发”“中断结果可查看但不可重放”“结果缺失不得解释为可重试”。
- 草稿 PR #206（分支 `codex/pack-next-collab-enable-20261222`，基线为 #205 的分支）：新增 `execution_enabled` 列与迁移、`enable_run()`、`claim_explicit_step()` / `finish_explicit_step()`、适配器 `claim_linked_step()` / `finish_linked_step()`、三个 MCP 工具 `collaboration_run_enable` / `collaboration_step_claim` / `collaboration_step_finish`；默认关闭，绑定执行器路径不受影响且拒绝显式领取。
- 独立只读审查：**无阻断**，六条不变量全部成立。按建议加固后推送 head `4179940`（触发器改为按需重建、绑定拒绝下沉到 store、两个工具自带 readonly 检查、补 `calls_used` 重放断言；建议里唯一未落实的一条是 `tests/hub-staging15/test_skills.py` import 缺文件，属 base 既有问题）。
- 隔离环境验证：`hub/test_collaboration_tools.py` PASS（含新增用例与旧库迁移）、`hub/test_collaboration_task_adapter.py` 7 项 OK、`hub/test_room_team_tools.py` PASS、`hub/test_resolve_mention.py` 15 项全过；完整回归链 `PY=/home/user/pack-work/venv/bin/python ./run-all-suites.sh` **ALL GREEN**（exit=0），加固提交 `4179940` 之后重跑一次仍 **ALL GREEN**（exit=0）。
- 云端 CI（head `4179940`，运行 [51065615044](https://github.com/cyou1314/Pack/actions/runs/51065615044)）：Hub success、Runtime success、Chromium success、macOS App 任务取消（本 PR 不改 Swift）。
- 候选能力缺口清单见 `docs/phase2-capability-gaps.md`。

## 十二、集成线云端 CI 结论（2026-12-22）

| PR | head | Hub | Runtime | macOS App | Chromium | 说明 |
|---|---|---|---|---|---|---|
| #202（#128） | `b530ada` | success | success | success | 任务取消 | Chromium 排队未获 runner；该作业只跑 browser-driver smoke，#203 的同一作业已 success |
| #203（#103） | `f055de9` | success | success | 任务取消 | success | macOS 排队未获 runner |
| #204（#180） | `5436e0d` | success | success | 任务取消 | 任务取消 | 两个 macOS 作业均排队未获 runner |
| #205（#192） | `eef3c19` | success | success | success | 任务取消 | 栈式分支：#205 的 macOS 成功即覆盖 #128/#103/#180/#192 的全部 Swift |
| #206（#72 开关） | `4179940` | success | success | 任务取消 | success | 加固提交后的 head；本 PR 不改 Swift，macOS 排队未获 runner，栈内 Swift 由 #205 的 macOS success 覆盖 |
| #207（#75 计算机使用） | `233304c` | success | success | **failure（代码）** | success | macOS 失败与本 PR 的移植无关：跨版本迁移彩排断言，见十三节 |
| #207（#75 计算机使用） | `5d5c9b1` | 任务取消 | success | **failure（代码）** | 任务取消 | 同一根因；新 head 推送后 Hub / Chromium 取消 |
| #207（#75 计算机使用） | `7987a7d` | 待运行 | 待运行 | 待运行 | 待运行 | 含迁移彩排断言修复 |
| #208（#75 App 端） | `1ecdc0c` | success | success | **failure（代码）** | 任务取消 | macOS 在 `swift test` 编译阶段失败：六个日志读取包装漏 `await`，已在 `dd19095` 修复 |
| #208（#75 App 端） | `dd19095` | success | success | 任务取消 | 任务取消 | macOS 重跑排队时因分支变基被取消 |
| #208（#75 App 端） | `c865b0f` | 待运行 | 待运行 | 待运行 | 待运行 | 变基到 #207 的 `7987a7d` |

## 十三、计算机使用与 App 端移植（2026-12-22）

- 草稿 PR #207（分支 `codex/pack-next-computer-use-20261222`，基线 #206 分支的 `4179940`，head `233304c`）：把 #75 里候选没有的「计算机使用」运行时与带围栏桌面锁补进集成线。
  - `runtime/computer-use/*`（11 个文件）+ 8 个 Node 测试文件（58 个用例）。
  - `runtime/process-supervisor.mjs` 新增可选 `requireProcessGroupExit`（默认 false，既有调用方零变化）+ 1 个用例——这是 computer-use 生命周期用例「子进程熬过 leader 退出保持 recovery_required」的前置条件。
  - hub：`desktop_lock` 增加 `generation` / `fenced` 列与迁移；新增 `_desktop_clear` 与只读的 `_desktop_verified_snapshot`；`desktop_acquire(fenced=)` 在一个 `BEGIN IMMEDIATE` 事务里校验成员 token 新鲜度与任务租约；`desktop_release(generation=)` 对围栏锁强制代次；`desktop_status` 带参数返回只读验证快照。
  - 新增 `hub/test_desktop_lock.py`（48 项检查：老客户端、围栏、验证快照只读与成员排除、租约过期、六条自动放锁出口、并发抢锁、旧表迁移）并与 `hub/test_desktop_runtime_transport.py` 一起接入 Hub 作业。
  - 隔离环境：Node 65 项全过；两个 hub 测试 PASS；完整回归链 **ALL GREEN**（exit=0）。
  - 独立审查：无阻断；4 条可选建议已采纳 1 条（补 `orphan_on_claim` / `team_receipt_unknown` / `max_attempts` 三条放锁原因断言，`5d5c9b1`，共 54 项检查），其余 3 条判定为保持与 #75 一致或收益不足。
  - **macOS 失败根因**：`app/test-mac-trial-migration.py` 的 `verify_same_work` 把旧版 Hub 建的运行快照与新版 `collaboration_run_get` 读回的快照做整体相等断言；#206 给快照新增了 `execution_enabled`（`bool`，旧表迁移默认 0），两者因此不等。Swift 单元测试步骤通过，失败与本 PR 的运行时移植无关。修复提交 `7987a7d`：旧版返回的每个字段仍必须完全一致（缺字段或改值照样失败），新增字段必须恰好是 `{"execution_enabled": False}`。该测试只在 macOS 作业运行（`.github/workflows/ci.yml`），Linux 回归链不含它。
- 草稿 PR #208（分支 `codex/pack-next-desktop-app-20261222`，基线 #207 分支，head `c865b0f`）：#75 的 App 端——PackCore 夹具模型与交接解析器（含两个 XCTest）、注册表 `capabilitiesByMode` 与 `AgentComputerUseDeclaration`、PackApp 执行历史视图与 DEBUG 夹具视图、`AgentManagementView` 接线（`unresolvedExecutions`、历史入口、结果未知恢复提示）、`app/desktop-test-helper` 整包、`app/prepare-desktop-smoke.sh`、`hub/test_desktop_swift_app.py`；macOS 作业新增 Node 22、夹具 Node 路径、已认证 App 集成、助手包测试与无权限冒烟包准备。Swift 无法在 Linux 云主机编译，只能由云端 macOS 作业验证。
  - 首次云端 macOS（`1ecdc0c`）在 `swift test` 编译阶段失败：`AgentManagementView.swift` 六个日志读取包装漏 `await`（`AgentExecutionJournal` 是 actor）；`dd19095` 修复。
  - 变基到 #207 的 `7987a7d`（head `c865b0f`）：相对 `dd19095` 的树差异只有 `app/test-mac-trial-migration.py`、`hub/test_desktop_lock.py`、`regression-summary.txt`。

## 十四、减法（#201）覆盖审计（2026-12-22）

结论：**没有丢失已执行或仍适用的覆盖**，#201 可以按原样保留。

- 被删的 24 个套件（20 22 25 26 27 28 29 30 31 32 33 34 35 36 37 47 48 49 50 51 52 53 54 55）既不被回归运行器调用（`run-all-suites.sh` 只点名 staging21 的 `--full` 与 staging24），也不被 CI 调用（`.github/workflows/ci.yml` 只点名 hub-staging56）。
- 这些套件各自带一份旧 `hub.py` 快照；运行器的 `prepare_stage <n> 1` 会把候选当前的 `hub.py` 与四个模块覆盖到副本上，所以它们若被重新启用，测的是当前实现。
- 仍存在于候选 hub 的行为都有活跃测试覆盖：`task_audit`（12 个活跃测试文件）、`approval`（28）、`urgent`（11）、`quota`（24）、`login_state`（3）、`question_state`（5）、`skill_assign`（21）、`avatar`（19）。
- 候选 hub 已无实现的两项（`member_admin`、`task_fields`，各 0 命中）对应的旧测试无法对当前实现运行，属过时。
- 唯一被改动的活跃测试文件 `hub/test_resolve_mention.py` 只改了文档字符串，没有删断言；`tests/README.md` 记录了被删目录清单与 git 历史取回方式。
- 被删的 `tests/hub-staging25/test_desktop_lock.py` 已被 #207 的 `hub/test_desktop_lock.py`（54 项检查，针对当前 hub）取代。
