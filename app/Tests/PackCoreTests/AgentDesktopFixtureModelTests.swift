#if DEBUG
import Foundation
import XCTest
@testable import PackCore

final class AgentDesktopFixtureModelTests: XCTestCase {
    @MainActor
    private func fixture() throws -> (AgentDesktopFixtureModel, URL) {
        guard let path = ProcessInfo.processInfo.environment["PACK_DESKTOP_FIXTURE_TEST_NODE"],
              path.hasPrefix("/") else {
            if ProcessInfo.processInfo.environment["CI"] == "true" {
                XCTFail("CI must provision Node for the App fixture test")
                throw CocoaError(.fileNoSuchFile)
            }
            throw XCTSkip("Set PACK_DESKTOP_FIXTURE_TEST_NODE to an absolute Node 22 executable")
        }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pack-swift-fixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let model = AgentDesktopFixtureModel(configuration: .init(node: URL(fileURLWithPath: path),
            script: repo.appendingPathComponent("runtime/computer-use/app-fixture.mjs"), root: root))
        return (model, root)
    }

    @MainActor
    private func wait(_ model: AgentDesktopFixtureModel, stage: String,
                      _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() && Date() < deadline && model.phase != "recovery_required" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard predicate() else {
            XCTFail("App fixture failed at \(stage): phase=\(model.phase), inFlight=\(model.inFlight), observed=\(model.observed), diagnostic=\(model.message)")
            throw CocoaError(.fileReadUnknown)
        }
    }

    @MainActor
    func testDisabledFixtureCannotStart() {
        let model = AgentDesktopFixtureModel(configuration: nil)
        model.startConfirmed()
        XCTAssertFalse(model.canStart)
        XCTAssertFalse(model.canObserve)
        XCTAssertEqual(model.phase, "idle")
    }

    @MainActor
    func testExplicitApprovalObservationAndStopViaRealChildProcess() async throws {
        let (model, root) = try fixture()
        defer {
            model.stop()
            if model.phase == "idle" { try? FileManager.default.removeItem(at: root) }
        }
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.canObserve)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        // Same trusted method called by the actual SwiftUI confirmation.
        model.startConfirmed()
        try await wait(model, stage: "authorization") { model.canObserve }
        model.observe()
        try await wait(model, stage: "observation") { model.observed && !model.inFlight }
        model.stop()
        XCTAssertFalse(model.canObserve)
        XCTAssertFalse(model.canStart)
        model.observe() // a late request must not reach the child
        try await wait(model, stage: "stop and process exit") { model.canStart }
        XCTAssertEqual(model.phase, "idle")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testPipeReceivesShortStatusBeforeChildExit() async throws {
        let (model, root) = try fixture()
        defer {
            model.stop()
            if model.phase == "idle" { try? FileManager.default.removeItem(at: root) }
        }
        model.startConfirmed()
        // A single short active receipt must arrive while the child is alive,
        // not only after a full pipe buffer or EOF.
        try await wait(model, stage: "short live status receipt") { model.canObserve }
        XCTAssertFalse(model.canStart)
        model.stop()
        try await wait(model, stage: "confirmed exit") { model.canStart }
    }

    @MainActor
    func testImmediateStopCannotAdmitLateAuthorization() async throws {
        let (model, root) = try fixture()
        defer {
            model.stop()
            if model.phase == "idle" { try? FileManager.default.removeItem(at: root) }
        }
        model.startConfirmed()
        model.stop()
        XCTAssertFalse(model.canObserve)
        XCTAssertFalse(model.canStart)
        try await wait(model, stage: "stop and process exit") { model.canStart }
        XCTAssertFalse(model.observed)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
#endif
