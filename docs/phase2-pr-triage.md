# 开放 PR 去留表（只读体检，2026-12-22）

体检时共 74 个开放 PR（候选 `37c43ad`，main `fd87ef5`）。经确认后已关闭「关闭」一栏的 51 个，逐个先复核仍是 open 且 head 未变，再留一条说明评论后关闭；分支全部保留，随时可重开。现在开放 23 个：保留 13 个，待定 10 个。

## 汇总

| 建议 | 数量 |
|---|---|
| 关闭 | 51 |
| 保留 | 13 |
| 需你定 | 10 |

判断依据分五档，强度从高到低：① 提交补丁等价（`git cherry`）；② head 是另一个开放 PR head 的祖先；③ PR 新增的标识符与测试名全部已在候选里；④ 所改文件与候选逐字节一致；⑤ 候选里已有同名机制（符号命中，未能逐字证明）。

## 关闭（51 个，已执行）

| # | 标题 | base | head 分支 | head | 更新 | 草稿 | CI | 依据 |
|---|---|---|---|---|---|---|---|---|
| #6 | feat: establish Pack v2 agent core and Codex adapter | `main` | `codex/pack-v2-foundation-20261121` | `7d839d9` | 2026-11-24 | 是 | 全绿 | 被 #47 的 head 包含 |
| #43 | M2: add durable Outbox delivery worker | `codex/pack-v2-foundation-20261121` | `codex/pack-m2-outbox-delivery-worker-20261124` | `330a581` | 2026-11-24 | 否 | 全绿 | 被 #47 的 head 包含 |
| #44 | Docs: specify Hub Inbox consumer leases and ACK | `codex/pack-m2-outbox-delivery-worker-20261124` | `codex/pack-m2-inbox-consumer-design-20261124` | `04615c9` | 2026-11-24 | 否 | 全绿 | 被 #47 的 head 包含 |
| #45 | M2: implement durable Hub Inbox consumer leases and ACK | `codex/pack-m2-inbox-consumer-design-20261124` | `codex/pack-m2-inbox-consumer-impl-20261124` | `10d75e0` | 2026-11-24 | 否 | 全绿 | 被 #47 的 head 包含 |
| #46 | Docs: design trusted Agent Session binding and atomic event projection | `codex/pack-m2-inbox-consumer-impl-20261124` | `codex/pack-m2-session-binding-design-20261124` | `60de6ac` | 2026-11-24 | 否 | 全绿 | 被 #47 的 head 包含 |
| #47 | M2a: add Hub-issued Agent Session binding foundation | `codex/pack-m2-session-binding-design-20261124` | `codex/pack-m2-session-binding-impl-20261124` | `ae45ef3` | 2026-11-25 | 是 | 全绿 | 被 #49 的 head 包含 |
| #49 | M2b: add transaction-scoped Hub Inbox ACK and release helpers | `codex/pack-m2-session-binding-impl-20261124` | `codex/pack-m2-atomic-consumer-ack-20261125` | `0ffb4a2` | 2026-11-25 | 是 | 全绿 | 被 #50 的 head 包含 |
| #50 | M2c: add Agent Session projection schema migration v7 | `codex/pack-m2-atomic-consumer-ack-20261125` | `codex/pack-m2-session-projection-schema-20261125` | `49e05b9` | 2026-11-25 | 是 | 全绿 | 被 #51 的 head 包含 |
| #52 | Pack v2: dual-mode Agents and opt-in collaboration execution foundations | `main` | `codex/group-collaboration-policy` | `9f59461` | 2026-11-30 | 是 | 全绿 | 被 #88 的 head 包含 |
| #74 | feat: persist API Agent executions and recover unknown outcomes | `main` | `feat/local-execution-orchestration` | `5eb677f` | 2026-12-02 | 是 | 全绿 | 被 #75 的 head 包含 |
| #76 | integration: adopt PR #52 onto main 0f0d817 (WP1 merge, Astra-supervised) | `main` | `integration/pack52-adopt-20261202` | `ddad5cd` | 2026-12-03 | 是 | 全绿 | 被 #88 的 head 包含 |
| #79 | 验证单 Provider 协作闭环、恢复与发布去重 | `integration/pack52-adopt-20261202` | `codex/collaboration-candidate-e2e` | `2d48dec` | 2026-12-03 | 是 | 全绿 | 被 #88 的 head 包含 |
| #80 | 贯通协作任务卡入口、恢复与结果交付 | `codex/collaboration-candidate-e2e` | `codex/collaboration-task-flow` | `c100907` | 2026-12-04 | 是 | 全绿 | 被 #88 的 head 包含 |
| #81 | 加入版本化工作流、运行前检查和模型费用核对 | `codex/collaboration-task-flow` | `codex/collaboration-workflow` | `b2b72ab` | 2026-12-04 | 是 | 全绿 | 被 #88 的 head 包含 |
| #82 | 将 Hub 技能接入协作审批和实际执行 | `codex/collaboration-workflow` | `codex/collaboration-skills` | `286412f` | 2026-12-04 | 是 | 全绿 | 被 #88 的 head 包含 |
| #83 | 加入 Pack 扩展中心和可回退的房间版本 | `codex/collaboration-skills` | `codex/extension-center` | `f1d1f5c` | 2026-12-04 | 是 | 全绿 | 被 #88 的 head 包含 |
| #84 | Pack 扩展中心支持自定义表单和交付栏目 | `codex/extension-center` | `codex/extension-forms` | `7314f98` | 2026-12-04 | 是 | 全绿 | 被 #88 的 head 包含 |
| #85 | 补齐扩展表单恢复与 macOS 候选包验证 | `codex/extension-forms` | `codex/mac-candidate-readiness` | `427930f` | 2026-12-07 | 是 | 全绿 | 被 #88 的 head 包含 |
| #86 | 在安装前校验 Pack App 与 Engine 载荷 | `codex/mac-candidate-readiness` | `codex/installer-payload-preflight` | `f720f90` | 2026-12-07 | 是 | 全绿 | 被 #88 的 head 包含 |
| #87 | 让 Pack 扩展读取 GitHub PR 并带证据交付 | `codex/installer-payload-preflight` | `codex/github-review-extension` | `e2a0e14` | 2026-12-07 | 是 | 全绿 | 被 #88 的 head 包含 |
| #105 | Pack: prove long-task recovery across abrupt process termination without live calls | `codex/pack-two-workspace-acceptance-20261214` | `codex/pack-long-task-restart-20261214` | `25a1223` | 2026-12-14 | 是 | 全绿 | 提交补丁等价于候选 |
| #106 | Pack: keep DMG and local Hub program files aligned with room-team startup | `codex/pack-multi-agent-rooms-20261210` | `codex/pack-hub-manifest-parity-20261214` | `dfaa757` | 2026-12-14 | 是 | 全绿 | 提交补丁等价于候选 |
| #108 | Pack: verify offline receipt repair after a real queue checkpoint write failure | `codex/pack-integrated-trial-20261214` | `codex/pack-queue-checkpoint-write-recovery-20261214` | `ba07cf2` | 2026-12-14 | 是 | 含取消 | 候选里已有同名机制（符号命中），未能逐字证明等价 |
| #109 | Hub: hide chat attachments after soft delete, preserve other live references | `codex/pack-integrated-trial-20261214` | `codex/pack-hub-chat-attachment-lifecycle-20261214` | `b77b9e1` | 2026-12-14 | 是 | 含取消 | 新增的 4 个标识符（含 0 个测试名）全部已在候选里 |
| #110 | PackCore: prototype local character continuity with explicit, scoped look revisions | `codex/pack-integrated-trial-20261214` | `codex/pack-character-continuity-prototype-20261214` | `edd3289` | 2026-12-14 | 是 | 全绿 | 新增的 4 个标识符（含 4 个测试名）全部已在候选里 |
| #111 | Pack: verify downloaded trial ZIPs against a pinned Actions run before launch | `codex/pack-integrated-trial-20261214` | `codex/pack-verify-downloaded-trial-20261214` | `e5fdf54` | 2026-12-14 | 是 | 全绿 | 新增的 14 个标识符（含 3 个测试名）全部已在候选里 |
| #112 | Pack: make long-task delivery and unresolved costs clear after reopen and export | `codex/pack-integrated-trial-20261214` | `codex/pack-long-task-delivery-20261214` | `9990d84` | 2026-12-14 | 是 | 含取消 | 新增的 3 个标识符（含 3 个测试名）全部已在候选里 |
| #115 | Pack: stop long-task retries when a reservation survives a missing or stale dispatch record | `codex/pack-character-chat-20261215` | `reliability/pack-long-task-orphan-hold-20261215` | `4223249` | 2026-12-15 | 是 | 未运行 | 候选里已有同名机制（符号命中），未能逐字证明等价 |
| #116 | Unify Pack manual and history recovery safety | `codex/pack-character-chat-20261215` | `pack-review/workspace-restore-phase1-20261215` | `198f04d` | 2026-12-15 | 是 | 未运行 | 候选里已有同名机制（符号命中），未能逐字证明等价 |
| #118 | Pack: define Stage 2 two-device acceptance and integration gates | `codex/pack-stage1-unified-20261215` | `stage2/workspace-two-device-acceptance` | `84cb863` | 2026-12-15 | 是 | 未运行 | 所改文件与候选逐字节一致 |
| #119 | Prototype resumable large published media archive | `codex/pack-stage1-unified-20261215` | `pack-review/workspace-large-media-v3-20261215` | `383a4fe` | 2026-12-15 | 是 | 未运行 | 新增的 3 个标识符（含 3 个测试名）全部已在候选里 |
| #120 | Pack: distinguish registered devices, recent heartbeats and paused sync | `codex/pack-stage1-unified-20261215` | `reliability/pack-stage2-device-directory-20261215` | `eae54dd` | 2026-12-15 | 是 | 未运行 | 新增的 6 个标识符（含 6 个测试名）全部已在候选里 |
| #121 | Pack: preview history retention and estimated journal headroom without deleting data | `codex/pack-stage1-unified-20261215` | `pack-review/workspace-retention-preview-20261215` | `c4d415d` | 2026-12-15 | 是 | 未运行 | 新增的 6 个标识符（含 6 个测试名）全部已在候选里 |
| #122 | Pack: renew an explicitly remembered Google login without reviving stale sessions | `codex/pack-stage1-unified-20261215` | `workspace/pack-google-local-renewal-20261215` | `831b680` | 2026-12-15 | 是 | 未运行 | 新增的 5 个标识符（含 5 个测试名）全部已在候选里 |
| #124 | Pack: require fresh scoped authorization before applying cloud recovery | `codex/pack-stage2-foundation-20261215` | `workspace/pack-shared-restore-authorization-20261215` | `dec23ec` | 2026-12-15 | 是 | 未运行 | 候选里已有同名机制（符号命中），未能逐字证明等价 |
| #125 | Pack: correct first-run acceptance and rehearse fail-closed account-wide retention review | `codex/pack-stage2-foundation-20261215` | `pack-review/workspace-retention-audit-20261215` | `fb2fc39` | 2026-12-15 | 是 | 未运行 | 新增的 4 个标识符（含 4 个测试名）全部已在候选里 |
| #126 | Add opt-in reserved-ID media backup and verified recovery | `codex/pack-stage2-foundation-20261215` | `pack-review/workspace-media-backup-stage2-20261215` | `776ed1e` | 2026-12-15 | 是 | 未运行 | 新增的 2 个标识符（含 2 个测试名）全部已在候选里 |
| #127 | Pack: surface backup health and require explicit Mac handoff enrollment | `codex/pack-stage2-foundation-20261215` | `reliability/pack-history-health-20261215` | `49a04e8` | 2026-12-15 | 是 | 未运行 | 新增的 3 个标识符（含 3 个测试名）全部已在候选里 |
| #130 | Review backed-up media and save individually verified copies | `codex/pack-workspace-seams-20261215` | `pack-review/media-recovered-catalog-20261215` | `ef90515` | 2026-12-15 | 是 | 未运行 | 新增的 1 个标识符（含 1 个测试名）全部已在候选里 |
| #131 | Pack: opt in to signed sessions on the private trial Hub | `codex/pack-workspace-seams-20261215` | `reliability/pack-trial-hub-presence-20261215` | `8689133` | 2026-12-15 | 是 | 未运行 | 新增的 13 个标识符（含 2 个测试名）全部已在候选里 |
| #132 | Pack: freeze a trial room draft before archive and block stale sends | `codex/pack-workspace-seams-20261215` | `workspace/pack-trial-archive-draft-fence-20261215` | `6bcdd9f` | 2026-12-15 | 是 | 未运行 | 新增的 1 个标识符（含 1 个测试名）全部已在候选里 |
| #133 | Pack: rehearse reversible retention quarantine and explain media/sync recovery | `codex/pack-workspace-seams-20261215` | `pack-review/workspace-retention-quarantine-20261215` | `4511dee` | 2026-12-15 | 是 | 未运行 | 新增的 4 个标识符（含 4 个测试名）全部已在候选里 |
| #135 | Pack: distinguish local readiness from shared Hub and paid authorization | `codex/pack-stage2-closure-20261215` | `workspace/pack-local-trial-doctor-truth-20261215` | `ca66913` | 2026-12-15 | 是 | 未运行 | 所改文件与候选逐字节一致 |
| #136 | Bind media selection to its approval and check bytes before upload | `codex/pack-stage2-closure-20261215` | `pack-review/media-approval-byte-fence-20261215` | `225c5d3` | 2026-12-15 | 是 | 未运行 | 新增的 1 个标识符（含 1 个测试名）全部已在候选里 |
| #137 | Expose trial-only Hub limits; check two-installation trust offline without enabling shared mode | `codex/pack-stage2-closure-20261215` | `reliability/pack-shared-hub-preflight-20261215` | `5c02004` | 2026-12-15 | 是 | 未运行 | 新增的 5 个标识符（含 5 个测试名）全部已在候选里 |
| #138 | Pack: show why local media staging is protected and guide first-run checks | `codex/pack-stage2-closure-20261215` | `pack-review/workspace-staging-check-20261215` | `8c5a4a9` | 2026-12-15 | 是 | 未运行 | 新增的 4 个标识符（含 4 个测试名）全部已在候选里 |
| #171 | [Pack 验收] Freefall 官方兼容适配器 + 单张合成图 + MockTransport | `codex/pack-offline-screenshot-acceptance-assets-20261216` | `fixtures/freefall-mock-transport-20261216` | `08fde8b` | 2026-12-16 | 是 | 全绿 | 被 #175 的 head 包含 |
| #175 | [仅审] Freefall Linux 2B 本机推理方案，独立授权、断网、未执行 | `fixtures/freefall-mock-transport-20261216` | `fixtures/freefall-2b-offline-plan-20261216` | `9954783` | 2026-12-16 | 是 | 未运行 | 被 #180 的 head 包含 |
| #186 | Pack：准备官方 Freefall 一键安装，真机验收前禁用 | `codex/pack-freefall-manual-handoff-20261216` | `codex/pack-freefall-official-install-candidate-20261216` | `1580b4f` | 2026-12-16 | 是 | 全绿 | 被 #187 的 head 包含 |
| #187 | Freefall：实测投产隔离属性写入与无覆盖落位 | `codex/pack-freefall-official-install-candidate-20261216` | `codex/pack-freefall-native-quarantine-fixture-20261216` | `8e83787` | 2026-12-16 | 是 | 全绿 | 被 #189 的 head 包含 |
| #189 | Freefall：封闭原生安装范围及三项系统命令 | `codex/pack-freefall-native-quarantine-fixture-20261216` | `codex/pack-freefall-native-scope-proof-prep-20261216` | `247ffc9` | 2026-12-16 | 是 | 全绿 | 被 #192 的 head 包含 |

## 保留（13 个）

| # | 标题 | base | head 分支 | head | 更新 | 草稿 | CI | 依据 |
|---|---|---|---|---|---|---|---|---|
| #154 | Pack integrated candidate: verified offline product lanes | `codex/pack-stage2-preflight-20261215` | `codex/pack-integrated-candidate-20261216` | `37c43ad` | 2026-12-16 | 是 | 全绿 | 候选 PR 本身 |
| #164 | Phase 2 · Isolated Keychain signing-profile lab, no probe in the shipped trial | `codex/pack-integrated-candidate-20261216` | `codex/pack-p2-synthetic-keychain-readiness-20261216` | `0fa3dd1` | 2026-12-16 | 是 | 全绿 | 候选上的后续草稿 |
| #190 | Stage 2 test: refuse late device registration after locked credential rotation | `codex/pack-integrated-candidate-20261216` | `codex/pack-handoff-locked-rotation-20261216` | `8751283` | 2026-12-16 | 是 | 含取消 | 候选上的后续草稿 |
| #191 | Preview the one-step extension recovery target and warn before displacing it | `codex/pack-integrated-candidate-20261216` | `codex/pack-extension-recovery-preview-20261216` | `b2cab34` | 2026-12-16 | 是 | 含取消 | 候选上的后续草稿 |
| #193 | Pack 协作：在旧复核已验收时标出具体改稿项 | `codex/pack-integrated-candidate-20261216` | `codex/pack-review-revision-alert-20261217-44993a3` | `44993a3` | 2026-12-16 | 是 | 全绿 | 候选上的后续草稿 |
| #194 | Phase 2: confirm media backup discovery, not just direct reads | `codex/pack-integrated-candidate-20261216` | `codex/pack-visible-media-root-20261217` | `9ec3d1d` | 2026-12-16 | 是 | 含取消 | 候选上的后续草稿 |
| #195 | 试用升级：中断恢复与同版本多副本不覆盖新进展 | `codex/pack-integrated-candidate-20261216` | `codex/pack-trial-upgrade-resume-pin-20261216` | `4bb2f70` | 2026-12-16 | 是 | 全绿 | 候选上的后续草稿 |
| #196 | 试用包校验：核对 ARM64 程序实际声明的 macOS 最低版本 | `codex/pack-integrated-candidate-20261216` | `review/pack-trial-native-minimum-20261217` | `6e74c49` | 2026-12-16 | 是 | 未运行 | 候选上的后续草稿 |
| #197 | docs: phase 2 acceptance ledger and open-PR topology audit | `codex/pack-integrated-candidate-20261216` | `codex/pack-ci-speedup-20261222` | `9a759ab` | 2026-12-22 | 是 | 全绿 | 本轮成果 |
| #198 | ci: scope macOS jobs by changed paths and re-run queued-cancelled jobs | `codex/pack-integrated-candidate-20261216` | `codex/pack-ci-scope-and-cancelled-retry-20261222` | `0a5d251` | 2026-12-22 | 是 | 全绿 | 本轮成果 |
| #199 | Bind the readiness proof to the device and workspace identities | `codex/pack-integrated-candidate-20261216` | `codex/pack-readiness-signature-scope-20261222` | `96ad9c9` | 2026-12-22 | 是 | 全绿 | 本轮成果 |
| #200 | Lock the paid-create idempotency key with property tests | `codex/pack-integrated-candidate-20261216` | `codex/pack-idempotency-key-property-20261222` | `c472611` | 2026-12-22 | 是 | 含取消 | 本轮成果 |
| #201 | Remove the dead contract-acceptance harness and 24 unreferenced staging suites | `codex/pack-integrated-candidate-20261216` | `codex/pack-subtraction-20261222` | `ec6e81c` | 2026-12-22 | 是 | 含取消 | 本轮成果 |

## 需你定（10 个）

| # | 标题 | base | head 分支 | head | 更新 | 草稿 | CI | 依据 |
|---|---|---|---|---|---|---|---|---|
| #48 | Docs: design atomic Hub event projection and Session recovery | `codex/pack-m2-inbox-consumer-impl-20261124` | `codex/pack-m2-event-projection-design-20261124` | `41b2130` | 2026-11-25 | 是 | 全绿 | 基线是候选外的中间分支；候选里没有的提交 88 个 |
| #51 | M2d: add atomic Agent Session Inbox projector | `codex/pack-m2-session-projection-schema-20261125` | `codex/pack-m2-session-projector-20261125` | `8694e3f` | 2026-11-25 | 是 | 全绿 | 基线是候选外的中间分支；候选里没有的提交 117 个 |
| #72 | Add explicit, member-fenced collaboration step control | `main` | `codex/collaboration-step-execution-20261201` | `c6d861f` | 2026-12-01 | 是 | 全绿 | 基线是 main；候选里没有的提交 34 个 |
| #73 | P0: Add durable local Agent execution journal | `main` | `next/local-execution-reliability-20261201` | `b455b75` | 2026-12-01 | 是 | 含代码失败 | 基线是 main；候选里没有的提交 10 个 |
| #75 | feat: establish local Computer Use authorization boundary | `feat/local-execution-orchestration` | `codex/computer-use-local-session` | `fdf0523` | 2026-12-03 | 是 | 全绿 | 基线是候选外的中间分支；候选里没有的提交 153 个 |
| #88 | 完善 Pack 扩展编排、自定义 MCP 与 AI 起草 | `codex/github-review-extension` | `codex/extension-workflow-builder` | `336f292` | 2026-12-09 | 是 | 全绿 | 基线是候选外的中间分支；候选里没有的提交 149 个 |
| #103 | Rehearse a single Doubao CLI card in Pack; block live dispatch pending isolation | `codex/pack-workspace-history-20261214` | `codex/pack-doubao-optional-20261214` | `58b5a7c` | 2026-12-14 | 是 | 全绿 | 候选缺 589 行、16 个标识符（CI 里的 Doubao CLI 演练与禁止实发） |
| #128 | Pack: verify scoped device observations with pinned signed receipts | `codex/pack-stage2-foundation-20261215` | `reliability/pack-device-receipts-20261215` | `646f9ba` | 2026-12-15 | 是 | 未运行 | 候选缺 271 行与 1 个测试（双客户端丢失/重开/重放/篡改） |
| #180 | [仅审，禁止运行] Freefall 2B 只读目录与无外发诊断 | `fixtures/freefall-2b-offline-plan-20261216` | `fixtures/freefall-2b-diagnostics-review-20261216` | `eb46f19` | 2026-12-16 | 是 | 未运行 | 基线是候选外的中间分支；候选里没有的提交 8 个 |
| #192 | Freefall：区分其他窗口安装中与需复核的暂存状态 | `codex/pack-freefall-native-scope-proof-prep-20261216` | `codex/pack-freefall-installer-interlock-20261217` | `482cbcc` | 2026-12-16 | 是 | 全绿 | 基线是候选外的中间分支；候选里没有的提交 6 个 |

