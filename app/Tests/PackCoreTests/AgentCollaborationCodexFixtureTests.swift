#if DEBUG
import Foundation
import XCTest
import PackCore
@testable import PackApp

final class AgentCollaborationCodexFixtureTests: XCTestCase {
    private let target = AgentRoomReplyTarget(roomID: 7, room: "fixture",
        hubURL: "http://127.0.0.1:8794/mcp", clientGeneration: 2, roomGeneration: 3)

    @MainActor
    func testUserSelectionExecutionPreviewAndSingleOriginalRoomConfirmation() async throws {
        var published: [(AgentReplyPublication, AgentRoomReplyTarget)] = []
        let fixture = AgentCollaborationCodexFixture(room: target, currentRoom: { self.target },
            publish: { publication, target in
                published.append((publication, target))
                return .published(1)
            })
        fixture.select(taskID: 9999)
        fixture.executeSelectedTask()
        XCTAssertTrue(fixture.transport.methods.isEmpty)
        fixture.select(taskID: AgentCollaborationCodexFixture.taskID)
        XCTAssertTrue(fixture.transport.methods.isEmpty)
        fixture.executeSelectedTask()
        fixture.executeSelectedTask()
        XCTAssertEqual(fixture.transport.methods, ["thread/start", "turn/start"])
        let preview = try XCTUnwrap(fixture.preview)
        XCTAssertEqual(preview.room, target)
        XCTAssertTrue(preview.publication.body.contains("协作任务合成回复"))
        XCTAssertTrue(preview.publication.body.contains("本机模拟"))
        XCTAssertFalse(preview.publication.body.contains("原生账号"))
        XCTAssertTrue(published.isEmpty)
        let result = await fixture.confirm(preview.id)
        XCTAssertEqual(result, .published(1))
        let duplicate = await fixture.confirm(preview.id)
        guard case .notSent = duplicate else { return XCTFail("Repeated confirmation") }
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(published.first?.0, preview.publication)
        XCTAssertEqual(published.first?.1, target)
    }

    @MainActor
    func testMissingFixtureScopePreventsSelectionAndExecution() {
        let fixture = AgentCollaborationCodexFixture(room: target, currentRoom: { nil },
            publish: { _, _ in XCTFail("Unexpected publish"); return .uncertain })
        fixture.select(taskID: AgentCollaborationCodexFixture.taskID)
        fixture.executeSelectedTask()
        XCTAssertFalse(fixture.selected)
        XCTAssertTrue(fixture.transport.methods.isEmpty)
        XCTAssertNil(fixture.preview)
    }

    @MainActor
    func testChangedRoomAndDismissalDiscardReview() async throws {
        for dismiss in [false, true] {
            var current: AgentRoomReplyTarget? = target
            let fixture = AgentCollaborationCodexFixture(room: target, currentRoom: { current },
                publish: { _, _ in XCTFail("Unexpected publish"); return .uncertain })
            fixture.select(taskID: AgentCollaborationCodexFixture.taskID)
            fixture.executeSelectedTask()
            let preview = try XCTUnwrap(fixture.preview)
            if dismiss { fixture.cancel() }
            else {
                current = AgentRoomReplyTarget(roomID: 7, room: "fixture",
                    hubURL: target.hubURL, clientGeneration: 2, roomGeneration: 4)
            }
            XCTAssertFalse(fixture.canConfirm(preview.id))
            let result = await fixture.confirm(preview.id)
            guard case .notSent = result else { return XCTFail("Stale confirmation") }
            XCTAssertNil(fixture.preview)
        }
    }

    @MainActor
    func testUncertainSimulatedPublicationDoesNotRetry() async throws {
        var attempts = 0
        let fixture = AgentCollaborationCodexFixture(room: target, currentRoom: { self.target },
            publish: { _, _ in attempts += 1; return .uncertain })
        fixture.select(taskID: AgentCollaborationCodexFixture.taskID)
        fixture.executeSelectedTask()
        let preview = try XCTUnwrap(fixture.preview)
        let unknown = await fixture.confirm(preview.id)
        XCTAssertEqual(unknown, .uncertain)
        _ = await fixture.confirm(preview.id)
        XCTAssertEqual(attempts, 1)
    }
}
#endif
