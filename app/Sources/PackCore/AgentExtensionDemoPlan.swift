import Foundation

/// A rehearsal is a report, not a connector, a set of grants or a scheduled
/// operation. The customer digest reuses its existing field and delivery schema.
package struct AgentExtensionDemoPlan: Equatable, Sendable {
    package struct Read: Identifiable, Equatable, Sendable {
        package let id: String
        package let connector: String
        package let title: String
        package let fields: [String]
        package let sample: String
    }

    package let sources: [Read]
    package let conflictingDates: Bool
    package let submissionSample: String
    package let deliverySample: String

    enum DemoError: Error, Equatable { case unsupportedTemplate, outsideFixture, invalidSchedule }

    private struct Fixture: Sendable {
        let id: String
        let connector: String
        let title: String
        let orderedFields: [String]
        let values: [String: String]
    }

    private static let fixtures = [
        Fixture(id: "demo-notion-status", connector: "Notion", title: "示例短剧项目 · 今日进度",
                orderedFields: ["进度", "交付日"],
                values: ["进度": "两组定妆已复核，等后期确认素材。", "交付日": "12 月 18 日"]),
        Fixture(id: "demo-drive-brief", connector: "Google Drive", title: "示例短剧项目 · 交付计划",
                orderedFields: ["负责人", "交付日"],
                values: ["负责人": "示例制作组", "交付日": "12 月 19 日"])
    ]

    // No capability can escape these two local records. Neither identifiers
    // nor requested fields become a URL, a filesystem path or a tool argument.
    static func fixtureRead(connector: String, id: String, fields: [String]) throws -> [String: String] {
        guard let resource = fixtures.first(where: { $0.connector == connector && $0.id == id }),
              !fields.isEmpty, Set(fields).count == fields.count,
              Set(fields).isSubset(of: Set(resource.orderedFields)) else {
            throw DemoError.outsideFixture
        }
        return resource.values.filter { fields.contains($0.key) }
    }

    package init(template: AgentWorkflowTemplate) throws {
        let labels = ["客户与项目", "今日进度", "Notion 摘录（手填）", "Google Drive 摘录（手填）"]
        let sections = ["进度与依据", "阻塞与负责人", "下次跟进", "群提醒草稿"]
        guard template.isValid, template.name == "客户进度日报", template.mode == "focus",
              let config = template.extensionConfig, config.skillNames.isEmpty,
              config.githubReview == nil, config.preparationSteps == nil,
              let fields = config.inputFields, fields.map(\.label) == labels,
              config.outputSections?.map(\.title) == sections else { throw DemoError.unsupportedTemplate }
        var records = [[String: String]]()
        let reads = try Self.fixtures.map { resource -> Read in
            let values = try Self.fixtureRead(connector: resource.connector, id: resource.id, fields: resource.orderedFields)
            records.append(values)
            let sample = resource.orderedFields.compactMap { key in values[key].map { "\(key)：\($0)" } }
                .joined(separator: "\n")
            return .init(id: resource.id, connector: resource.connector, title: resource.title,
                         fields: resource.orderedFields, sample: sample)
        }
        let values = [fields[0].id: "模拟客户与短剧项目", fields[1].id: "演练：核对两份示例资料的交付时间。",
                      fields[2].id: reads[0].sample, fields[3].id: reads[1].sample]
        submissionSample = try template.extensionSource(values: values)
        guard let notion = records.first, let drive = records.last,
              let progress = notion["进度"], let notionDate = notion["交付日"],
              let driveDate = drive["交付日"], let owner = drive["负责人"] else { throw DemoError.outsideFixture }
        let conflict = notionDate != driveDate
        conflictingDates = conflict
        let deadline = conflict ? "交付日期待确认。" : "两份样例均显示交付日为 \(notionDate)。"
        let output = [
            "合成 Notion 页面：\(progress)",
            conflict ? "交付日期有冲突：Notion \(notionDate)，Drive \(driveDate)。与\(owner)核对。" : deadline,
            conflict ? "请负责人确认日期，以确认后的版本为准。" : "请负责人确认后再发送正式进度。",
            "【仅草稿】\(progress)\(deadline)未发送到任何群聊。"
        ]
        let payload = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
        deliverySample = try template.extensionDelivery(payload)
        sources = reads
    }

    /// Local wall-clock preview only. A nonexistent spring-forward time is
    /// skipped; a repeated fall-back time appears once (earlier occurrence).
    package static func upcoming(after reference: Date, timeZone: TimeZone,
                                 hour: Int, minute: Int) throws -> [Date] {
        guard (0...23).contains(hour), (0...59).contains(minute),
              reference.timeIntervalSinceReferenceDate.isFinite else { throw DemoError.invalidSchedule }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var searchAfter = reference
        var result: [Date] = []
        let choice = DateComponents(hour: hour, minute: minute, second: 0)
        for _ in 0..<3 {
            guard let next = calendar.nextDate(after: searchAfter, matching: choice, matchingPolicy: .strict,
                                               repeatedTimePolicy: .first),
                  let day = calendar.dateInterval(of: .day, for: next),
                  next > searchAfter else { throw DemoError.invalidSchedule }
            result.append(next)
            searchAfter = max(next, day.end.addingTimeInterval(-1))
        }
        return result
    }
}
