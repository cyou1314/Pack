import Foundation

/// Local character-sheet rules. No parsing, persistence, image access or submission.
/// A selection ID is just a label from the trusted picker, not consent or a file handle.
package struct CharacterContinuity {
    package struct Scope: Hashable {
        package let trial: String
        package let owner: UUID
        package let room: Int
        package let character: UUID

        package init(trial: String, owner: UUID, room: Int, character: UUID) {
            self.trial = trial
            self.owner = owner
            self.room = room
            self.character = character
        }
    }

    package enum Field: Hashable { case hair, wardrobe, accessory, expression, pose, framing }
    package enum Edit {
        case set(String)
        case replaceLocked(from: String, to: String)
    }
    package enum Intent {
        case unclear
        case selectedIdentity(source: Scope, selection: UUID)
        case reuseAdoptedIdentity
        case styleOnly(String) // Explicit user words only; never inherit an image.
    }
    package enum Problem: Error, Equatable { case clarify, wrongScope, stale, locked, invalid }

    package struct Look: Equatable {
        package let reviewID: UUID
        package let version: Int
        package let fields: [Field: String]
        package let locked: Set<Field>
        package let identitySelection: UUID?
        package let styleWords: String?
    }

    private var adopted: [Scope: Look] = [:]
    private var pending: [Scope: Look] = [:]

    package init() {}

    package func current(in scope: Scope) -> Look? { adopted[scope] }

    private static func checked(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512 else { throw Problem.invalid }
        return text
    }

    /// Version zero starts a new character. A correction supersedes the previous
    /// review even if it needs clarification; only adopted fields are inherited.
    package mutating func propose(in scope: Scope, basedOn version: Int, intent: Intent,
                          edits: [Field: Edit], lock: Set<Field> = []) throws -> Look {
        pending[scope] = nil
        guard scope.room > 0, try Self.checked(scope.trial) == scope.trial else {
            throw Problem.invalid
        }
        let prior = adopted[scope]
        guard version == (prior?.version ?? 0) else { throw Problem.stale }

        let selection: UUID?
        let words: String?
        switch intent {
        case .unclear:
            throw Problem.clarify
        case let .selectedIdentity(source, selected):
            guard source == scope else { throw Problem.wrongScope }
            selection = selected
            words = nil
        case .reuseAdoptedIdentity:
            guard let previous = prior?.identitySelection else { throw Problem.clarify }
            selection = previous
            words = nil
        case let .styleOnly(style):
            selection = nil
            words = try Self.checked(style)
        }

        var fields = prior?.fields ?? [:]
        let inherited = prior?.locked ?? []
        for (field, edit) in edits {
            switch edit {
            case let .set(value):
                guard !inherited.contains(field) else { throw Problem.locked }
                fields[field] = try Self.checked(value)
            case let .replaceLocked(from, to):
                guard inherited.contains(field), fields[field] == from else { throw Problem.stale }
                fields[field] = try Self.checked(to)
            }
        }
        guard lock.isSubset(of: Set(fields.keys)) else { throw Problem.invalid }
        let review = Look(reviewID: UUID(), version: version + 1, fields: fields,
                          locked: inherited.union(lock), identitySelection: selection, styleWords: words)
        pending[scope] = review
        return review
    }

    /// Adopt this exact review once. This has no external side effects.
    package mutating func adopt(_ reviewID: UUID, in scope: Scope) throws {
        guard let review = pending[scope], review.reviewID == reviewID else { throw Problem.stale }
        pending[scope] = nil
        adopted[scope] = review
    }

    package mutating func discard(_ reviewID: UUID, in scope: Scope) {
        if pending[scope]?.reviewID == reviewID { pending[scope] = nil }
    }
}
