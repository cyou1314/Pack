import CryptoKit
import XCTest
@testable import PackApp

final class GoogleRoomTests: XCTestCase {
    func testPKCEAndLoopbackBinding() {
        XCTAssertEqual(GoogleOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let request = "GET /?state=one&code=a%2Bb HTTP/1.1\r\nHost: 127.0.0.1:8712\r\n\r\n"
        XCTAssertEqual(GoogleOAuth.callback(request, state: "one", port: 8712), "a+b")
        XCTAssertNil(GoogleOAuth.callback(request, state: "two", port: 8712))
        XCTAssertNil(GoogleOAuth.callback(request, state: "one", port: 8794))
        let duplicate = request.replacingOccurrences(of: "state=one", with: "state=one&state=one")
        XCTAssertNil(GoogleOAuth.callback(duplicate, state: "one", port: 8712))
    }

    func testOnlyInstalledClientConfigurationAccepted() throws {
        let client = #"{"installed":{"client_id":"012345-test.apps.googleusercontent.com","auth_uri":"https://ignored.invalid"}}"#
        XCTAssertEqual(try GoogleDesktopClient.read(Data(client.utf8)).client_id, "012345-test.apps.googleusercontent.com")
        XCTAssertThrowsError(try GoogleDesktopClient.read(Data(client.replacingOccurrences(of: "installed", with: "web").utf8)))
        XCTAssertThrowsError(try GoogleDesktopClient.read(Data("{}".utf8)))
    }

    func testTransferBindsBothMacsAndGoogleIdentity() throws {
        let from = GoogleRoomCipher(subject: "test-account", secret: .init())
        let to = GoogleRoomCipher(subject: "test-account", secret: .init())
        let third = GoogleRoomCipher(subject: "test-account", secret: .init())
        let other = GoogleRoomCipher(subject: "other-account", secret: to.secret)
        let batch = RoomTransfer(id: "0123456789abcdef0123456789abcdef", version: 1,
            title: "Project", brief: "Goal", memory: "Private decision",
            items: [.init(source: 4, work: "Task", checkpoint: "Saved progress", review: false)])
        let recipient = PackMac(name: "Laptop", key: to.publicKey)
        let data = try from.seal(batch, to: recipient)
        XCTAssertNil(data.range(of: Data("Private decision".utf8)))
        let recovered = try to.open(data, sender: from.publicKey)
        XCTAssertEqual(recovered.items.first?.checkpoint, "Saved progress")
        XCTAssertEqual(recovered.operation?.uuidString.lowercased().replacingOccurrences(of: "-", with: ""), batch.id)
        XCTAssertThrowsError(try other.open(data, sender: from.publicKey))
        XCTAssertThrowsError(try third.open(data, sender: from.publicKey))
        XCTAssertThrowsError(try to.open(data, sender: third.publicKey))
        var altered = data
        altered[altered.count - 1] ^= 1
        XCTAssertThrowsError(try to.open(altered, sender: from.publicKey))
    }
}
