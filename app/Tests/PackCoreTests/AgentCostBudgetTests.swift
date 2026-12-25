import XCTest
@testable import PackCore

final class AgentCostBudgetTests: XCTestCase {
    func testPricingCatalogUsesExactProviderAndModelIDs() {
        let openAI = AgentModelPricingCatalog.lookup(
            providerID: "openai", modelID: "gpt-6.2-sol", on: "2026-12-01")
        XCTAssertEqual(openAI?.inputMicrosUSDPerMillionTokens, 2_000_000)
        XCTAssertEqual(openAI?.outputMicrosUSDPerMillionTokens, 10_000_000)

        let wrongProvider = AgentModelPricingCatalog.lookup(
            providerID: "gemini-api", modelID: "gpt-6.2-sol", on: "2026-12-01")
        XCTAssertNil(wrongProvider)

        let unknownModel = AgentModelPricingCatalog.lookup(
            providerID: "openai", modelID: "unlisted-model", on: "2026-12-01")
        XCTAssertNil(unknownModel)
    }

    func testPricingCatalogAppliesEffectiveDateBoundary() {
        let december = AgentModelPricingCatalog.lookup(
            providerID: "gemini-api", modelID: "gemini-3.8-flash", on: "2026-12-31")
        let january = AgentModelPricingCatalog.lookup(
            providerID: "gemini-api", modelID: "gemini-3.8-flash", on: "2027-01-01")

        XCTAssertEqual(december?.inputMicrosUSDPerMillionTokens, 750_000)
        XCTAssertEqual(december?.outputMicrosUSDPerMillionTokens, 3_750_000)
        XCTAssertEqual(january?.inputMicrosUSDPerMillionTokens, 1_500_000)
        XCTAssertEqual(january?.outputMicrosUSDPerMillionTokens, 7_500_000)
    }

    func testGeminiArgonPriceChangeIsAppliedOnDecemberFirst() {
        let november = AgentModelPricingCatalog.lookup(
            providerID: "gemini-api", modelID: "gemini-4-argon", on: "2026-11-30")
        let december = AgentModelPricingCatalog.lookup(
            providerID: "gemini-api", modelID: "gemini-4-argon", on: "2026-12-01")

        XCTAssertEqual(november?.inputMicrosUSDPerMillionTokens, 2_000_000)
        XCTAssertEqual(november?.outputMicrosUSDPerMillionTokens, 10_000_000)
        XCTAssertEqual(december?.inputMicrosUSDPerMillionTokens, 4_000_000)
        XCTAssertEqual(december?.outputMicrosUSDPerMillionTokens, 20_000_000)
    }

    func testEstimateReservesSafetyMarginAndHonorsRequestLimit() throws {
        let pricing = try XCTUnwrap(AgentModelPricingCatalog.lookup(
            providerID: "openai", modelID: "gpt-6.2-astra", on: "2026-12-01"))
        let policy = AgentBudgetPolicy.conservativeDefault
        let estimate = try AgentCostCalculator.estimate(
            inputTokenUpperBound: 1_000,
            maxOutputTokens: 1_000,
            pricing: pricing,
            policy: policy)

        XCTAssertEqual(estimate.estimatedMicrosUSD, 48_000)
        XCTAssertEqual(estimate.reservedMicrosUSD, 72_000)
        XCTAssertEqual(estimate.pricingVersion, pricing.pricingVersion)

        let tightPolicy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 50_000,
            maxRunMicrosUSD: 500_000,
            safetyMarginBasisPoints: 15_000)
        XCTAssertThrowsError(try AgentCostCalculator.estimate(
            inputTokenUpperBound: 1_000,
            maxOutputTokens: 1_000,
            pricing: pricing,
            policy: tightPolicy)) { error in
                XCTAssertEqual(
                    error as? AgentCostBudgetError,
                    .requestBudgetExceeded(
                        estimatedMicrosUSD: 72_000,
                        limitMicrosUSD: 50_000))
            }
    }

    func testActualCostUsesProviderReportedUsageAndRoundsUp() throws {
        let pricing = try XCTUnwrap(AgentModelPricingCatalog.lookup(
            providerID: "openai", modelID: "gpt-6.2-sol", on: "2026-12-01"))
        let cost = try AgentCostCalculator.actualCost(
            inputTokens: 1_000,
            outputTokens: 1_000,
            pricing: pricing)
        XCTAssertEqual(cost, 12_000)
    }

    func testInputTokenUpperBoundIncludesMessageFraming() throws {
        let messages = [
            AgentChatMessage(role: .user, text: "你好"),
            AgentChatMessage(role: .assistant, text: "Hello")
        ]
        let upperBound = try AgentCostCalculator.inputTokenUpperBound(messages: messages)
        let textBytes = Int64("你好".utf8.count + "Hello".utf8.count)
        XCTAssertEqual(upperBound, textBytes + 2 * 32 + 256)
    }
}
