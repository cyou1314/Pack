# 第二阶段验收台账（GitHub 云端 CI）

本台账只记录 **GitHub Actions 云端结果**。它**不代表**双 Mac 真机验收、真实 Google/AI 账号、真实共享 Hub、付费调用、部署或正式发布。

## 分类定义

| 分类 | 含义 |
|---|---|
| 实跑通过 | 该 head 的四组作业全部 `success`，且作业确实执行了步骤 |
| 代码失败 | 至少一组作业以非零退出码结束 |
| 任务取消 | 作业被取消（常见于 macOS arm64 排队），**不算通过也不算失败** |
| 未运行 | 该 head 没有任何 check run |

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

- #143 的失败是**代码失败**，不是取消：macOS 组在 `Swift unit tests` 步骤退出码 1，原因是 fixture 的 `provision.json` 在 15 秒内不可用，6 个 Swift 测试在任何 TLS 结果之前失败。
- “Swift 只读诊断连接隔离回环 HTTPS”这一能力由 **#147 的 `7179a1f`** 完成并验收，不是 #143。
- #143 的 head 提交本身已被综合候选 `37c43ad` 包含（其上叠了 #147 的修复），因此**不要**因为候选里存在该提交就认为 #143 可单独合并。
- 2026-12-22 已在 #143 页面留下验收说明评论（账号 `cyou1314`），写明其 head 为代码失败、修复与验收在 #147，并声明云端 CI 不代表双 Mac 真机验收。

## 二、直接基于综合候选的草稿（未并入 `37c43ad`）

| PR | head SHA | Hub | Runtime | macOS | Chromium | 分类 |
|---|---|---|---|---|---|---|
| #164 | `0fa3dd1` | success | success | success | success | 实跑通过 |
| #193 | `44993a3` | success | success | success | success | 实跑通过 |
| #190 | `8751283` | success | success | success | **cancelled** | 任务取消（需重跑 Chromium 才能称通过） |
| #191 | `b2cab34` | success | success | success | **cancelled** | 任务取消（同上） |
| #194 | `9ec3d1d` | success | success | success | **cancelled** | 任务取消（同上） |
| #195 | `4bb2f70` | success | success | success | **cancelled** | 任务取消（同上） |
| #196 | `6e74c49` | — | — | — | — | 未运行 |

## 三、拓扑体检

完整 122 行见 `docs/phase2-pr-topology.md`。汇总：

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

## 五、维护规则

1. 任何“已验收”结论必须写明 **head SHA + run 链接 + 四组作业结论**。
2. 取消的作业只能记为“任务取消”，重跑并通过后才能改记为“实跑通过”。
3. 代码失败不得用重跑掩盖；必须先修再跑。
4. 本台账只增改条目，不删除历史条目；被取代的条目标注“已被 #N 取代”。
