import Foundation
import CryptoKit

/// v0.2.0 release assets 887410912 and 887424159. The public asset metadata
/// and the SHA256SUMS bytes were independently matched in CI 49762802100.
/// This pins the download bytes, not Apple publisher trust or macOS readiness.
struct FreefallDeploymentPin: Equatable {
    let version: String
    let url: URL
    let byteCount: Int
    let sha256: String

    static let auditedRelease = Self(
        version: "0.2.0",
        url: URL(string: "https://github.com/walidboulanouar/freefall/releases/download/v0.2.0/Freefall-macOS.dmg")!,
        byteCount: 151_004_886,
        sha256: "f0b67141e14a2848ac3d886cc4d5a43937eef42269bdf50be07e1dd6ce6d0eb2"
    )

    static let originRepoID = "1497050842"
    static let bundleName = "Freefall.app"
    static let destinationLabel = "~/Applications/Freefall.app"

    /// Remains disabled until native VM and expressly authorized real DMG
    /// acceptance establish the no-launch, quarantine and atomic-copy gates.
    enum ReleaseGate {
        static let isEnabled = false
        static var supportsThisHost: Bool {
            #if arch(arm64)
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 14
            #else
            false
            #endif
        }
        static let holdExplanation = "发行校验值已核对。实际安装、隔离挂载和系统安全标记还未在获准环境验收，暂不开放安装。"
    }
}

enum FreefallDeploymentError: Error, Equatable {
    case invalidConsent, targetExists, unsafeStage, badTransport, oversize
    case assetMismatch, unsafeMount, invalidBundle, cleanupBeforeCommit
    case cancelled, committedButUnverified, previousStageNeedsAttention
}

struct FreefallDeploymentHTTPHead {
    struct Redirect {
        let from: URL
        let to: URL
        let status: Int
    }

    let requested: URL
    let finalURL: URL
    let redirects: [Redirect]
    let status: Int
    let length: Int?
    let mime: String?
    let encoding: String?
    let bodyIsPartial: Bool

    func verify(_ pin: FreefallDeploymentPin) throws {
        guard requested.absoluteString == pin.url.absoluteString, status == 200,
              length == pin.byteCount, pin.byteCount > 0, !bodyIsPartial,
              encoding == nil || encoding?.lowercased() == "identity",
              ["application/x-apple-diskimage", "application/octet-stream"].contains(mime?.lowercased() ?? "")
        else { throw FreefallDeploymentError.badTransport }

        if redirects.isEmpty && finalURL.absoluteString == requested.absoluteString { return }
        guard redirects.count == 1, let hop = redirects.first,
              hop.status == 302, hop.from.absoluteString == requested.absoluteString,
              hop.to.absoluteString == finalURL.absoluteString,
              Self.isAllowedAssetRedirect(hop.to)
        else { throw FreefallDeploymentError.badTransport }
    }

    /// Apply before following the redirect as well as to the final response.
    /// The signed URL is used only with GET and is not shown, saved or logged.
    static func isAllowedAssetRedirect(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "release-assets.githubusercontent.com",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let query = parts.percentEncodedQuery, !query.isEmpty, query.utf8.count < 8192 else { return false }
        let path = parts.percentEncodedPath
        let pieces = path.split(separator: "/")
        guard path.hasPrefix("/"), pieces.count == 3,
              pieces[0] == "github-production-release-asset-2e65be" || pieces[0] == "github-production-release-asset",
              pieces[1] == FreefallDeploymentPin.originRepoID,
              let asset = UUID(uuidString: String(pieces[2])) else { return false }
        let canonicalPath = "/" + pieces[0] + "/" + pieces[1] + "/" + asset.uuidString.lowercased()
        return path == canonicalPath
    }
}

struct FreefallDeploymentDigest: Equatable {
    let bytes: Int
    let hex: String
}

struct FreefallDeploymentMeter {
    private let maximum: Int
    private var count = 0
    private var sha = SHA256()

    init(maximum: Int) { self.maximum = maximum }

    mutating func add(_ data: Data) throws {
        guard maximum >= count, data.count <= maximum - count else { throw FreefallDeploymentError.oversize }
        sha.update(data: data)
        count += data.count
    }

    var maxNextReadWithSentinel: Int { min(64 * 1024, maximum - count + 1) }

    mutating func finish() -> FreefallDeploymentDigest {
        let hex = sha.finalize().map { String(format: "%02x", $0) }.joined()
        return .init(bytes: count, hex: hex)
    }
}
