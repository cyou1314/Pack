#if PACK_FREEFALL_STAGE_RESTART_FIXTURE
import Darwin
import Foundation
import XCTest
@testable import PackApp

final class FreefallStageRestartTests: XCTestCase {
    private enum Invalid: Error { case fixture }

    private func checked(_ fd: Int32, _ kind: mode_t, _ mode: mode_t) throws -> stat {
        var s = stat()
        guard fd >= 0, fstat(fd, &s) == 0, s.st_uid == getuid(),
              s.st_mode & S_IFMT == kind, s.st_mode & 0o7777 == mode
        else { throw Invalid.fixture }
        return s
    }

    private func milestone(_ fixed: String) {
        FileHandle.standardError.write(Data(("PACK_STAGE_FIXTURE_" + fixed + "\n").utf8))
    }

    func testPreviousStageSurvivesRestart() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PACK_TEST_FREEFALL_STAGE_RESTART"] == "1" else {
            throw XCTSkip("Requires the disposable native restart fixture")
        }
        milestone("ENTERED")
        guard let phase = env["PACK_TEST_STAGE_PHASE"],
              ["seed", "inspect"].contains(phase), getuid() == geteuid(), getuid() != 0,
              !FreefallDeploymentPin.ReleaseGate.isEnabled
        else { throw Invalid.fixture }

        milestone("PHASE_ENV_OK")
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let home = root.appendingPathComponent("fake-home", isDirectory: true)
        guard root.lastPathComponent.hasPrefix("pack-freefall-restart-"),
              env["HOME"] == home.path, env["CFFIXED_USER_HOME"] == home.path
        else { throw Invalid.fixture }
        let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        milestone("CWD_HOME_OK")
        // Darwin rejects combining O_NOFOLLOW with O_NOFOLLOW_ANY, which is stricter.
        let rfd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard rfd >= 0 else { throw Invalid.fixture }
        defer { _ = Darwin.close(rfd) }
        let rs = try checked(rfd, mode_t(S_IFDIR), 0o700)
        milestone("ROOT_FD_OK")

        let hfd = openat(rfd, "fake-home", dirFlags)
        guard hfd >= 0 else { throw Invalid.fixture }
        defer { _ = Darwin.close(hfd) }
        let hs = try checked(hfd, mode_t(S_IFDIR), 0o700)
        guard hs.st_dev == rs.st_dev else { throw Invalid.fixture }
        milestone("HOME_FD_OK")

        let fd = openat(rfd, phase + ".boot", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Invalid.fixture }
        defer { _ = Darwin.close(fd) }
        let bs = try checked(fd, mode_t(S_IFREG), 0o600)
        let wanted = Array("v1 \(phase) \(rs.st_dev) \(rs.st_ino) \(hs.st_dev) \(hs.st_ino)\n".utf8)
        guard bs.st_nlink == 1, bs.st_size == off_t(wanted.count) else { throw Invalid.fixture }
        var bytes = [UInt8](repeating: 0, count: wanted.count + 1)
        let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
        let after = try checked(fd, mode_t(S_IFREG), 0o600)
        guard n == wanted.count, bytes.prefix(n).elementsEqual(wanted),
              after.st_nlink == 1, after.st_ino == bs.st_ino, after.st_size == bs.st_size,
              after.st_mtimespec.tv_sec == bs.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == bs.st_mtimespec.tv_nsec
        else { throw Invalid.fixture }

        milestone("BOOTSTRAP_OK")
        var events = 0
        do {
            milestone("CALL_STARTED")
            try packFixtureCheckPreviousFreefallStage(home: home, seed: phase == "seed") { _ in events += 1 }
            milestone("CALL_RETURNED")
            if phase == "inspect" { XCTFail("Existing stage was not reported") }
        } catch FreefallDeploymentError.previousStageNeedsAttention {
            milestone("STAGE_REPORTED_PENDING")
            if phase != "inspect" { XCTFail("Fresh stage was already occupied") }
        } catch {
            XCTFail("Unexpected stage outcome")
        }
        XCTAssertEqual(events, 0, "No installation event permitted")
    }
}
#endif
