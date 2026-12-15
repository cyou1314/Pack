import Foundation

/// The existing mac-v1 handoff directory, NOT presence or backup enrollment.
/// Read-only on login, refresh and account restore. One inspected alias + key +
/// selected account per confirmation. A fresh preflight avoids republishing an
/// existing entry; an ambiguous POST is never replayed here.
@MainActor
final class GoogleHandoffDirectory {
    enum State: Equatable { case unknown, absent, listed(String) }
    struct Offer {
        let id: UUID
        let alias: String
        let device: String
        let account: GoogleIdentity
    }

    private(set) var state: State = .unknown
    private var pending: Offer?
    private var epoch = UUID()

    func clear() {
        state = .unknown
        pending = nil
        epoch = UUID()
    }

    static func validAlias(_ alias: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        return !alias.isEmpty && alias.count <= 32 && alias.utf8.count <= 96
            && alias == alias.trimmingCharacters(in: .whitespaces)
            && alias.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    func prepare(_ service: PackDrive, alias: String) -> Offer? {
        pending = nil
        guard state == .absent, Self.validAlias(alias) else { return nil }
        let id = UUID()
        pending = Offer(id: id, alias: alias, device: PackMac(name: "", key: service.cipher.publicKey).id,
                        account: service.identity.accountLabel)
        return pending
    }

    func list(_ service: PackDrive, current: @MainActor () -> Bool) async throws -> [PackDrive.File] {
        let lifetime = epoch
        pending = nil
        state = .unknown
        guard current() else { throw GoogleConnectionError.unavailable }
        let files = try await service.list()
        try Task.checkCancellation()
        guard lifetime == epoch, current() else { throw GoogleConnectionError.unavailable }
        let existing = files.compactMap(\.device).first { $0.key == service.cipher.publicKey }
        state = existing.map { .listed($0.name) } ?? .absent
        return files
    }

    func register(_ offer: Offer, service: PackDrive, current: @MainActor () -> Bool) async throws -> [PackDrive.File] {
        guard let approved = pending, approved.id == offer.id, approved.alias == offer.alias,
              approved.device == offer.device, approved.account.matchesSession(service.identity),
              state == .absent, offer.account.matchesSession(service.identity),
              offer.device == PackMac(name: "", key: service.cipher.publicKey).id,
              Self.validAlias(offer.alias), current() else { throw GoogleConnectionError.unavailable }
        let lifetime = epoch
        let before = try await list(service, current: current) // consumes approval before suspension
        guard lifetime == epoch, current() else { throw GoogleConnectionError.unavailable }
        if case .listed = state { return before }
        state = .unknown
        try Task.checkCancellation()
        try await service.register(name: offer.alias)
        guard lifetime == epoch, current() else { throw GoogleConnectionError.unavailable }
        let after = try await list(service, current: current)
        guard case .listed = state else {
            state = .unknown
            throw GoogleConnectionError.drive
        }
        return after
    }
}
