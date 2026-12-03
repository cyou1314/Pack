import Foundation

/// Reference quote for Ark's published regular online *text token* rates.
/// Explicit CNY units: 1 yuan = 1,000,000 micro-CNY. This is not an invoice,
/// an approved spending policy, or a USD conversion. Never feed this quote
/// into AgentCostLedger's existing USD fields.
struct AgentArkTextQuote: Equatable, Sendable {
    let modelID: String
    let inputTokenUpperBound: Int64
    let maxOutputTokens: Int64
    let inputMicrosCNYPerMillionTokens: Int64
    let outputMicrosCNYPerMillionTokens: Int64
    let textCostUpperBoundMicrosCNY: Int64
    let pricingVersion: String
}

enum AgentArkTextPricing {
    static let sourceURL = "https://docs.volcengine.com/docs/ark/model-pricing?lang=zh"
    static let sourceAsOf = "2026-12-02"
    private static let version = "ark-regular-text-cny-2026-12-02-v1"

    private struct Tier {
        let maxInput: Int64
        let inputRate: Int64
        let outputRate: Int64
    }

    // Snapshot of the regular online inference table, not the discounted
    // low-priority/batch or higher-priced low-latency table. Use decimal K
    // boundaries conservatively. No cache discount or cache storage estimate.
    private static let tiers: [String: [Tier]] = [
        "doubao-seed-2.0-pro": [
            .init(maxInput: 32_000, inputRate: 3_200_000, outputRate: 16_000_000),
            .init(maxInput: 128_000, inputRate: 4_800_000, outputRate: 24_000_000),
            .init(maxInput: 256_000, inputRate: 9_600_000, outputRate: 48_000_000)
        ],
        "doubao-seed-2.0-lite": [
            .init(maxInput: 32_000, inputRate: 600_000, outputRate: 3_600_000),
            .init(maxInput: 128_000, inputRate: 900_000, outputRate: 5_400_000),
            .init(maxInput: 256_000, inputRate: 1_800_000, outputRate: 10_800_000)
        ],
        "doubao-seed-2.0-mini": [
            .init(maxInput: 32_000, inputRate: 200_000, outputRate: 2_000_000),
            .init(maxInput: 128_000, inputRate: 400_000, outputRate: 4_000_000),
            .init(maxInput: 256_000, inputRate: 800_000, outputRate: 8_000_000)
        ],
        "doubao-seed-2.1-pro": [
            .init(maxInput: 1_024_000, inputRate: 6_000_000, outputRate: 30_000_000)
        ],
        "doubao-seed-2.1-lite": [
            .init(maxInput: 1_024_000, inputRate: 800_000, outputRate: 2_700_000)
        ],
        "doubao-seed-2.1-turbo": [
            .init(maxInput: 256_000, inputRate: 3_000_000, outputRate: 15_000_000)
        ]
    ]

    /// Exact published model name only. Endpoint aliases, fine-tunes and
    /// unknown versions must not inherit a price by substring/prefix. The
    /// caller still needs independent proof of the deployed model identity,
    /// actual service tier, cache policy and a currency-aware spending grant.
    static func quote(modelID: String, inputTokenUpperBound: Int64,
                      maxOutputTokens: Int64) throws -> AgentArkTextQuote {
        guard inputTokenUpperBound >= 0, maxOutputTokens > 0 else {
            throw AgentCostBudgetError.invalidUsage
        }
        guard let modelTiers = tiers[modelID] else {
            throw AgentCostBudgetError.pricingUnavailable(providerID: "volcengine", modelID: modelID)
        }
        guard let tier = modelTiers.first(where: { inputTokenUpperBound <= $0.maxInput }) else {
            throw AgentCostBudgetError.pricingContextUnsupported
        }
        let input = try roundedCost(tokens: inputTokenUpperBound, rate: tier.inputRate)
        let output = try roundedCost(tokens: maxOutputTokens, rate: tier.outputRate)
        let total = input.addingReportingOverflow(output)
        guard !total.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        return AgentArkTextQuote(modelID: modelID, inputTokenUpperBound: inputTokenUpperBound,
            maxOutputTokens: maxOutputTokens, inputMicrosCNYPerMillionTokens: tier.inputRate,
            outputMicrosCNYPerMillionTokens: tier.outputRate,
            textCostUpperBoundMicrosCNY: total.partialValue, pricingVersion: version)
    }

    private static func roundedCost(tokens: Int64, rate: Int64) throws -> Int64 {
        let product = tokens.multipliedReportingOverflow(by: rate)
        guard !product.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        let amount = product.partialValue
        return amount / 1_000_000 + (amount % 1_000_000 == 0 ? 0 : 1)
    }
}
