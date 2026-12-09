import Foundation

public struct AgentModelPricing: Codable, Equatable, Sendable {
    public let providerID: String
    public let modelID: String
    /// USD × 1,000,000 per 1,000,000 input tokens.
    public let inputMicrosUSDPerMillionTokens: Int64
    /// USD × 1,000,000 per 1,000,000 output tokens.
    public let outputMicrosUSDPerMillionTokens: Int64
    public let pricingVersion: String
    /// ISO-8601 calendar date, inclusive.
    public let effectiveFrom: String
    /// ISO-8601 calendar date, exclusive. Nil means no published end date.
    public let effectiveUntil: String?
    public let sourceURL: String

    public init(providerID: String, modelID: String,
                inputMicrosUSDPerMillionTokens: Int64,
                outputMicrosUSDPerMillionTokens: Int64,
                pricingVersion: String, effectiveFrom: String,
                effectiveUntil: String? = nil, sourceURL: String) throws {
        guard !providerID.isEmpty, !modelID.isEmpty,
              inputMicrosUSDPerMillionTokens >= 0,
              outputMicrosUSDPerMillionTokens >= 0,
              !pricingVersion.isEmpty, Self.validDate(effectiveFrom),
              effectiveUntil.map(Self.validDate) ?? true,
              effectiveUntil.map({ $0 > effectiveFrom }) ?? true,
              let url = URL(string: sourceURL), url.scheme == "https",
              url.host != nil else {
            throw AgentCostBudgetError.invalidPricing
        }
        self.providerID = providerID
        self.modelID = modelID
        self.inputMicrosUSDPerMillionTokens = inputMicrosUSDPerMillionTokens
        self.outputMicrosUSDPerMillionTokens = outputMicrosUSDPerMillionTokens
        self.pricingVersion = pricingVersion
        self.effectiveFrom = effectiveFrom
        self.effectiveUntil = effectiveUntil
        self.sourceURL = sourceURL
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, modelID, inputMicrosUSDPerMillionTokens, outputMicrosUSDPerMillionTokens
        case pricingVersion, effectiveFrom, effectiveUntil, sourceURL
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(providerID: values.decode(String.self, forKey: .providerID),
            modelID: values.decode(String.self, forKey: .modelID),
            inputMicrosUSDPerMillionTokens: values.decode(Int64.self, forKey: .inputMicrosUSDPerMillionTokens),
            outputMicrosUSDPerMillionTokens: values.decode(Int64.self, forKey: .outputMicrosUSDPerMillionTokens),
            pricingVersion: values.decode(String.self, forKey: .pricingVersion),
            effectiveFrom: values.decode(String.self, forKey: .effectiveFrom),
            effectiveUntil: values.decodeIfPresent(String.self, forKey: .effectiveUntil),
            sourceURL: values.decode(String.self, forKey: .sourceURL))
    }

    fileprivate func isEffective(on date: String) -> Bool {
        effectiveFrom <= date && (effectiveUntil.map { date < $0 } ?? true)
    }

    private static func validDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10,
              bytes[4] == 45, bytes[7] == 45,
              [0, 1, 2, 3, 5, 6, 8, 9].allSatisfy({ (48...57).contains(bytes[$0]) }) else {
            return false
        }
        let parts = value.split(separator: "-")
        guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
              let day = Int(parts[2]), year > 0 else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let wanted = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: wanted) else { return false }
        let actual = calendar.dateComponents([.year, .month, .day], from: date)
        return actual.year == year && actual.month == month && actual.day == day
    }
}

public enum AgentModelPricingCatalog {
    public static let sourceAsOf = "2026-12-01"

    public static let standard: [AgentModelPricing] = [
        try! AgentModelPricing(
            providerID: "openai", modelID: "gpt-6.2-astra",
            inputMicrosUSDPerMillionTokens: 8_000_000,
            outputMicrosUSDPerMillionTokens: 40_000_000,
            pricingVersion: "openai-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://developers.openai.com/api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "openai", modelID: "gpt-6.2-sol",
            inputMicrosUSDPerMillionTokens: 2_000_000,
            outputMicrosUSDPerMillionTokens: 10_000_000,
            pricingVersion: "openai-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://developers.openai.com/api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "openai", modelID: "gpt-6-astra",
            inputMicrosUSDPerMillionTokens: 10_000_000,
            outputMicrosUSDPerMillionTokens: 50_000_000,
            pricingVersion: "openai-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://developers.openai.com/api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "openai", modelID: "gpt-6.1-sol",
            inputMicrosUSDPerMillionTokens: 2_000_000,
            outputMicrosUSDPerMillionTokens: 10_000_000,
            pricingVersion: "openai-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://developers.openai.com/api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "gemini-api", modelID: "gemini-4-carbon",
            inputMicrosUSDPerMillionTokens: 4_000_000,
            outputMicrosUSDPerMillionTokens: 20_000_000,
            pricingVersion: "gemini-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://ai.google.dev/gemini-api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "gemini-api", modelID: "gemini-4-argon",
            inputMicrosUSDPerMillionTokens: 2_000_000,
            outputMicrosUSDPerMillionTokens: 10_000_000,
            pricingVersion: "gemini-standard-through-2026-11-30-v1",
            effectiveFrom: "2026-01-01",
            effectiveUntil: "2026-12-01",
            sourceURL: "https://ai.google.dev/gemini-api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "gemini-api", modelID: "gemini-4-argon",
            inputMicrosUSDPerMillionTokens: 4_000_000,
            outputMicrosUSDPerMillionTokens: 20_000_000,
            pricingVersion: "gemini-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            sourceURL: "https://ai.google.dev/gemini-api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "gemini-api", modelID: "gemini-3.8-flash",
            inputMicrosUSDPerMillionTokens: 750_000,
            outputMicrosUSDPerMillionTokens: 3_750_000,
            pricingVersion: "gemini-standard-2026-12-01-v1",
            effectiveFrom: "2026-12-01",
            effectiveUntil: "2027-01-01",
            sourceURL: "https://ai.google.dev/gemini-api/docs/pricing"),
        try! AgentModelPricing(
            providerID: "gemini-api", modelID: "gemini-3.8-flash",
            inputMicrosUSDPerMillionTokens: 1_500_000,
            outputMicrosUSDPerMillionTokens: 7_500_000,
            pricingVersion: "gemini-standard-2027-01-01-v1",
            effectiveFrom: "2027-01-01",
            sourceURL: "https://ai.google.dev/gemini-api/docs/pricing")
    ]

    public static func lookup(providerID: String,
                              modelID: String) -> AgentModelPricing? {
        lookup(providerID: providerID, modelID: modelID, on: currentDate())
    }

    public static func lookup(providerID: String, modelID: String,
                              on date: String) -> AgentModelPricing? {
        lookup(providerID: providerID, modelID: modelID, in: standard, on: date)
    }

    package static func lookup(providerID: String, modelID: String, in rates: [AgentModelPricing],
                               on date: String? = nil) -> AgentModelPricing? {
        let date = date ?? currentDate()
        return rates.filter { $0.providerID == providerID && $0.modelID == modelID && $0.isEffective(on: date) }
            .max { $0.effectiveFrom < $1.effectiveFrom }
    }

    static func currentDate() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}

public struct AgentBudgetPolicy: Codable, Equatable, Sendable {
    public let maxRequestMicrosUSD: Int64
    public let maxRunMicrosUSD: Int64
    /// 10,000 = 1.0×. The default 15,000 reserves 1.5× the estimated maximum.
    public let safetyMarginBasisPoints: Int64

    public init(maxRequestMicrosUSD: Int64,
                maxRunMicrosUSD: Int64,
                safetyMarginBasisPoints: Int64 = 15_000) throws {
        guard maxRequestMicrosUSD > 0, maxRunMicrosUSD > 0,
              safetyMarginBasisPoints >= 10_000,
              safetyMarginBasisPoints <= 30_000 else {
            throw AgentCostBudgetError.invalidPolicy
        }
        self.maxRequestMicrosUSD = maxRequestMicrosUSD
        self.maxRunMicrosUSD = maxRunMicrosUSD
        self.safetyMarginBasisPoints = safetyMarginBasisPoints
    }

    public func validate() throws {
        guard maxRequestMicrosUSD > 0, maxRunMicrosUSD > 0,
              safetyMarginBasisPoints >= 10_000,
              safetyMarginBasisPoints <= 30_000 else {
            throw AgentCostBudgetError.invalidPolicy
        }
    }

    /// Conservative starter limits: $0.50 per request and $5.00 per run.
    public static let conservativeDefault = try! AgentBudgetPolicy(
        maxRequestMicrosUSD: 500_000,
        maxRunMicrosUSD: 5_000_000,
        safetyMarginBasisPoints: 15_000)
}

public struct AgentCostEstimate: Equatable, Sendable {
    public let inputTokenUpperBound: Int64
    public let maxOutputTokens: Int64
    public let estimatedMicrosUSD: Int64
    public let reservedMicrosUSD: Int64
    public let pricingVersion: String
}

public enum AgentCostBudgetError: Error, Equatable, Sendable {
    case invalidPricing
    case invalidPolicy
    case invalidUsage
    case arithmeticOverflow
    case requestBudgetExceeded(estimatedMicrosUSD: Int64, limitMicrosUSD: Int64)
    case runBudgetExceeded(reservedMicrosUSD: Int64, requestedMicrosUSD: Int64,
                           limitMicrosUSD: Int64)
    case pricingUnavailable(providerID: String, modelID: String)
    case pricingContextUnsupported
}

public enum AgentCostCalculator {
    private static let tokensPerMillion: Int64 = 1_000_000
    private static let basisPoints: Int64 = 10_000

    /// Uses UTF-8 bytes plus message framing overhead as a conservative input
    /// token upper bound. It intentionally over-reserves instead of assuming
    /// an unavailable provider tokenizer.
    public static func inputTokenUpperBound(messages: [AgentChatMessage]) throws -> Int64 {
        let textBytes = messages.reduce(Int64(0)) {
            $0 + Int64($1.text.utf8.count)
        }
        let framing = Int64(messages.count) * 32 + 256
        let total = textBytes.addingReportingOverflow(framing)
        guard !total.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        return total.partialValue
    }

    public static func estimate(inputTokenUpperBound: Int64,
                                maxOutputTokens: Int64,
                                pricing: AgentModelPricing,
                                policy: AgentBudgetPolicy) throws -> AgentCostEstimate {
        guard inputTokenUpperBound >= 0, maxOutputTokens > 0 else {
            throw AgentCostBudgetError.invalidUsage
        }
        let input = try tokenCost(
            tokens: inputTokenUpperBound,
            microsUSDPerMillion: pricing.inputMicrosUSDPerMillionTokens)
        let output = try tokenCost(
            tokens: maxOutputTokens,
            microsUSDPerMillion: pricing.outputMicrosUSDPerMillionTokens)
        let total = input.addingReportingOverflow(output)
        guard !total.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        let reserveProduct = total.partialValue.multipliedReportingOverflow(
            by: policy.safetyMarginBasisPoints)
        guard !reserveProduct.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        let reserved = try ceilDivide(reserveProduct.partialValue, by: basisPoints)
        guard reserved <= policy.maxRequestMicrosUSD else {
            throw AgentCostBudgetError.requestBudgetExceeded(
                estimatedMicrosUSD: reserved,
                limitMicrosUSD: policy.maxRequestMicrosUSD)
        }
        return AgentCostEstimate(
            inputTokenUpperBound: inputTokenUpperBound,
            maxOutputTokens: maxOutputTokens,
            estimatedMicrosUSD: total.partialValue,
            reservedMicrosUSD: reserved,
            pricingVersion: pricing.pricingVersion)
    }

    public static func actualCost(inputTokens: Int64, outputTokens: Int64,
                                  pricing: AgentModelPricing) throws -> Int64 {
        guard inputTokens >= 0, outputTokens >= 0 else {
            throw AgentCostBudgetError.invalidUsage
        }
        let input = try tokenCost(
            tokens: inputTokens,
            microsUSDPerMillion: pricing.inputMicrosUSDPerMillionTokens)
        let output = try tokenCost(
            tokens: outputTokens,
            microsUSDPerMillion: pricing.outputMicrosUSDPerMillionTokens)
        let total = input.addingReportingOverflow(output)
        guard !total.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        return total.partialValue
    }

    private static func tokenCost(tokens: Int64,
                                  microsUSDPerMillion: Int64) throws -> Int64 {
        let product = tokens.multipliedReportingOverflow(by: microsUSDPerMillion)
        guard !product.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
        return try ceilDivide(product.partialValue, by: tokensPerMillion)
    }

    private static func ceilDivide(_ value: Int64, by divisor: Int64) throws -> Int64 {
        guard value >= 0, divisor > 0 else { throw AgentCostBudgetError.invalidUsage }
        let quotient = value / divisor
        let remainder = value % divisor
        guard remainder == 0 else {
            let result = quotient.addingReportingOverflow(1)
            guard !result.overflow else { throw AgentCostBudgetError.arithmeticOverflow }
            return result.partialValue
        }
        return quotient
    }
}
