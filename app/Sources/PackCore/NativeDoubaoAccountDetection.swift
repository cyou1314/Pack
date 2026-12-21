import Foundation

/// Device-local detection only for the separately installed Doubao CLI.
/// Does not launch anything, read a session, or register a dispatch route.
public struct NativeDoubaoAccountDetection: Sendable {
    /// There is deliberately no authenticated/connected state. The package
    /// documents version/help/login and a separate task invocation, not a
    /// stable selected-account proof for this release.
    public enum Status: Equatable, Sendable {
        case notChecked
        case executableNotFound
        case noApprovedExecutable
        case executableChangedOrUntrusted
        case versionNotReviewed
        case executableDetectedIdentityUnknown
        case awaitingUserDecision
        case identityUnverifiedAfterConsent
    }

    /// Opaque expectations from a separately reviewed local installation;
    /// do not derive the approved pin from the same observations as the check.
    public struct ExecutablePin: Sendable {
        fileprivate let resolvedPath: String
        fileprivate let sha256: String

        public init?(resolvedPath: String, sha256: String) {
            let components = resolvedPath.split(separator: "/", omittingEmptySubsequences: false)
            guard resolvedPath.utf8.count <= 4096,
                  components.first == "", components.count >= 3,
                  components.last?.utf8.elementsEqual("doubao".utf8) == true,
                  components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !resolvedPath.utf8.contains(where: { $0 <= 31 || $0 == 92 || $0 == 127 }),
                  sha256.utf8.count == 64,
                  sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            self.resolvedPath = resolvedPath
            self.sha256 = sha256
        }
    }

    public enum Observation: Sendable {
        case unavailable
        case rejected
        /// The caller would have to independently prove a canonical local
        /// regular executable and hash its bytes. This enum is not that proof.
        case inspectedExecutable(ExecutablePin, reportedVersion: String)
    }

    private static let reviewedVersion = "2.41.1"
    private let approvedExecutable: ExecutablePin?
    private var pendingDecision: UUID?

    public let profileID: UUID
    public private(set) var status: Status = .notChecked

    /// Bind to the exact existing native Doubao profile, never the paid
    /// Volcengine profile. Creating a detector does not change either profile.
    public init?(profile: AgentProfile, approvedExecutable: ExecutablePin?) {
        guard profile.providerID == "doubao",
              profile.mode == .nativeAccount,
              profile.credentialReference == .forProfile(id: profile.id, mode: .nativeAccount),
              (try? profile.validate()) != nil
        else { return nil }
        self.profileID = profile.id
        self.approvedExecutable = approvedExecutable
    }

    /// Any fresh observation invalidates an earlier decision, even if
    /// metadata appears unchanged. No account identity or executable data
    /// is reflected in Status.
    public mutating func record(_ observation: Observation) {
        pendingDecision = nil
        switch observation {
        case .unavailable:
            status = .executableNotFound
        case .rejected:
            status = .executableChangedOrUntrusted
        case .inspectedExecutable(let observed, let version):
            guard let expected = approvedExecutable else {
                status = .noApprovedExecutable
                return
            }
            guard observed.resolvedPath.utf8.elementsEqual(expected.resolvedPath.utf8),
                  observed.sha256 == expected.sha256 else {
                status = .executableChangedOrUntrusted
                return
            }
            status = version.utf8.elementsEqual(Self.reviewedVersion.utf8)
                ? .executableDetectedIdentityUnknown : .versionNotReviewed
        }
    }

    /// Produces only an in-memory decision ID. The caller must not interpret
    /// it as an authority to launch, log in, send, refresh or use a paid API.
    public mutating func requestUserDecision() -> UUID? {
        guard status == .executableDetectedIdentityUnknown else { return nil }
        let id = UUID()
        pendingDecision = id
        status = .awaitingUserDecision
        return id
    }

    @discardableResult
    public mutating func finishUserDecision(id: UUID, agreed: Bool) -> Bool {
        guard status == .awaitingUserDecision, pendingDecision == id else { return false }
        pendingDecision = nil
        status = agreed ? .identityUnverifiedAfterConsent : .executableDetectedIdentityUnknown
        return true
    }

    public var canDispatch: Bool { false }
}
