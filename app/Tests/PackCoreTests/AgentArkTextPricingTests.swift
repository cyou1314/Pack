import XCTest
@testable import PackCore

final class AgentArkTextPricingTests: XCTestCase {
    func testRegularTierTransitionsApplyToWholeRequest() throws {
        let model = "doubao-seed-2.0-pro"
        let low = try AgentArkTextPricing.quote(modelID: model, inputTokenUpperBound: 32_000, maxOutputTokens: 1_000)
        let middle = try AgentArkTextPricing.quote(modelID: model, inputTokenUpperBound: 32_001, maxOutputTokens: 1_000)
        let upper = try AgentArkTextPricing.quote(modelID: model, inputTokenUpperBound: 128_001, maxOutputTokens: 1_000)
        XCTAssertEqual(low.textCostUpperBoundMicrosCNY, 118_400)
        XCTAssertEqual(middle.textCostUpperBoundMicrosCNY, 177_605)
        XCTAssertEqual(upper.textCostUpperBoundMicrosCNY, 1_276_810)
        XCTAssertEqual(try AgentArkTextPricing.quote(modelID: model, inputTokenUpperBound: 128_000,
            maxOutputTokens: 1_000).outputMicrosCNYPerMillionTokens, 24_000_000)
        XCTAssertEqual(try AgentArkTextPricing.quote(modelID: model, inputTokenUpperBound: 256_000,
            maxOutputTokens: 1_000).outputMicrosCNYPerMillionTokens, 48_000_000)
    }

    func testCNYUnitsAndRounding() throws {
        let q = try AgentArkTextPricing.quote(modelID: "doubao-seed-2.0-mini",
            inputTokenUpperBound: 1, maxOutputTokens: 1)
        XCTAssertEqual(q.textCostUpperBoundMicrosCNY, 3)
        let flat = try AgentArkTextPricing.quote(modelID: "doubao-seed-2.1-lite",
            inputTokenUpperBound: 1_000_000, maxOutputTokens: 1_000)
        XCTAssertEqual(flat.textCostUpperBoundMicrosCNY, 802_700)
        XCTAssertEqual(flat.pricingVersion, "ark-regular-text-cny-2026-12-02-v1")
    }

    func testUnknownAliasesAndUnpricedContextFailClosed() {
        for model in ["ep-test", "doubao-seed-2.0-pro-extra", "DOUBAO-SEED-2.0-PRO"] {
            XCTAssertThrowsError(try AgentArkTextPricing.quote(modelID: model,
                inputTokenUpperBound: 1, maxOutputTokens: 1)) {
                XCTAssertEqual($0 as? AgentCostBudgetError,
                    .pricingUnavailable(providerID: "volcengine", modelID: model))
            }
        }
        XCTAssertThrowsError(try AgentArkTextPricing.quote(modelID: "doubao-seed-2.0-pro",
            inputTokenUpperBound: 256_001, maxOutputTokens: 1)) {
            XCTAssertEqual($0 as? AgentCostBudgetError, .pricingContextUnsupported)
        }
    }

    func testInvalidCountsAndArithmeticOverflow() {
        XCTAssertThrowsError(try AgentArkTextPricing.quote(modelID: "doubao-seed-2.0-pro",
            inputTokenUpperBound: -1, maxOutputTokens: 1)) {
            XCTAssertEqual($0 as? AgentCostBudgetError, .invalidUsage)
        }
        XCTAssertThrowsError(try AgentArkTextPricing.quote(modelID: "doubao-seed-2.0-pro",
            inputTokenUpperBound: 1, maxOutputTokens: 0)) {
            XCTAssertEqual($0 as? AgentCostBudgetError, .invalidUsage)
        }
        XCTAssertThrowsError(try AgentArkTextPricing.quote(modelID: "doubao-seed-2.0-pro",
            inputTokenUpperBound: 1, maxOutputTokens: Int64.max)) {
            XCTAssertEqual($0 as? AgentCostBudgetError, .arithmeticOverflow)
        }
    }
}
