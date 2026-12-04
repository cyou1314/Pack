import CryptoKit
import Foundation

package enum AgentCollaborationSkillError: Error, Equatable {
    case invalidPreview
    case unavailable
    case unassigned([String])
}

package struct AgentCollaborationSkills: Sendable {
    private struct Skill: Decodable, Sendable {
        let name: String
        let version: Int
        let body: String
    }

    private struct Step: Decodable, Sendable {
        let memberID: Int
        let skills: [Skill]
        let digest: String

        enum CodingKeys: String, CodingKey {
            case memberID = "member_id"
            case skills, digest
        }
    }

    private struct Wire: Decodable {
        let runID: String
        let roomID: Int
        let sourceMessageID: Int
        let requested: [String]
        let steps: [String: Step]

        enum CodingKeys: String, CodingKey {
            case runID = "run_id"
            case roomID = "room_id"
            case sourceMessageID = "source_message_id"
            case requested, steps
        }
    }

    private let steps: [String: Step]

    package init(data: Data, preview: AgentCollaborationPreview) throws {
        guard data.count <= 512 * 1024,
              let wire = try? JSONDecoder().decode(Wire.self, from: data),
              wire.runID == preview.runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
              wire.roomID == preview.roomID, wire.sourceMessageID == preview.sourceMessageID,
              (1...4).contains(wire.requested.count), Set(wire.requested).count == wire.requested.count,
              Set(wire.steps.keys) == Set(preview.steps.map(\.key)) else {
            throw AgentCollaborationSkillError.invalidPreview
        }

        var assigned = Set<String>()
        for planned in preview.steps {
            guard let step = wire.steps[planned.key], step.memberID == planned.memberID,
                  step.skills.count <= wire.requested.count,
                  Set(step.skills.map(\.name)).count == step.skills.count,
                  step.skills.allSatisfy({ wire.requested.contains($0.name) && $0.version > 0 && !$0.body.isEmpty }),
                  step.skills.reduce(0, { $0 + $1.body.utf8.count }) <= 65_536,
                  Self.digest(step.skills) == step.digest else {
                throw AgentCollaborationSkillError.invalidPreview
            }
            assigned.formUnion(step.skills.map(\.name))
        }
        let missing = wire.requested.filter { !assigned.contains($0) }
        guard missing.isEmpty else { throw AgentCollaborationSkillError.unassigned(missing) }
        self.steps = wire.steps
    }

    package func applying(to requests: [String: AgentChatRequest]) throws -> [String: AgentChatRequest] {
        guard Set(requests.keys) == Set(steps.keys) else { throw AgentCollaborationSkillError.invalidPreview }
        var result: [String: AgentChatRequest] = [:]
        for (key, request) in requests {
            guard let step = steps[key], request.collaborationSkillDigest == nil else {
                throw AgentCollaborationSkillError.invalidPreview
            }
            let instructions: [AgentChatMessage] = step.skills.map {
                .init(role: .system, text: "Pack Hub 已指派技能「\($0.name)」v\($0.version)\n\n\($0.body)")
            }
            var expanded = AgentChatRequest(messages: instructions + request.messages,
                maxOutputTokens: request.maxOutputTokens, timeoutSeconds: request.timeoutSeconds)
            expanded.collaborationSkillDigest = step.digest
            result[key] = expanded
        }
        return result
    }

    private static func digest(_ skills: [Skill]) -> String {
        let material = skills.map {
            "\($0.name.utf8.count):\($0.name):\($0.version):\(sha256($0.body))\n"
        }.joined()
        return sha256(material)
    }

    private static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
