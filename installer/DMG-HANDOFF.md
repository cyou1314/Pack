# 正式 DMG 外置交接清单

把交接目录留在 DMG 外，在隔离验收环境中使用。以下记录须由独立可信渠道交付并审核。只从该渠道取得 JSON 的固定 SHA-256，以及预期 Pack 提交。对候选自带的清单现算摘要，无法建立信任。

| 阶段 | 交接材料与人工确认 |
| --- | --- |
| 源码与锁审核 | 取得 Pack 专用 Muse4AI Engine 仓库标识（`host/owner/repo`）和完整提交 ID。在权威源确认该提交及 Pack 派生入口，存档为 `source.record`。审核方固定 `engine.lock.json` 的原始字节摘要，并确认锁对应获审的 Engine 树。将 Pack 提交、Engine 仓库和提交、源回执与锁摘要、预期 Engine 和 Pack Team ID 写入 `review.json`（`pack-engine-review-v1`）。 |
| DMG 签名前 | 独立构建记录应把构建 ID、同一源码、获审记录及锁的摘要、收到的 Engine 归档 `engine.artifact`、未签 DMG 的整文件摘要绑定到 `build.json`（`pack-dmg-build-v1`）。在隔离发行环境使用平台标准工具对确切的 Engine 执行严格签名验证并查验 Developer ID Application、Team ID 和分发所需的嵌套签名，保存原始回执为 `engine.codesign`。回执须明确对应 Engine 归档和获审 Electron 树。对实际 Engine 仍应执行仓库的锁与构建检查。 |
| 最终 DMG 装载前 | 独立发行方记录同一构建 ID、已审核的构建记录摘要、签名前后 DMG 摘要、最终磁盘镜像的严格签名及预期发布者身份。原始回执为 `dmg.codesign`，绑定到 `release.json`（`pack-dmg-release-v1`）。独立确认签名操作确实以已审核的未签镜像为输入，并对最终字节完成分发政策要求的公证及平台验证。任何变化后重新走对应审核。 |

JSON 字段及固定文件名以 [校验器](verify_dmg_handoff.py) 为准。审核者应核对原始凭据的真实性、身份和绑定关系，再通过独立可信渠道固定记录。原始回执与产物分开保存，移交时通过已审核记录关联。

签名前对账：

```sh
python3 -ISB installer/verify_dmg_handoff.py pre-sign \
  --evidence "$EVIDENCE" --image "$UNSIGNED_DMG" --pack-commit "$PACK_COMMIT" \
  --review-sha256 "$REVIEW_SHA" --build-sha256 "$BUILD_SHA"
```

装载前对账：

```sh
python3 -ISB installer/verify_dmg_handoff.py pre-mount \
  --evidence "$EVIDENCE" --image "$FINAL_DMG" --pack-commit "$PACK_COMMIT" \
  --review-sha256 "$REVIEW_SHA" --build-sha256 "$BUILD_SHA" --release-sha256 "$RELEASE_SHA"
```

`BLOCKED` 时停止。 `CONSISTENT_ONLY` 表示提交、记录和给定文件的摘要一致。校验器只读取签名回执的字节并计算摘要。它不验证源码、签名信任链或公证，不装载或执行产物，输出始终保留 `distribution_approved: false`。

## 基线实物缺件

基线 `69befa75e3c11c9c2a277ed58888249969b4486d` 缺少 Pack 专用派生 Engine 的可核验源码及来源回执、独立审核的 Engine lock、可对账的 Engine 产物与 Developer ID 签名回执，以及当前正式 DMG、签名前后摘要和发布验证记录。上游 `696877f8` 缺少 Pack 派生入口。构建中的 ad hoc 签名仅供结构验证，历史 v1 DMG 摘要只对应当时的镜像。维持阻塞，等待真实交接材料。详见 [Engine 来源说明](../docs/ENGINE-OPTIONS.md)、[构建说明](BUILDING.md) 和 [历史 DMG 记录](../docs/history/V1-DMG-RESULT.md)。
