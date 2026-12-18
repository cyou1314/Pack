import Darwin
import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

/// The companion disposable Hub runner owns the listener and the private bootstrap file.
final class AgentExtensionHubReceiptIntegrationTests: XCTestCase {
    private struct Bootstrap: Decodable {
        let port: Int
        let room: Int
        let ownerToken: String
    }
    private enum FixtureFailure: Error { case invalidBootstrap, unexpectedReadback, needsReconciliation }

    func testLocalHubRollbackWithMissingReceiptRequiresFreshReadback() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PACK_RUN_SWIFT_ROLLBACK_RECEIPT_FIXTURE"] == "1" else {
            throw XCTSkip("Requires an explicitly armed disposable loopback Hub fixture")
        }
        guard let path = env["PACK_SWIFT_ROLLBACK_BOOTSTRAP"], path.hasPrefix("/") else {
            throw FixtureFailure.invalidBootstrap
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FixtureFailure.invalidBootstrap }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_mode & 0o777) == 0o600, info.st_uid == getuid(),
              info.st_nlink == 1, (1..<4096).contains(info.st_size),
              let data = try handle.read(upToCount: 4096),
              data.count == Int(info.st_size) else { throw FixtureFailure.invalidBootstrap }
        // Do not attach decoder errors or unredacted HTTP details to XCTest logs.
        guard let input = try? JSONDecoder().decode(Bootstrap.self, from: data),
              (1024...65535).contains(input.port), input.room > 0,
              input.ownerToken.hasPrefix("pk-mem-") else {
            throw FixtureFailure.invalidBootstrap
        }
        let config = PackConfig(hubUrl: "http://127.0.0.1:\(input.port)/mcp",
                                token: input.ownerToken, ownerToken: nil)
        let client = HubClient(cfg: config, canonicalCollaboration: true)
        let (initial, scope) = try await client.scopedRoomExtensions(roomID: input.room, requireReleaseChecks: true)
        XCTAssertTrue(initial.isEmpty)
        let template = try AgentExtensionDraft.documentReviewExample().definition()
        let first = AgentWorkflowVersion(template: template, blobSHA: String(repeating: "a", count: 40), repositoryID: 42)
        let second = AgentWorkflowVersion(template: template, blobSHA: String(repeating: "b", count: 40), repositoryID: 42)
        let family = template.familyKey

        func makeChange(_ current: AgentRoomExtension?, _ version: AgentWorkflowVersion,
                        restoring: Bool = false) async throws -> (AgentExtensionReleaseReview,
                                                                    AgentExtensionReleaseTicket,
                                                                    HubClient.ExtensionReleaseProof) {
            let review = try AgentExtensionReleaseReview(scope: scope, family: family, current: current,
                                                         version: version, restoring: restoring)
            let ticket = try review.approve(checked: Set(review.acknowledgements.indices), scope: scope,
                                            current: current, version: version)
            let proof = try await client.prepareRoomExtension(review)
            return (review, ticket, proof)
        }
        let (_, firstTicket, firstProof) = try await makeChange(nil, first)
        let activeFirst = try await client.setRoomExtension(firstTicket, proof: firstProof)
        let (_, secondTicket, secondProof) = try await makeChange(activeFirst, second)
        let activeSecond = try await client.setRoomExtension(secondTicket, proof: secondProof)
        let (oldReview, rollbackTicket, rollbackProof) = try await makeChange(activeSecond, first, restoring: true)

        var readback = AgentExtensionRoomReadback()
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [activeSecond]))
        readback.beginWrite()
        do {
            _ = try await client.setRoomExtension(rollbackTicket, proof: rollbackProof)
            XCTFail("The fixture must omit the rollback success result")
            return
        } catch {
            guard String(describing: error).contains("reconcile before retry") else {
                throw FixtureFailure.needsReconciliation
            }
        }
        XCTAssertFalse(readback.summary(current: scope, family: family).canManage)

        // This models reconstruction of client and readback values, not the Pack UI or process lifecycle.
        let reopened = HubClient(cfg: config, canonicalCollaboration: true)
        var fresh = AgentExtensionRoomReadback()
        XCTAssertFalse(fresh.summary(current: scope, family: family).canManage)
        let (list, currentScope) = try await reopened.scopedRoomExtensions(roomID: input.room, requireReleaseChecks: true)
        guard let exact = list.first(where: { $0.familyKey == family }) else {
            throw FixtureFailure.unexpectedReadback
        }
        XCTAssertEqual(currentScope, scope)
        XCTAssertEqual(exact.activeReference, first.id)
        XCTAssertEqual(exact.previousReference, second.id)
        XCTAssertEqual(exact.releaseRevision, (activeSecond.releaseRevision ?? -1) + 1)
        XCTAssertTrue(fresh.acceptMatchedObservation(currentScope, current: scope, releases: list))
        XCTAssertTrue(fresh.summary(current: scope, family: family).canManage)
        XCTAssertThrowsError(try oldReview.approve(checked: Set(oldReview.acknowledgements.indices), scope: scope,
                                                   current: exact, version: first))
        // No-repeat and audit counts must be asserted by the companion test Hub after xctest exits.
    }
}
