import Foundation
import PackCore

/// Only the refresh credential is durable. This single record belongs to the
/// current trial's device-only keychain service, never a workspace export.
struct GoogleRememberedGrant: Codable, Sendable, Equatable {
    let clientID: String
    let subject: String
    let token: String

    func validate(clientID: String) throws {
        guard self.clientID == clientID, (1...255).contains(subject.utf8.count),
              GoogleOAuth.validToken(token) else { throw GoogleConnectionError.configuration }
    }
}

@MainActor
struct GoogleLoginVault {
    private static let slot = "remembered-login-v1"
    private static let consent = "google.rememberedLogin"
    private static let cleanup = "google.loginCleanupPending"
    let preferences: PackPreferences
    let read: () throws -> Data?
    let put: (Data) throws -> Void
    let erase: () throws -> Void
    let persistenceAllowed: Bool

    init(preferences: PackPreferences, read: @escaping () throws -> Data?,
         put: @escaping (Data) throws -> Void, erase: @escaping () throws -> Void,
         persistenceAllowed: Bool = true) {
        self.preferences = preferences
        self.read = read
        self.put = put
        self.erase = erase
        self.persistenceAllowed = persistenceAllowed
    }

    static var current: Self {
        Self(preferences: .current,
             read: { try GoogleDeviceVault.read(slot, deviceOnly: true) },
             put: { try GoogleDeviceVault.insert($0, account: slot, replace: true, deviceOnly: true) },
             erase: { try GoogleDeviceVault.remove(slot, deviceOnly: true) },
             persistenceAllowed: GoogleLoginPersistencePreflight.current.allowsSelection)
    }

    var enabled: Bool { preferences.bool(forKey: Self.consent) }
    var cleanupPending: Bool { preferences.bool(forKey: Self.cleanup) }

    func restore(clientID: String) throws -> GoogleRememberedGrant? {
        guard persistenceAllowed, enabled, !cleanupPending else { return nil }
        guard let record = try read(), record.count <= 16_384,
              let grant = try? JSONDecoder().decode(GoogleRememberedGrant.self, from: record)
        else { throw GoogleConnectionError.keychain }
        try grant.validate(clientID: clientID)
        return grant
    }

    func remember(_ grant: GoogleRememberedGrant) throws {
        guard persistenceAllowed else { throw GoogleConnectionError.keychain }
        try grant.validate(clientID: grant.clientID)
        try put(JSONEncoder().encode(grant))
        preferences.set(false, forKey: Self.cleanup)
        preferences.set(true, forKey: Self.consent)
    }

    func forget() throws {
        // Fail closed even if the Keychain is locked and removal fails.
        let shouldErase = enabled || cleanupPending
        preferences.set(false, forKey: Self.consent)
        guard shouldErase else { return }
        preferences.set(true, forKey: Self.cleanup)
        _ = preferences.store.synchronize()
        try erase()
        preferences.set(false, forKey: Self.cleanup)
    }
}

/// One broker per selected client+subject+session. Waiting operations share one
/// renewal. An old broker can neither publish a credential nor complete an API
/// result after sign-out, even if its transport ignored cancellation.
@MainActor
final class GoogleLoginRenewal {
    typealias Exchange = @MainActor (String) async throws -> GoogleGrant
    typealias Transport = @MainActor (URLRequest, Int) async throws -> Data
    private struct Flight {
        let id: UUID
        let request: Task<GoogleGrant, Error>
    }

    let epoch: UUID
    private let clientID: String
    private let subject: String
    private let exchange: Exchange
    private let save: (GoogleRememberedGrant) throws -> Void
    private let invalidated: (UUID, GoogleConnectionError) -> Void
    private(set) var active = true
    private var identity: GoogleIdentity?
    private var remembered: GoogleRememberedGrant?
    private var rejected: String?
    private var flight: Flight?

    init(clientID: String, subject: String, epoch: UUID = UUID(), identity: GoogleIdentity? = nil,
         remembered: GoogleRememberedGrant? = nil, exchange: @escaping Exchange,
         save: @escaping (GoogleRememberedGrant) throws -> Void,
         invalidated: @escaping (UUID, GoogleConnectionError) -> Void) {
        self.clientID = clientID
        self.subject = subject
        self.epoch = epoch
        self.identity = identity?.withEpoch(epoch)
        self.remembered = remembered
        self.exchange = exchange
        self.save = save
        self.invalidated = invalidated
    }

    func stop() {
        active = false
        flight?.request.cancel()
        flight = nil
        identity = nil
        remembered = nil
        rejected = nil
    }

    private func invalidate(_ reason: GoogleConnectionError) {
        guard active else { return }
        stop()
        invalidated(epoch, reason)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard active else { throw GoogleConnectionError.unavailable }
    }

    func access(now: Date = Date()) async throws -> GoogleIdentity {
        try check()
        if let identity, identity.expires.timeIntervalSince(now) > 30, rejected != identity.token {
            return identity
        }
        guard let remembered else {
            if let identity, identity.expires > now, rejected != identity.token { return identity }
            invalidate(.expired)
            throw GoogleConnectionError.expired
        }
        let attempt: Flight
        if let current = flight {
            attempt = current
        } else {
            let update = exchange
            attempt = Flight(id: UUID(), request: Task { try await update(remembered.token) })
            flight = attempt
        }
        let renewed: GoogleGrant
        do { renewed = try await attempt.request.value }
        catch {
            if active, flight?.id == attempt.id {
                flight = nil
                if (error as? GoogleConnectionError) == .revoked { invalidate(.revoked) }
            }
            throw error
        }
        // Commit the shared exchange even if the first waiter was cancelled.
        // Cancellation of one waiter must not cancel authorization for others.
        guard active else { throw GoogleConnectionError.unavailable }
        if flight?.id == attempt.id {
            defer { if flight?.id == attempt.id { flight = nil } }
            guard renewed.identity.subject == subject, renewed.identity.clientID == clientID,
                  renewed.identity.expires > now, GoogleOAuth.validToken(renewed.identity.token) else {
                invalidate(.revoked)
                throw GoogleConnectionError.revoked
            }
            if let token = renewed.refreshToken, token != remembered.token {
                let next = GoogleRememberedGrant(clientID: clientID, subject: subject, token: token)
                do {
                    try next.validate(clientID: clientID)
                    try save(next)
                    self.remembered = next
                } catch {
                    invalidate(.keychain)
                    throw GoogleConnectionError.keychain
                }
            }
            identity = renewed.identity.withEpoch(epoch)
            rejected = nil
        }
        try check()
        guard let identity else { throw GoogleConnectionError.expired }
        return identity
    }

    /// Replay at most one GET on 401. Multipart Drive creation uses POST and
    /// is never replayed here, including on unknown responses or a rejected token.
    func send(_ original: URLRequest, limit: Int, transport: Transport) async throws -> Data {
        let first = try await access()
        try check()
        func authorized(_ identity: GoogleIdentity) -> URLRequest {
            var request = original
            request.setValue("Bearer " + identity.token, forHTTPHeaderField: "Authorization")
            return request
        }
        do {
            let data = try await transport(authorized(first), limit)
            try check()
            return data
        } catch GoogleConnectionError.expired {
            try check()
            if first.token == identity?.token { rejected = first.token }
            guard original.httpMethod == nil || original.httpMethod == "GET" else {
                throw GoogleConnectionError.expired
            }
            let retry = try await access()
            try check()
            do {
                let data = try await transport(authorized(retry), limit)
                try check()
                return data
            } catch GoogleConnectionError.expired {
                try check()
                if identity?.token == retry.token { invalidate(.expired) }
                throw GoogleConnectionError.expired
            }
        }
    }
}
