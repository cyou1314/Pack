import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class SharedHubReadinessTests: XCTestCase {
    private typealias Check = SharedHubReadiness

    @MainActor
    func testNotConfiguredDoesNotMakeARequest() async {
        let ctx = UUID()
        let result = await Check.check(provisioning: nil, context: ctx, currentContext: { ctx }) { _ in
            XCTFail("unconfigured fixture made an exchange")
            return .init(verifiedTLSFingerprint: Data(), body: Data())
        }
        XCTAssertEqual(result, .notConfigured)
    }

    @MainActor
    func testVerifiedNonceAndScopeDoNotAssertRemotePresence() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let ctx = UUID()
        let ledger = Data(repeating: 0x31, count: 32)
        let pin = Data(repeating: 0x92, count: 32)
        let config = Check.Provisioning(port: 12345, tlsFingerprint: pin, ledgerIdentity: ledger,
                                        signingKey: key.publicKey.rawRepresentation)
        for test in ["ok", "badPin", "ledger", "nonce", "oversized", "stale", "late"] {
            var current: UUID? = ctx
            let start = ContinuousClock().now
            var tick = start
            let result = await Check.check(provisioning: config, context: ctx,
                    currentContext: { current }, now: { tick }) { request in
                XCTAssertEqual(request.url.absoluteString, "https://127.0.0.1:12345/fixture/readiness/v1")
                XCTAssertNotNil(UUID(uuidString: request.nonce))
                let signature = try key.signature(for: Check.proofMessage(
                    nonce: test == "nonce" ? UUID().uuidString : request.nonce,
                    ledger: test == "ledger" ? pin : ledger, certificate: pin))
                let body = try JSONSerialization.data(withJSONObject: ["signature": signature.base64EncodedString()])
                if test == "stale" { current = UUID() }
                if test == "late" { tick = start.advanced(by: .seconds(5)) }
                return .init(verifiedTLSFingerprint: test == "badPin" ? ledger : pin,
                    body: test == "oversized" ? Data(repeating: 0, count: 513) : body)
            }
            XCTAssertEqual(result, test == "ok" ? .isolatedFixtureVerified :
                           test == "stale" ? .contextChanged : .unavailable, test)
        }
    }

    @MainActor
    func testPythonWireProofVector() throws {
        let bytes = stride(from: 0, to: 64, by: 2).compactMap { n -> UInt8? in
            let value = "79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664"
            let i = value.index(value.startIndex, offsetBy: n)
            return UInt8(value[i..<value.index(i, offsetBy: 2)], radix: 16)
        }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(bytes))
        let proof = try XCTUnwrap(Data(base64Encoded: "F0gd9h6f92oF11eKY17xzl3/NDMTGqWsC+4OuHQCoMhGjAsLB1i2tyxig7LCw5qB22QNLltwj0AbVM12amjHDQ=="))
        let payload = Check.proofMessage(nonce: "9FE46436-A63A-40B4-B7BF-747B9201458E",
            ledger: Data(repeating: 0x31, count: 32), certificate: Data(repeating: 0x92, count: 32))
        XCTAssertTrue(key.isValidSignature(proof, for: payload))
    }
}
