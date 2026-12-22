# 第二阶段 PR 拓扑体检（只读快照）

快照时间：2026-12-22，取数于提交 `3084d0e`（约 07:53 UTC）之前的 GitHub API 读取。基准：综合候选 `codex/pack-integrated-candidate-20261216` @ `37c43ad35bb915d577d2a20939654340b5debf1d`。

快照之后新增了两个草稿 PR，本表未包含：#197（head `3084d0e`，文档）与 #198（head `6498509`，CI），两者 base 均为候选分支。因此线上开放 PR 现为 124 个、草稿 120 个，直接基于候选分支的为 9 个。

此后又新增三个草稿 PR：#199（签名）、#200（幂等键）、#201（减法）。2026-12-22 的减法关闭了 53 个 head 已在候选中的草稿 PR，关闭 53 个后线上开放 PR 由 126 个降为 73 个，随后新建的 #201 使其为 74 个（见文末）。

“已在候选中”指该 PR 的 head 提交是候选 head 的祖先，即内容已被候选包含；这类 PR 仍处于开放状态，容易被误认为未完成。

“检查分类”只依据 GitHub API 返回的 check run 结论，不含日志内测试计数。

注意 #164：它的 base 分支确实是候选分支，但 merge-base 为 `e1f8feeb`，落后候选 tip 67 个提交，不属于“候选 tip 的直接后代”；它的“四组通过”证据需要 rebase 或 merge 之后才有当前意义。

| PR | 草稿 | base | head 分支 | head SHA | 已在候选中 | 检查分类 | 最近更新 |
|---|---|---|---|---|---|---|---|
| #6 | 是 | `main` | `codex/pack-v2-foundation-20261121` | `7d839d9` | 否 | 四组通过 | 2026-11-24 |
| #43 | 否 | `codex/pack-v2-foundation-20261121` | `codex/pack-m2-outbox-delivery-worker-20261124` | `330a581` | 否 | 四组通过 | 2026-11-24 |
| #44 | 否 | `codex/pack-m2-outbox-delivery-worker-20261124` | `codex/pack-m2-inbox-consumer-design-20261124` | `04615c9` | 否 | 四组通过 | 2026-11-24 |
| #45 | 否 | `codex/pack-m2-inbox-consumer-design-20261124` | `codex/pack-m2-inbox-consumer-impl-20261124` | `10d75e0` | 否 | 四组通过 | 2026-11-24 |
| #46 | 否 | `codex/pack-m2-inbox-consumer-impl-20261124` | `codex/pack-m2-session-binding-design-20261124` | `60de6ac` | 否 | 四组通过 | 2026-11-24 |
| #47 | 是 | `codex/pack-m2-session-binding-design-20261124` | `codex/pack-m2-session-binding-impl-20261124` | `ae45ef3` | 否 | 四组通过 | 2026-11-25 |
| #48 | 是 | `codex/pack-m2-inbox-consumer-impl-20261124` | `codex/pack-m2-event-projection-design-20261124` | `41b2130` | 否 | 四组通过 | 2026-11-25 |
| #49 | 是 | `codex/pack-m2-session-binding-impl-20261124` | `codex/pack-m2-atomic-consumer-ack-20261125` | `0ffb4a2` | 否 | 四组通过 | 2026-11-25 |
| #50 | 是 | `codex/pack-m2-atomic-consumer-ack-20261125` | `codex/pack-m2-session-projection-schema-20261125` | `49e05b9` | 否 | 四组通过 | 2026-11-25 |
| #51 | 是 | `codex/pack-m2-session-projection-schema-20261125` | `codex/pack-m2-session-projector-20261125` | `8694e3f` | 否 | 四组通过 | 2026-11-25 |
| #52 | 是 | `main` | `codex/group-collaboration-policy` | `9f59461` | 否 | 四组通过 | 2026-11-30 |
| #72 | 是 | `main` | `codex/collaboration-step-execution-20261201` | `c6d861f` | 否 | 四组通过 | 2026-12-01 |
| #73 | 是 | `main` | `next/local-execution-reliability-20261201` | `b455b75` | 否 | 含代码失败 | 2026-12-01 |
| #74 | 是 | `main` | `feat/local-execution-orchestration` | `5eb677f` | 否 | 四组通过 | 2026-12-02 |
| #75 | 是 | `feat/local-execution-orchestration` | `codex/computer-use-local-session` | `fdf0523` | 否 | 四组通过 | 2026-12-03 |
| #76 | 是 | `main` | `integration/pack52-adopt-20261202` | `ddad5cd` | 否 | 四组通过 | 2026-12-03 |
| #79 | 是 | `integration/pack52-adopt-20261202` | `codex/collaboration-candidate-e2e` | `2d48dec` | 否 | 四组通过 | 2026-12-03 |
| #80 | 是 | `codex/collaboration-candidate-e2e` | `codex/collaboration-task-flow` | `c100907` | 否 | 四组通过 | 2026-12-04 |
| #81 | 是 | `codex/collaboration-task-flow` | `codex/collaboration-workflow` | `b2b72ab` | 否 | 四组通过 | 2026-12-04 |
| #82 | 是 | `codex/collaboration-workflow` | `codex/collaboration-skills` | `286412f` | 否 | 四组通过 | 2026-12-04 |
| #83 | 是 | `codex/collaboration-skills` | `codex/extension-center` | `f1d1f5c` | 否 | 四组通过 | 2026-12-04 |
| #84 | 是 | `codex/extension-center` | `codex/extension-forms` | `7314f98` | 否 | 四组通过 | 2026-12-04 |
| #85 | 是 | `codex/extension-forms` | `codex/mac-candidate-readiness` | `427930f` | 否 | 四组通过 | 2026-12-07 |
| #86 | 是 | `codex/mac-candidate-readiness` | `codex/installer-payload-preflight` | `f720f90` | 否 | 四组通过 | 2026-12-07 |
| #87 | 是 | `codex/installer-payload-preflight` | `codex/github-review-extension` | `e2a0e14` | 否 | 四组通过 | 2026-12-07 |
| #88 | 是 | `codex/github-review-extension` | `codex/extension-workflow-builder` | `336f292` | 否 | 四组通过 | 2026-12-09 |
| #89 | 是 | `main` | `integration/collaboration-hub-first-20261209` | `c8d8f9f` | 是 | 四组通过 | 2026-12-09 |
| #90 | 是 | `integration/collaboration-hub-first-20261209` | `codex/collaboration-mainline-client-20261209` | `3637bb7` | 是 | 四组通过 | 2026-12-09 |
| #91 | 是 | `codex/collaboration-mainline-client-20261209` | `codex/mac-first-try-20261209` | `9c7d420` | 是 | 四组通过 | 2026-12-09 |
| #92 | 是 | `codex/mac-first-try-20261209` | `codex/mac-trial-launcher-20261209` | `727cc45` | 是 | 四组通过 | 2026-12-09 |
| #93 | 是 | `codex/mac-trial-launcher-20261209` | `codex/pack-trial-extensions-20261209` | `aa71495` | 是 | 四组通过 | 2026-12-09 |
| #94 | 是 | `codex/pack-trial-extensions-20261209` | `codex/pack-workspace-and-pricing-20261209` | `c3e9165` | 是 | 四组通过 | 2026-12-09 |
| #95 | 是 | `codex/pack-workspace-and-pricing-20261209` | `codex/pack-long-tasks-20261210` | `d28991f` | 是 | 四组通过 | 2026-12-10 |
| #96 | 是 | `codex/pack-long-tasks-20261210` | `codex/pack-multi-agent-rooms-20261210` | `c4e6e37` | 是 | 四组通过 | 2026-12-10 |
| #97 | 是 | `codex/pack-multi-agent-rooms-20261210` | `codex/pack-cross-provider-handoff-20261210` | `46984ae` | 是 | 四组通过 | 2026-12-10 |
| #98 | 是 | `codex/pack-cross-provider-handoff-20261210` | `codex/pack-room-api-workers-20261214` | `46f1a03` | 是 | 四组通过 | 2026-12-14 |
| #99 | 是 | `codex/pack-room-api-workers-20261214` | `codex/pack-google-mac-handoff-20261214` | `8110f8b` | 是 | 四组通过 | 2026-12-14 |
| #100 | 是 | `codex/pack-google-mac-handoff-20261214` | `codex/pack-google-workspace-20261214` | `f77a53a` | 是 | 四组通过 | 2026-12-14 |
| #101 | 是 | `codex/pack-google-workspace-20261214` | `codex/pack-workspace-history-20261214` | `9c81ba9` | 是 | 四组通过 | 2026-12-14 |
| #102 | 是 | `codex/pack-workspace-history-20261214` | `codex/pack-two-workspace-acceptance-20261214` | `81aec92` | 是 | 四组通过 | 2026-12-14 |
| #103 | 是 | `codex/pack-workspace-history-20261214` | `codex/pack-doubao-optional-20261214` | `58b5a7c` | 否 | 四组通过 | 2026-12-14 |
| #104 | 是 | `codex/pack-two-workspace-acceptance-20261214` | `codex/pack-chat-media-20261214` | `dfde9ab` | 是 | 四组通过 | 2026-12-14 |
| #105 | 是 | `codex/pack-two-workspace-acceptance-20261214` | `codex/pack-long-task-restart-20261214` | `25a1223` | 否 | 四组通过 | 2026-12-14 |
| #106 | 是 | `codex/pack-multi-agent-rooms-20261210` | `codex/pack-hub-manifest-parity-20261214` | `dfaa757` | 否 | 四组通过 | 2026-12-14 |
| #107 | 是 | `codex/pack-chat-media-20261214` | `codex/pack-integrated-trial-20261214` | `ae5f1f3` | 是 | 四组通过 | 2026-12-14 |
| #108 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-queue-checkpoint-write-recovery-20261214` | `ba07cf2` | 否 | 含任务取消 | 2026-12-14 |
| #109 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-hub-chat-attachment-lifecycle-20261214` | `b77b9e1` | 否 | 含任务取消 | 2026-12-14 |
| #110 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-character-continuity-prototype-20261214` | `edd3289` | 否 | 四组通过 | 2026-12-14 |
| #111 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-verify-downloaded-trial-20261214` | `e5fdf54` | 否 | 四组通过 | 2026-12-14 |
| #112 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-long-task-delivery-20261214` | `9990d84` | 否 | 含任务取消 | 2026-12-14 |
| #113 | 是 | `codex/pack-integrated-trial-20261214` | `codex/pack-delivery-trial-20261215` | `3d98819` | 是 | 四组通过 | 2026-12-14 |
| #114 | 是 | `codex/pack-delivery-trial-20261215` | `codex/pack-character-chat-20261215` | `b1ad42a` | 是 | 四组通过 | 2026-12-15 |
| #115 | 是 | `codex/pack-character-chat-20261215` | `reliability/pack-long-task-orphan-hold-20261215` | `4223249` | 否 | 未运行 | 2026-12-15 |
| #116 | 是 | `codex/pack-character-chat-20261215` | `pack-review/workspace-restore-phase1-20261215` | `198f04d` | 否 | 未运行 | 2026-12-15 |
| #117 | 是 | `codex/pack-character-chat-20261215` | `codex/pack-stage1-unified-20261215` | `b5aa4c3` | 是 | 四组通过 | 2026-12-15 |
| #118 | 是 | `codex/pack-stage1-unified-20261215` | `stage2/workspace-two-device-acceptance` | `84cb863` | 否 | 未运行 | 2026-12-15 |
| #119 | 是 | `codex/pack-stage1-unified-20261215` | `pack-review/workspace-large-media-v3-20261215` | `383a4fe` | 否 | 未运行 | 2026-12-15 |
| #120 | 是 | `codex/pack-stage1-unified-20261215` | `reliability/pack-stage2-device-directory-20261215` | `eae54dd` | 否 | 未运行 | 2026-12-15 |
| #121 | 是 | `codex/pack-stage1-unified-20261215` | `pack-review/workspace-retention-preview-20261215` | `c4d415d` | 否 | 未运行 | 2026-12-15 |
| #122 | 是 | `codex/pack-stage1-unified-20261215` | `workspace/pack-google-local-renewal-20261215` | `831b680` | 否 | 未运行 | 2026-12-15 |
| #123 | 是 | `codex/pack-stage1-unified-20261215` | `codex/pack-stage2-foundation-20261215` | `32a9e32` | 是 | 四组通过 | 2026-12-15 |
| #124 | 是 | `codex/pack-stage2-foundation-20261215` | `workspace/pack-shared-restore-authorization-20261215` | `dec23ec` | 否 | 未运行 | 2026-12-15 |
| #125 | 是 | `codex/pack-stage2-foundation-20261215` | `pack-review/workspace-retention-audit-20261215` | `fb2fc39` | 否 | 未运行 | 2026-12-15 |
| #126 | 是 | `codex/pack-stage2-foundation-20261215` | `pack-review/workspace-media-backup-stage2-20261215` | `776ed1e` | 否 | 未运行 | 2026-12-15 |
| #127 | 是 | `codex/pack-stage2-foundation-20261215` | `reliability/pack-history-health-20261215` | `49a04e8` | 否 | 未运行 | 2026-12-15 |
| #128 | 是 | `codex/pack-stage2-foundation-20261215` | `reliability/pack-device-receipts-20261215` | `646f9ba` | 否 | 未运行 | 2026-12-15 |
| #129 | 是 | `codex/pack-stage2-foundation-20261215` | `codex/pack-workspace-seams-20261215` | `b727bde` | 是 | 四组通过 | 2026-12-15 |
| #130 | 是 | `codex/pack-workspace-seams-20261215` | `pack-review/media-recovered-catalog-20261215` | `ef90515` | 否 | 未运行 | 2026-12-15 |
| #131 | 是 | `codex/pack-workspace-seams-20261215` | `reliability/pack-trial-hub-presence-20261215` | `8689133` | 否 | 未运行 | 2026-12-15 |
| #132 | 是 | `codex/pack-workspace-seams-20261215` | `workspace/pack-trial-archive-draft-fence-20261215` | `6bcdd9f` | 否 | 未运行 | 2026-12-15 |
| #133 | 是 | `codex/pack-workspace-seams-20261215` | `pack-review/workspace-retention-quarantine-20261215` | `4511dee` | 否 | 未运行 | 2026-12-15 |
| #134 | 是 | `codex/pack-workspace-seams-20261215` | `codex/pack-stage2-closure-20261215` | `6f36c77` | 是 | 四组通过 | 2026-12-15 |
| #135 | 是 | `codex/pack-stage2-closure-20261215` | `workspace/pack-local-trial-doctor-truth-20261215` | `ca66913` | 否 | 未运行 | 2026-12-15 |
| #136 | 是 | `codex/pack-stage2-closure-20261215` | `pack-review/media-approval-byte-fence-20261215` | `225c5d3` | 否 | 未运行 | 2026-12-15 |
| #137 | 是 | `codex/pack-stage2-closure-20261215` | `reliability/pack-shared-hub-preflight-20261215` | `5c02004` | 否 | 未运行 | 2026-12-15 |
| #138 | 是 | `codex/pack-stage2-closure-20261215` | `pack-review/workspace-staging-check-20261215` | `8c5a4a9` | 否 | 未运行 | 2026-12-15 |
| #139 | 是 | `codex/pack-stage2-closure-20261215` | `codex/pack-stage2-preflight-20261215` | `59131b5` | 是 | 四组通过 | 2026-12-15 |
| #140 | 是 | `codex/pack-stage2-preflight-20261215` | `codex/pack-shared-coordination-core-20261215` | `282dfaf` | 是 | 四组通过 | 2026-12-15 |
| #141 | 是 | `codex/pack-shared-coordination-core-20261215` | `codex/pack-shared-coordination-transport-20261215` | `66db838` | 是 | 四组通过 | 2026-12-15 |
| #142 | 是 | `codex/pack-shared-coordination-transport-20261215` | `codex/pack-shared-hub-readiness-20261215` | `349be8c` | 是 | 四组通过 | 2026-12-15 |
| #143 | 是 | `codex/pack-shared-hub-readiness-20261215` | `codex/pack-shared-hub-loopback-20261215` | `2a73c9a` | 是 | 含代码失败 | 2026-12-15 |
| #144 | 是 | `codex/pack-stage2-preflight-20261215` | `codex/pack-offline-desktop-preview-20261215` | `0c3ed0c` | 是 | 四组通过 | 2026-12-15 |
| #145 | 是 | `codex/pack-offline-desktop-preview-20261215` | `codex/pack-freefall-offline-bridge-20261216` | `1be1a04` | 是 | 四组通过 | 2026-12-16 |
| #146 | 是 | `codex/pack-freefall-offline-bridge-20261216` | `codex/pack-freefall-trial-window-20261216` | `afcf713` | 是 | 四组通过 | 2026-12-16 |
| #147 | 是 | `codex/pack-shared-hub-loopback-20261215` | `codex/pack-qa-process-recovery-20261216` | `7179a1f` | 是 | 四组通过 | 2026-12-16 |
| #148 | 是 | `codex/pack-freefall-trial-window-20261216` | `codex/pack-freefall-selected-sample-20261216` | `8d04696` | 是 | 四组通过 | 2026-12-16 |
| #149 | 是 | `codex/pack-shared-hub-loopback-20261215` | `codex/pack-p2-media-restore-retry-20261216` | `3df7869` | 是 | 四组通过 | 2026-12-16 |
| #150 | 是 | `codex/pack-stage2-preflight-20261215` | `codex/pack-phase3-team-audit-20261216` | `ce5f0bd` | 是 | 四组通过 | 2026-12-16 |
| #151 | 是 | `codex/pack-stage2-preflight-20261215` | `codex/pack-extension-release-20261216` | `71adec6` | 是 | 四组通过 | 2026-12-16 |
| #152 | 是 | `codex/pack-freefall-selected-sample-20261216` | `codex/pack-freefall-local-vision-20261216` | `fc8251a` | 是 | 四组通过 | 2026-12-16 |
| #153 | 是 | `codex/pack-extension-release-20261216` | `codex/pack-extension-chat-entry-20261216` | `6df7c79` | 是 | 四组通过 | 2026-12-16 |
| #154 | 是 | `codex/pack-stage2-preflight-20261215` | `codex/pack-integrated-candidate-20261216` | `37c43ad` | 是 | 四组通过 | 2026-12-16 |
| #155 | 是 | `codex/pack-phase3-team-audit-20261216` | `codex/pack-phase3-room-team-recovery-20261216` | `5f7d2a3` | 是 | 四组通过 | 2026-12-16 |
| #156 | 是 | `codex/pack-freefall-local-vision-20261216` | `codex/pack-freefall-single-window-fence-20261216` | `52e07db` | 是 | 四组通过 | 2026-12-16 |
| #157 | 是 | `codex/pack-extension-chat-entry-20261216` | `codex/pack-extension-plan-rehearsal-20261216` | `d2294bc` | 是 | 四组通过 | 2026-12-16 |
| #158 | 是 | `codex/pack-p2-media-restore-retry-20261216` | `codex/pack-p2-f6-readonly-retention-20261216` | `89ba24f` | 是 | 四组通过 | 2026-12-16 |
| #159 | 是 | `codex/pack-qa-process-recovery-20261216` | `codex/pack-qa-scope-contract-20261216` | `a7ddb2b` | 是 | 四组通过 | 2026-12-16 |
| #161 | 是 | `codex/pack-p2-f6-readonly-retention-20261216` | `codex/pack-p2-local-heartbeat-consent-20261216` | `59cca55` | 是 | 四组通过 | 2026-12-16 |
| #162 | 是 | `codex/pack-freefall-single-window-fence-20261216` | `codex/pack-freefall-picked-png-jpeg-20261216` | `1a0315f` | 是 | 四组通过 | 2026-12-16 |
| #163 | 是 | `codex/pack-extension-plan-rehearsal-20261216` | `codex/pack-extension-form-scope-20261216` | `bd8d4fd` | 是 | 四组通过 | 2026-12-16 |
| #164 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-p2-synthetic-keychain-readiness-20261216` | `0fa3dd1` | 否 | 四组通过 | 2026-12-16 |
| #165 | 是 | `codex/pack-phase3-team-progress-20261216` | `codex/pack-phase3-durable-dispatch-receipt-20261216` | `d959e1c` | 是 | 四组通过 | 2026-12-16 |
| #167 | 是 | `codex/pack-freefall-picked-png-jpeg-20261216` | `codex/pack-offline-screenshot-acceptance-assets-20261216` | `a96ad4a` | 是 | 四组通过 | 2026-12-16 |
| #168 | 是 | `codex/pack-extension-form-scope-20261216` | `codex/pack-extension-release-ttl-20261216` | `b53bfa9` | 是 | 四组通过 | 2026-12-16 |
| #170 | 是 | `codex/pack-extension-release-ttl-20261216` | `codex/pack-extension-customer-acceptance-20261216` | `94b57c4` | 是 | 四组通过 | 2026-12-16 |
| #171 | 是 | `codex/pack-offline-screenshot-acceptance-assets-20261216` | `fixtures/freefall-mock-transport-20261216` | `08fde8b` | 否 | 四组通过 | 2026-12-16 |
| #172 | 是 | `codex/pack-p2-google-persistence-preflight-20261216` | `codex/pack-p2-handoff-directory-readiness-20261216` | `98809ac` | 是 | 四组通过 | 2026-12-16 |
| #175 | 是 | `fixtures/freefall-mock-transport-20261216` | `fixtures/freefall-2b-offline-plan-20261216` | `9954783` | 否 | 未运行 | 2026-12-16 |
| #176 | 是 | `codex/pack-extension-customer-acceptance-20261216` | `codex/pack-extension-room-readback-20261216` | `f3f8305` | 是 | 四组通过 | 2026-12-16 |
| #178 | 是 | `codex/pack-extension-room-readback-20261216` | `codex/pack-extension-template-copy-20261216` | `da09ac9` | 是 | 四组通过 | 2026-12-16 |
| #180 | 是 | `fixtures/freefall-2b-offline-plan-20261216` | `fixtures/freefall-2b-diagnostics-review-20261216` | `eb46f19` | 否 | 未运行 | 2026-12-16 |
| #185 | 是 | `codex/pack-official-freefall-discovery-20261216` | `codex/pack-freefall-manual-handoff-20261216` | `73738b2` | 是 | 四组通过 | 2026-12-16 |
| #186 | 是 | `codex/pack-freefall-manual-handoff-20261216` | `codex/pack-freefall-official-install-candidate-20261216` | `1580b4f` | 否 | 四组通过 | 2026-12-16 |
| #187 | 是 | `codex/pack-freefall-official-install-candidate-20261216` | `codex/pack-freefall-native-quarantine-fixture-20261216` | `8e83787` | 否 | 四组通过 | 2026-12-16 |
| #189 | 是 | `codex/pack-freefall-native-quarantine-fixture-20261216` | `codex/pack-freefall-native-scope-proof-prep-20261216` | `247ffc9` | 否 | 四组通过 | 2026-12-16 |
| #190 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-handoff-locked-rotation-20261216` | `8751283` | 否 | 含任务取消 | 2026-12-16 |
| #191 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-extension-recovery-preview-20261216` | `b2cab34` | 否 | 含任务取消 | 2026-12-16 |
| #192 | 是 | `codex/pack-freefall-native-scope-proof-prep-20261216` | `codex/pack-freefall-installer-interlock-20261217` | `482cbcc` | 否 | 四组通过 | 2026-12-16 |
| #193 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-review-revision-alert-20261217-44993a3` | `44993a3` | 否 | 四组通过 | 2026-12-16 |
| #194 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-visible-media-root-20261217` | `9ec3d1d` | 否 | 含任务取消 | 2026-12-16 |
| #195 | 是 | `codex/pack-integrated-candidate-20261216` | `codex/pack-trial-upgrade-resume-pin-20261216` | `4bb2f70` | 否 | 含任务取消 | 2026-12-16 |
| #196 | 是 | `codex/pack-integrated-candidate-20261216` | `review/pack-trial-native-minimum-20261217` | `6e74c49` | 否 | 未运行 | 2026-12-16 |

## 汇总

- 开放 PR：122 个，其中草稿 118 个
- head 已在候选 `37c43ad` 中：54 个
- head 未在候选中：68 个
- 直接基于候选分支：7 个；基于 main：7 个
- 检查分类：四组通过 90 个；未运行 23 个；含任务取消 7 个；含代码失败 2 个
- 从未运行任何检查的 PR：#115, #116, #118, #119, #120, #121, #122, #124, #125, #126, #127, #128, #130, #131, #132, #133, #135, #136, #137, #138, #175, #180, #196
- 含代码失败的 PR：#73 (`b455b75`), #143 (`2a73c9a`)
- 含任务取消的 PR：#108 (`ba07cf2`), #109 (`b77b9e1`), #112 (`9990d84`), #190 (`8751283`), #191 (`b2cab34`), #194 (`9ec3d1d`), #195 (`4bb2f70`)

## 2026-12-22 减法后的变化

- 关闭 53 个 head 已在候选 `37c43ad` 中的草稿 PR。每个都先用 `git merge-base --is-ancestor <head> 37c43ad` 复核，再留一条说明评论后关闭；分支未删除，需要时可重新打开。
- 保留 #154：它的 head 就是候选 `37c43ad` 本身，不是“被候选包含”的重复项。
- 关闭 53 个后线上开放 PR 由 126 个降为 73 个；随后新建的减法 PR #201 使其为 74 个。
- 当天晚些时候的去留体检又关闭 51 个（见 `docs/phase2-pr-triage.md`），线上开放 PR 现为 23 个。
