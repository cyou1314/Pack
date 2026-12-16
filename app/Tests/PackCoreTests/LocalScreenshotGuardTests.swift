import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import PackApp

/// Only known synthetic images and test-owned temporary paths; no capture or user files.
final class LocalScreenshotGuardTests: XCTestCase {
    private func bytes(_ fixture: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: fixture, options: [.ignoreUnknownCharacters]))
    }

    func testMislabeledUnsupportedTruncatedAndTrailingFilesAreRefused() throws {
        let png = try bytes(Fixture.png), jpeg = try bytes(Fixture.jpeg)
        let a = try LocalScreenshot.decode(png, fileExtension: "PNG")
        let b = try LocalScreenshot.decode(jpeg, fileExtension: "JpEg")
        XCTAssertEqual(a.width, 2)
        XCTAssertEqual(b.height, 2)
        for (data, ext) in [
            (png, "jpg"), (jpeg, "png"), (png, "gif"), (png, ""),
            (Data(png.dropLast(1)), "png"), (Data(jpeg.dropLast(2)), "jpg"),
            (png + Data([0]), "png"), (jpeg + Data([0]), "jpg"),
            (png + png, "png"), (jpeg + jpeg, "jpg"), (Data(), "png"),
            (Data("picture".utf8), "png"),
        ] {
            XCTAssertThrowsError(try LocalScreenshot.decode(data, fileExtension: ext), ext)
        }
    }

    func testAnimationAndNonUprightOrientationAreRefused() throws {
        // The PNG contains actual acTL/fcTL/fdAT chunks and two distinct frames.
        let animation = try bytes(Fixture.animated)
        XCTAssertNotNil(animation.range(of: Data("acTL".utf8)))
        XCTAssertNotNil(animation.range(of: Data("fdAT".utf8)))
        XCTAssertThrowsError(try LocalScreenshot.decode(animation, fileExtension: "png"))

        // JPEG with the same pixels as the good fixture and EXIF orientation 6.
        let rotated = try bytes(Fixture.rotated)
        XCTAssertNotNil(rotated.range(of: Data("Exif".utf8)))
        XCTAssertThrowsError(try LocalScreenshot.decode(rotated, fileExtension: "jpeg"))
    }

    func testByteDimensionsAndPixelBoundariesAreRejected() throws {
        XCTAssertEqual(LocalScreenshot.maxBytes, 8 * 1024 * 1024)
        XCTAssertEqual(LocalScreenshot.maxSide, 4096)
        XCTAssertEqual(LocalScreenshot.maxPixels, 8_000_000)
        let oversized = Data(repeating: 0x41, count: LocalScreenshot.maxBytes + 1)
        XCTAssertThrowsError(try LocalScreenshot.decode(oversized, fileExtension: "png"))
        // Valid compressed 1-bit PNGs. Width 4097 x 1 exceeds the side limit only;
        // 4096 x 1954 satisfies both side limits but has 8,003,584 pixels.
        XCTAssertThrowsError(try LocalScreenshot.decode(try bytes(Fixture.wide), fileExtension: "png"))
        XCTAssertThrowsError(try LocalScreenshot.decode(try bytes(Fixture.big), fileExtension: "png"))
    }

    func testInvalidPNGChecksumIsRejectedBeforeImageIO() throws {
        let good = try bytes(Fixture.png)
        var badHeader = good, badData = good
        badHeader[32] ^= 1
        badData[badData.count - 13] ^= 1
        XCTAssertThrowsError(try LocalScreenshot.decode(badHeader, fileExtension: "png"))
        XCTAssertThrowsError(try LocalScreenshot.decode(badData, fileExtension: "png"))
    }

    func testOnlyAnExistingRegularFileAtSelectedPathCanBeLoaded() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Pack image QA " + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("folder.png", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("fresh sample.PNG")
        try bytes(Fixture.png).write(to: file)
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let policy = getiopolicy_np(type, scope)
        let good = try LocalScreenshot.load(file)
        XCTAssertEqual(getiopolicy_np(type, scope), policy)
        XCTAssertEqual(good.width, 2)
        XCTAssertEqual(good.height, 2)
        let link = directory.appendingPathComponent("choice.png")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        let alias = directory.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
        for bad in [link, alias.appendingPathComponent(file.lastPathComponent), folder,
                    directory.appendingPathComponent("missing.png")] {
            XCTAssertThrowsError(try LocalScreenshot.load(bad), bad.lastPathComponent)
            XCTAssertEqual(getiopolicy_np(type, scope), policy)
        }
    }

    func testLiteralSystemAliasWorksButUserMadeLookalikesAreRefused() throws {
        let fm = FileManager.default
        let physical = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Pack literal alias \(UUID())", isDirectory: true)
        try fm.createDirectory(at: physical, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: physical) }
        let alias = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent(physical.lastPathComponent, isDirectory: true)
        let subdir = physical.appendingPathComponent("target", isDirectory: true)
        try fm.createDirectory(at: subdir, withIntermediateDirectories: false)
        let real = subdir.appendingPathComponent("sample.png")
        try bytes(Fixture.png).write(to: real)
        let fromAlias = alias.appendingPathComponent("target").appendingPathComponent("sample.png")
        XCTAssertEqual(try LocalScreenshot.load(fromAlias).height, 2)

        let lookalike = alias.appendingPathComponent("var-private", isDirectory: true)
        try fm.createSymbolicLink(at: lookalike, withDestinationURL: subdir)
        XCTAssertThrowsError(try LocalScreenshot.load(lookalike.appendingPathComponent("sample.png")))

        let fileAlias = alias.appendingPathComponent("other.png")
        try fm.createSymbolicLink(at: fileAlias, withDestinationURL: real)
        XCTAssertThrowsError(try LocalScreenshot.load(fileAlias))
    }

    private enum Fixture {
        static let png = """
        iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAGklEQVR4nGP8p8Tzn4GBgYGJgYGBge2WLQMAJPoDTMQE
        A1gAAAAASUVORK5CYII=
        """
        static let jpeg = """
        /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwc
        KDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy
        MjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAACAAIDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAT/xAAaEAAD
        AQEBAQAAAAAAAAAAAAABAgQAAxEh/8QAFQEBAQAAAAAAAAAAAAAAAAAABAb/xAAaEQABBQEAAAAAAAAAAAAAAAAAAQIE
        M3Gx/9oADAMBAAIRAxEAPwC+OOVoZ2abiWPNSSUHp+ZmaUESbn6vT//Z
        """
        static let rotated = """
        /9j/4AAQSkZJRgABAQAAAQABAAD/4QAiRXhpZgAATU0AKgAAAAgAAQESAAMAAAABAAYAAAAAAAD/2wBDAAgGBgcGBQgH
        BwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgN
        DRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAACAAIDASIA
        AhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAT/xAAaEAADAQEBAQAAAAAAAAAAAAABAgQAAxEh/8QAFQEBAQAAAAAA
        AAAAAAAAAAAABAb/xAAaEQABBQEAAAAAAAAAAAAAAAAAAQIEM3Gx/9oADAMBAAIRAxEAPwC+OOVoZ2abiWPNSSUHp+Zm
        aUESbn6vT//Z
        """
        static let wide = """
        iVBORw0KGgoAAAANSUhEUgAAEAEAAAABAQAAAACZmD3vAAAADklEQVR42mNgGAUjGwAAAgIAAXj995MAAAAASUVORK5C
        YII=
        """
        static let big = """
        iVBORw0KGgoAAAANSUhEUgAAEAAAAAeiAQAAAAAsdQsfAAAD4klEQVR42u3BMQEAAADCoPVPbQlPoAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA+BhMgwAB
        G/qPTgAAAABJRU5ErkJggg==
        """
        static let animated = """
        iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAACGFjVEwAAAACAAAAAPONk3AAAAAaZmNUTAAAAAAAAAAC
        AAAAAgAAAAAAAAAAAAEAFAAA/uxSegAAABpJREFUeJxj/KfE85+BgYGBiYGBgYHtli0DACT6A0zEBANYAAAAGmZjVEwA
        AAABAAAAAgAAAAIAAAAAAAAAAAABABQAAGWfuK4AAAAYZmRBVAAAAAJ4nGN0YPjzn4GBgYGJAQoAISwCPxR3yhIAAAAA
        SUVORK5CYII=
        """
    }
}
