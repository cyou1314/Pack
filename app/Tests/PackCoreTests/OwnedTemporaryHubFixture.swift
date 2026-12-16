import Dispatch
import Foundation
import XCTest

/// Test-only ownership channel. There is no PID lookup, process signal or
/// connection to an existing listener: only our new interpreter holds stdin.
/// Exit confirmation means only that Foundation observed this process exit.
/// It neither asserts Uvicorn drained all requests nor permits parallel use
/// of the fixed port. A stuck runner or interpreter is not guaranteed to exit.
final class OwnedTemporaryHubFixture {
    private enum Failure: Error, CustomStringConvertible {
        case unexpectedExit(Int32)
        case readinessDeadline
        case teardownDeadline

        var description: String {
            switch self {
            case .unexpectedExit(86): return "owned Hub did not exit before its own deadline and exited itself"
            case .unexpectedExit(let status): return "owned Hub exited before the stop request or with unexpected status (\(status))"
            case .readinessDeadline: return "owned Hub did not publish its fixed loopback readiness within 15 seconds"
            case .teardownDeadline: return "owned Hub exit could not be confirmed within 9 seconds"
            }
        }
    }

    private static let supervisor = """
    import os
    import sys
    import threading
    import time

    pack_fixture_stopping = threading.Event()

    def pack_fixture_parent_closed():
        # Parent only closes its writer. Neither side resolves or signals a
        # numeric PID. The backstop can exit only this synthetic interpreter.
        if os.read(0, 1) != b"":
            os._exit(87)
        pack_fixture_stopping.set()
        time.sleep(6)
        os._exit(86)

    threading.Thread(target=pack_fixture_parent_closed, daemon=True).start()

    def pack_fixture_log(step):
        print("[pack-owned-hub child] " + step, file=sys.stderr, flush=True)

    """
    private let process = Process()
    private let control = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    private let label: String
    private var stopped: Result<Void, Error>?

    init(directory: URL, label: String, python: String, args: [String], environment: [String: String]) throws {
        self.label = label
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-u", "-c", Self.supervisor + "\n" + python] + args
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = control
        let completed = exited
        process.terminationHandler = { _ in completed.signal() }
        note("launch")
        try process.run()
    }

    func note(_ step: String) {
        // Keep the last fixed phase visible even when XCTest buffers stdout.
        // Never copy environment, credentials, responses or workspace paths.
        try? FileHandle.standardError.write(contentsOf: Data("[pack-owned-hub \(label)] \(step)\n".utf8))
    }

    func endpoint(marker: URL) async throws -> String {
        note("wait-ready")
        for _ in 0..<150 {
            guard process.isRunning else { break }
            if let value = try? String(contentsOf: marker, encoding: .utf8), Int(value) == 8794 {
                note("ready")
                return "http://127.0.0.1:8794/mcp"
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        note("ready-not-confirmed")
        throw Failure.readinessDeadline
    }

    func stop() throws {
        if let stopped { return try stopped.get() }
        let result = Result {
            note("stop-request")
            let wasRunning = process.isRunning
            try control.fileHandleForWriting.close()
            guard exited.wait(timeout: .now() + .seconds(9)) == .success else { throw Failure.teardownDeadline }
            let status = process.terminationStatus
            guard wasRunning, process.terminationReason == .exit, status == 0 else {
                throw Failure.unexpectedExit(status)
            }
            note("process-exit-confirmed")
        }
        stopped = result
        try result.get()
    }

    /// Missing process-exit confirmation must fail XCTest, not silently turn a stuck child
    /// into a pass. The caller keeps the synthetic tree on uncertain shutdown.
    func stopReportingFailure(file: StaticString = #filePath, line: UInt = #line) -> Bool {
        do {
            try stop()
            return true
        } catch {
            note("stop-not-clean; fixture retained")
            XCTFail("Synthetic Hub shutdown: \(error)", file: file, line: line)
            return false
        }
    }
}
