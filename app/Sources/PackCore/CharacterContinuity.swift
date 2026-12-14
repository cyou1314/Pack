import Foundation

/// Local character-sheet prototype. No parsing, persistence, image access or submission.
/// A selection ID is just a label from a future trusted picker, not consent or a file handle.
struct CharacterContinuity {
    struct Scope: Hashable {
        let trial: String
        let owner: UUID
        let room: Int
        let character: UUID
    }

    enum Field: Hashable { case hair, wardrobe, accessory, expression, pose, framing }
    enum Edit {
        case set(String)
        case replaceLocked(from: String, to: String)
    }
    enum Intent {
        case unclear
        case selectedIdentity(source: Scope, selection: UUID)
        case reuseAdoptedIdentity
        case styleOnly(String) // Explicit user words only; never inherit an image.
    }
    enum Problem: Error, Equatable { case clarify, wrongScope, stale, locked, invalid }

    struct Look: Equatable {
        let reviewID: UUID
        let version: Int
        let fields: [Field: String]
        let locked: Set<Field>
        let identitySelection: UUID?
        let styleWords: String?
    }

    private var adopted: [Scope: Look] = [:]
    private var pending: [Scope: Look] = [:]

    init() {}

    func current(in scope: Scope) -> Look? { adopted[scope] }

    private static func checked(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512 else { throw Problem.invalid }
        return text
    }

    /// Version zero starts a new character. A correction supersedes the previous
    /// review even if it needs clarification; only adopted fields are inherited.
    mutating func propose(in scope: Scope, basedOn version: Int, intent: Intent,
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
    mutating func adopt(_ reviewID: UUID, in scope: Scope) throws {
        guard let review = pending[scope], review.reviewID == reviewID else { throw Problem.stale }
        pending[scope] = nil
        adopted[scope] = review
    }

    mutating func discard(_ reviewID: UUID, in scope: Scope) {
        if pending[scope]?.reviewID == reviewID { pending[scope] = nil }
    }
}
