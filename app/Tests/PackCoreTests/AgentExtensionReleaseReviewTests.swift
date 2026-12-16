import Foundation
import XCTest
@testable import PackCore

final class AgentExtensionReleaseReviewTests: XCTestCase {
    private let scope = AgentExtensionSubmissionScope(instanceID: String(repeating: "a", count: 32),
                                                      ownerID: 7, roomID: 11)

    private func pin(_ draft: AgentExtensionDraft, _ byte: Character = "b") throws -> AgentWorkflowVersion {
        .init(template: try draft.definition(), blobSHA: String(repeating: String(byte), count: 40), repositoryID: 42)
    }

    func testLocalBriefCreatesEditableManualWorkflowWithoutGrantingTools() throws {
        let brief = "帮我增加一个客户管理功能，接入 Notion 和 Google Drive，每天整理项目进度，并在群聊中提醒我。"
        let draft = try XCTUnwrap(AgentExtensionAuthoring.localDraft(brief: brief))
        let template = try draft.definition()
        let config = try XCTUnwrap(template.extensionConfig)
        XCTAssertTrue(config.skillNames.isEmpty)
        XCTAssertNil(config.preparationSteps)
        XCTAssertNil(config.githubReview)
        let preview = try AgentExtensionRehearsal(template: template)
        XCTAssertTrue(preview.source.contains("Notion 摘录（手填）"))
        XCTAssertTrue(preview.source.contains("Google Drive 摘录（手填）"))
        XCTAssertTrue(preview.delivery.contains("群提醒草稿"))
        XCTAssertFalse(preview.source.contains("每天整理"))
        XCTAssertEqual(try AgentExtensionRehearsal(template: template), preview)
        XCTAssertNil(AgentExtensionAuthoring.localDraft(brief: brief + "并修改核心权限"))
        XCTAssertNil(AgentExtensionAuthoring.localDraft(brief: String(repeating: " ", count: 4000) + brief))
        let assets = try XCTUnwrap(AgentExtensionAuthoring.localDraft(brief: "帮我核对短剧资产"))
        XCTAssertTrue(try AgentExtensionRehearsal(template: assets.definition()).delivery.contains("道具连续性"))
    }

    func testRehearsalValidatesOrderedEvidenceWithoutReadingExternalData() throws {
        var draft = AgentExtensionDraft.githubReviewExample()
        draft.skillNames = ["审阅"]
        let legacy = try AgentExtensionRehearsal(template: draft.definition())
        XCTAssertTrue(legacy.source.contains("模拟 GitHub"))
        let github = AgentExtensionPreparationStep(kind: .github, label: "代码")
        var docs = AgentExtensionPreparationStep(kind: .mcp, label: "文档")
        docs.resource = .init(endpoint: "https://docs.example.com/mcp", resourceURI: "pack://test/evidence")
        var combine = AgentExtensionPreparationStep(kind: .assemble, label: "汇总")
        combine.upstreamIDs = [docs.id, github.id]
        draft.preparationSteps = [github, docs, combine, .init(kind: .confirm, label: "确认资料")]
        let template = try draft.definition()
        let preview = try AgentExtensionRehearsal(template: template)
        let notices = preview.disclosures.joined(separator: "\n")
        XCTAssertTrue(notices.contains("Hub 技能：审阅"))
        XCTAssertTrue(notices.contains("cyou1314/pack（含差异片段）"))
        XCTAssertTrue(notices.contains("https://docs.example.com/mcp"))
        XCTAssertTrue(notices.contains("pack://test/evidence"))
        let mcpIndex = try XCTUnwrap(preview.source.range(of: "模拟 MCP")).lowerBound
        let gitIndex = try XCTUnwrap(preview.source.range(of: "模拟 GitHub")).lowerBound
        XCTAssertLessThan(mcpIndex, gitIndex)
        XCTAssertTrue(preview.source.contains("未实际确认"))
        var malformed = template
        malformed.extensionConfig?.preparationSteps = [github, combine, docs]
        XCTAssertThrowsError(try AgentExtensionRehearsal(template: malformed))
    }

    func testLegacyFieldAndChoiceAreExercisedWithoutCopyingDefaultsIntoModelSample() throws {
        var draft = AgentExtensionDraft.documentReviewExample()
        draft.inputFields[0].defaultValue = "示例预填值"
        let typed = try AgentExtensionRehearsal(template: draft.definition())
        XCTAssertTrue(typed.source.contains("中文"))
        XCTAssertFalse(typed.source.contains("示例预填值"))
        XCTAssertTrue(typed.disclosures.contains { $0.contains("示例预填值") })
        draft.inputFields = []
        draft.outputSections = []
        let legacy = try AgentExtensionRehearsal(template: draft.definition())
        XCTAssertTrue(legacy.source.contains("任务资料"))
        XCTAssertEqual(legacy.delivery, "模拟结果")
    }

    func testEveryAcknowledgementBelongsToTheReviewedIdentityAndExactVersion() throws {
        let draft = AgentExtensionDraft.documentReviewExample()
        let version = try pin(draft)
        let review = try AgentExtensionReleaseReview(scope: scope, family: version.template.familyKey,
                                                      current: nil, version: version)
        let all = Set(review.acknowledgements.indices)
        XCTAssertGreaterThanOrEqual(all.count, 2)
        XCTAssertTrue(review.canApply(checked: all, scope: scope, current: nil, version: version))
        let ticket = try review.approve(checked: all, scope: scope, current: nil, version: version)
        XCTAssertEqual(ticket.reference, version.id)
        XCTAssertEqual(ticket.scope, scope)
        XCTAssertNil(ticket.current)
        for index in all {
            XCTAssertThrowsError(try review.approve(checked: all.subtracting([index]), scope: scope,
                                                    current: nil, version: version))
        }
        for other in [
            AgentExtensionSubmissionScope(instanceID: scope.instanceID, ownerID: 8, roomID: 11),
            AgentExtensionSubmissionScope(instanceID: scope.instanceID, ownerID: 7, roomID: 12),
            AgentExtensionSubmissionScope(instanceID: String(repeating: "c", count: 32), ownerID: 7, roomID: 11)
        ] {
            XCTAssertFalse(review.canApply(checked: all, scope: other, current: nil, version: version))
        }
        let otherBlob = try pin(draft, "c")
        XCTAssertFalse(review.canApply(checked: all, scope: scope, current: nil, version: otherBlob))
        var changed = draft
        changed.skillNames = ["新技能"]
        let changedDefinition = try pin(changed)
        XCTAssertEqual(changedDefinition.id, version.id)
        XCTAssertFalse(review.canApply(checked: all, scope: scope, current: nil, version: changedDefinition))
    }

    func testDisableAndRollbackRequireTheExactReleasePair() throws {
        let original = try pin(.documentReviewExample())
        let family = original.template.familyKey
        let newer = try pin(.init(from: original.template), "c")
        let next = try pin(.init(from: newer.template), "d")
        let pair = AgentRoomExtension(familyKey: family, activeReference: newer.id,
                                      previousReference: original.id, releaseRevision: 3)
        let stale = AgentRoomExtension(familyKey: family, activeReference: newer.id,
                                       previousReference: next.id, releaseRevision: 4)
        let aba = AgentRoomExtension(familyKey: family, activeReference: newer.id,
                                     previousReference: original.id, releaseRevision: 5)
        let rollback = try AgentExtensionReleaseReview(scope: scope, family: family, current: pair,
                                                        version: original, restoring: true)
        let all = Set(rollback.acknowledgements.indices)
        XCTAssertTrue(rollback.canApply(checked: all, scope: scope, current: pair, version: original))
        XCTAssertThrowsError(try rollback.approve(checked: all, scope: scope, current: stale, version: original))
        XCTAssertThrowsError(try rollback.approve(checked: all, scope: scope, current: aba, version: original))
        XCTAssertThrowsError(try AgentExtensionReleaseReview(scope: scope, family: family,
                                                            current: pair, version: next, restoring: true))
        let stop = try AgentExtensionReleaseReview(scope: scope, family: family, current: pair, version: nil)
        XCTAssertNil(stop.rehearsal)
        XCTAssertFalse(stop.canApply(checked: [], scope: scope, current: pair, version: nil))
        XCTAssertTrue(stop.canApply(checked: [0], scope: scope, current: pair, version: nil))
        XCTAssertThrowsError(try AgentExtensionReleaseReview(scope: scope, family: family, current: nil, version: nil))
    }

    func testSingleRecoverySlotProjectsUpgradeRestoreAndDisableBeforeApproval() throws {
        let original = try pin(.documentReviewExample())
        let family = original.template.familyKey
        let current = try pin(.init(from: original.template), "c")
        let next = try pin(.init(from: current.template), "d")
        let pair = AgentRoomExtension(familyKey: family, activeReference: current.id,
                                      previousReference: original.id, releaseRevision: 2)

        let first = try AgentExtensionReleaseReview(scope: scope, family: family, current: nil, version: original)
        XCTAssertNil(first.recoveryPreview.candidate)
        XCTAssertNil(first.recoveryPreview.warning)
        for target in [next, nil] as [AgentWorkflowVersion?] {
            let review = try AgentExtensionReleaseReview(scope: scope, family: family, current: pair, version: target)
            let preview = review.recoveryPreview
            XCTAssertEqual(preview.candidate, current.id)
            XCTAssertEqual(preview.displaced, original.id)
            XCTAssertTrue(preview.summary.contains("v2 · cccccccc · 仓库 #42"))
            XCTAssertTrue(preview.summary.contains("上方「当前」版本"))
            XCTAssertTrue(preview.summary.contains("重新核对权限"))
            XCTAssertTrue(try XCTUnwrap(preview.warning).contains("v1 · bbbbbbbb · 仓库 #42"))
            XCTAssertThrowsError(try review.approve(checked: [], scope: scope, current: pair, version: target))
        }
        let restore = try AgentExtensionReleaseReview(scope: scope, family: family, current: pair,
                                                       version: original, restoring: true)
        XCTAssertEqual(restore.recoveryPreview.candidate, current.id)
        XCTAssertNil(restore.recoveryPreview.displaced, "The old recovery target becomes active")
        XCTAssertNil(restore.recoveryPreview.warning)
    }

    func testRecoveryAfterDisableDoesNotInventHistoryOrConflateSameVersionPins() throws {
        let original = try pin(.documentReviewExample())
        let family = original.template.familyKey
        let stopped = AgentRoomExtension(familyKey: family, activeReference: nil,
                                         previousReference: original.id, releaseRevision: 2)
        let same = try AgentExtensionReleaseReview(scope: scope, family: family, current: stopped,
                                                    version: original, restoring: true)
        XCTAssertNil(same.recoveryPreview.candidate)
        XCTAssertEqual(same.recoveryPreview.summary, "没有其他版本可直接恢复。")
        XCTAssertNil(same.recoveryPreview.warning)

        let sharedPrefix = String(repeating: "b", count: 39)
        for different in [
            AgentWorkflowVersion(template: original.template, blobSHA: sharedPrefix + "c", repositoryID: 42),
            AgentWorkflowVersion(template: original.template, blobSHA: sharedPrefix + "b", repositoryID: 43)
        ] {
            let switchPin = try AgentExtensionReleaseReview(scope: scope, family: family,
                                                             current: stopped, version: different)
            XCTAssertNotEqual(different.id, original.id)
            XCTAssertEqual(switchPin.recoveryPreview.candidate, original.id)
            XCTAssertTrue(switchPin.recoveryPreview.summary.contains("上方「上次」版本"))
            XCTAssertNil(switchPin.recoveryPreview.warning)
        }
    }

    func testForeignFamilyMalformedPinAndUnscopedHubCannotActivate() throws {
        let original = try pin(.documentReviewExample())
        let other = try pin(.documentReviewExample())
        let family = original.template.familyKey
        let malformed = AgentWorkflowVersion(template: original.template, blobSHA: "not-a-pin")
        let empty = AgentExtensionSubmissionScope(instanceID: "", ownerID: 0, roomID: 11)
        XCTAssertThrowsError(try AgentExtensionReleaseReview(scope: scope, family: family, current: nil, version: other))
        XCTAssertThrowsError(try AgentExtensionReleaseReview(scope: scope, family: family, current: nil, version: malformed))
        XCTAssertThrowsError(try AgentExtensionReleaseReview(scope: empty, family: family, current: nil, version: original))
    }
}
