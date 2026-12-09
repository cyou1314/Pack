import Foundation
import XCTest
@testable import PackCore

enum PricingCatalogFixture {
    private struct Document: Encodable {
        let schemaVersion = 1
        let revision: Int
        let rates: [AgentModelPricing]
    }

    static func rate(input: Int64 = 2_000_000, output: Int64 = 10_000_000,
                     start: String = "2026-12-01", end: String? = nil,
                     source: String = "https://developers.openai.com/api/docs/pricing") throws -> AgentModelPricing {
        try AgentModelPricing(providerID: "openai", modelID: "gpt-6.2-sol",
            inputMicrosUSDPerMillionTokens: input, outputMicrosUSDPerMillionTokens: output,
            pricingVersion: "fixture", effectiveFrom: start, effectiveUntil: end, sourceURL: source)
    }

    static func object(revision: Int, rates: [AgentModelPricing]) throws -> AgentPricingCatalogObject {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Document(revision: revision, rates: rates))
        return .init(sha: AgentWorkflowCatalog.gitBlobSHA(bytes), bytes: bytes)
    }

    static func envelope(_ candidate: AgentPricingCatalogObject) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "sha": candidate.sha, "size": candidate.bytes.count, "encoding": "base64",
            "content": candidate.bytes.base64EncodedString()
        ])
    }
}

final class AgentPricingDirectoryTests: XCTestCase {
    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    func testPreviewAndRollbackDoNotSilentlyChangeRates() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let second = try PricingCatalogFixture.object(revision: 2,
            rates: [PricingCatalogFixture.rate(input: 4_000_000)])
        let response = try PricingCatalogFixture.envelope(second)
        let catalog = try AgentPricingDirectory(directory: directory, fetch: { response })
        let pending = try await catalog.checkForUpdate()
        let prior = await catalog.selection()
        XCTAssertNil(prior.release, "preview must not activate the fetched rates")
        XCTAssertEqual(pending.gitObject, second.sha)
        XCTAssertEqual(pending.rates.first?.pricingVersion, "github-r2/fixture")
        try await catalog.apply(pending)
        let reopened = try AgentPricingDirectory(directory: directory, fetch: { response })
        let applied = await reopened.selection()
        XCTAssertEqual(applied.release, pending)
        XCTAssertTrue(applied.canRollback)
        try await reopened.rollback()
        let resting = try AgentPricingDirectory(directory: directory, fetch: { response })
        let restored = await resting.selection()
        XCTAssertNil(restored.release)
        XCTAssertFalse(restored.canRollback)
        let rates = await resting.rates()
        XCTAssertEqual(rates, AgentModelPricingCatalog.standard)

        for row in [(1, Int64(9_000_000)), (2, Int64(9_000_000))] {
            let stale = try AgentPricingRelease(object: PricingCatalogFixture.object(
                revision: row.0, rates: [PricingCatalogFixture.rate(input: row.1)]))
            do {
                try await resting.apply(stale)
                XCTFail("A rollback must not authorize a stale or changed catalog object")
            } catch AgentPricingDirectoryError.staleRevision {}
        }
        try await resting.apply(pending)
        let reapplied = await resting.selection()
        XCTAssertEqual(reapplied.release, pending)
    }

    func testRejectsOverlappingDatesBadSourceAndSubstitutedObjects() throws {
        let good = try PricingCatalogFixture.rate()
        let later = try PricingCatalogFixture.rate(start: "2027-01-01")
        let wrongSource = try PricingCatalogFixture.rate(source: "https://example.com/pricing")
        let signed = try PricingCatalogFixture.object(revision: 1, rates: [good])
        XCTAssertThrowsError(try PricingCatalogFixture.rate(start: "2026-02-31"))
        XCTAssertThrowsError(try AgentPricingRelease(object: PricingCatalogFixture.object(
            revision: 2, rates: [good, later])))
        XCTAssertThrowsError(try AgentPricingRelease(object: PricingCatalogFixture.object(
            revision: 3, rates: [wrongSource])))
        XCTAssertThrowsError(try AgentPricingRelease(object: .init(sha: signed.sha, bytes: signed.bytes + Data([32]))))
        let ending = try PricingCatalogFixture.rate(end: "2027-01-01")
        let versioned = try AgentPricingRelease(object: PricingCatalogFixture.object(revision: 4, rates: [ending, later]))
        let december = AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol",
            in: versioned.rates, on: "2026-12-31")
        let january = AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol",
            in: versioned.rates, on: "2027-01-01")
        XCTAssertEqual(december?.effectiveUntil, "2027-01-01")
        XCTAssertEqual(january?.effectiveFrom, "2027-01-01")
    }
}
