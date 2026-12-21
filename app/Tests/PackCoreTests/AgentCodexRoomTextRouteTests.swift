#if DEBUG
import Foundation
import XCTest
import PackCore
@testable import PackApp

final class AgentCodexRoomTextRouteTests: XCTestCase {
    private func profile(provider: String = "codex") -> AgentProfile {
        let id = UUID()
        return AgentProfile(id: id, providerID: provider, displayName: "本机合成配置", mode: .nativeAccount,
                            credentialReference: .forProfile(id: id, mode: .nativeAccount),
                            contextBoundary: .providerAccount, memoryBoundary: .providerManaged,
                            enabledCapabilities: [])
    }

    @MainActor
    private func room(_ id: Int, generation: Int = 1) -> AgentRoomReplyTarget {
        AgentRoomReplyTarget(roomID: id, room: "fixture-\(id)", hubURL: PackTrialLaunch.hubURL,
                             clientGeneration: 1, roomGeneration: generation)
    }

    /// The owned local process echoes stdin. No shell, credentials, Codex or network.
    private func echo(_ input: String) throws -> String {
        let child = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.arguments = []
        child.environment = [:]
        child.standardInput = inputPipe
        child.standardOutput = outputPipe
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            try? inputPipe.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        try inputPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try inputPipe.fileHandleForWriting.close()
        let data = try XCTUnwrap(outputPipe.fileHandleForReading.readToEnd())
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    @MainActor
    func testDisabledWithoutInjectedRunner() {
        XCTAssertNil(AppState().makeCodexRoomTextRoute(model: AgentManagementModel()))
    }

    @MainActor
    func testOwnedFixtureRepliesOnlyToReviewedOriginalRoom() async throws {
        let binding = profile()
        let original = room(7)
        var transport: [AgentCodexRoomTextRoute.Input] = []
        var sent: [AgentRoomReplyTarget] = []
        let route = AgentCodexRoomTextRoute(profileForID: { $0 == binding.id ? binding : nil },
            currentRoom: { original }, runner: { input in
                transport.append(input)
                return try self.echo(input.text)
            }, publish: { publication, target in
                XCTAssertTrue(publication.body.contains("普通合成文本"))
                sent.append(target)
                return .published(1)
            })
        let preview = try await route.prepare(profileID: binding.id, text: "普通合成文本")
        XCTAssertEqual(preview.profileID, binding.id)
        XCTAssertTrue(preview.profileLabel.contains("Codex"))
        XCTAssertEqual(preview.target, original)
        XCTAssertEqual(transport, [.init(profileID: binding.id, text: "普通合成文本")])
        XCTAssertTrue(sent.isEmpty)
        let first = await route.confirm(previewID: preview.id)
        XCTAssertEqual(first, .published(1))
        let second = await route.confirm(previewID: preview.id)
        guard case .notSent = second else { return XCTFail("Approval must be consumed") }
        XCTAssertEqual(sent, [original])
    }

    @MainActor
    func testRoomChangeCancellationAndNonCodexBindingDoNotPublish() async throws {
        let binding = profile()
        let other = profile(provider: "doubao")
        let original = room(7)
        var roomNow = original
        var invocations = 0
        let route = AgentCodexRoomTextRoute(profileForID: { $0 == binding.id ? binding : other },
            currentRoom: { roomNow }, runner: { input in
                invocations += 1
                return input.text
            }, publish: { _, _ in XCTFail("Stale or cancelled preview sent"); return .uncertain })
        do {
            _ = try await route.prepare(profileID: other.id, text: "fixture")
            XCTFail("Wrong provider accepted")
        } catch AgentCodexRoomTextRoute.Refusal.invalidBinding {}
        XCTAssertEqual(invocations, 0)
        let preview = try await route.prepare(profileID: binding.id, text: "fixture")
        roomNow = room(7, generation: 2)
        let stale = await route.confirm(previewID: preview.id)
        guard case .notSent = stale else { return XCTFail("Changed room generation accepted") }
        let cancelled = try await route.prepare(profileID: binding.id, text: "fixture")
        route.cancel()
        let cancelledResult = await route.confirm(previewID: cancelled.id)
        guard case .notSent = cancelledResult else { return XCTFail("Cancelled preview accepted") }
    }
}
#endif
