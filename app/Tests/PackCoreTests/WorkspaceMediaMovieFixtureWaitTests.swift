import Foundation
import XCTest

/// Test-fixture wait only. The native decoder may call back on any queue.
/// No detached task or continuation is created for a callback.
/// The deadline bounds callback waiting, not synchronous native API calls.
enum WorkspaceMediaFrameAwait {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case timedOut

        var description: String {
            "Timed out waiting for a synthetic video frame callback"
        }
    }

    private final class ResultCell<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, Error>?
        private var accepting = true

        func offer(_ result: Result<Value, Error>) {
            lock.lock()
            defer { lock.unlock() }
            guard accepting, self.result == nil else { return }
            self.result = result
        }

        func current() -> Result<Value, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            accepting = false
        }
    }

    static func read<Value: Sendable>(
        timeout: Duration,
        start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void,
        cancel: () -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let cell = ResultCell<Value>()
        var awaitingCallback = true
        defer {
            // Cancel only after releasing the lock, since native cancellation
            // can itself deliver a completion. Ignore that and any late result.
            cell.close()
            if awaitingCallback { cancel() }
        }
        start { cell.offer($0) }
        while true {
            try Task.checkCancellation()
            let now = clock.now
            guard now < deadline else { throw Failure.timedOut }
            if let result = cell.current() {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw Failure.timedOut }
                awaitingCallback = false
                return try result.get()
            }
            try await clock.sleep(until: min(deadline, now.advanced(by: .milliseconds(10))), tolerance: nil)
        }
    }
}

final class WorkspaceMediaMovieFixtureWaitTests: XCTestCase {
    private enum ProbeFailure: Error { case decoder }

    func testFrameWaitReturnsOnlyFirstCompletion() async throws {
        var cancellations = 0
        let value: Int = try await WorkspaceMediaFrameAwait.read(
            timeout: .seconds(1),
            start: {
                $0(.success(7))
                $0(.success(99))
            },
            cancel: { cancellations += 1 }
        )
        XCTAssertEqual(value, 7)
        XCTAssertEqual(cancellations, 0)
    }

    func testFrameWaitPreservesNativeFailure() async throws {
        var cancellations = 0
        do {
            let _: Int = try await WorkspaceMediaFrameAwait.read(
                timeout: .seconds(1),
                start: { $0(.failure(ProbeFailure.decoder)) },
                cancel: { cancellations += 1 }
            )
            XCTFail("native failure must not yield a frame")
        } catch ProbeFailure.decoder {}
        XCTAssertEqual(cancellations, 0)
    }

    func testFrameWaitTimesOutAndDiscardsReentrantAndLateCompletion() async throws {
        var late: (@Sendable (Result<Int, Error>) -> Void)?
        var cancellations = 0
        do {
            let _: Int = try await WorkspaceMediaFrameAwait.read(
                timeout: .milliseconds(25),
                start: { late = $0 },
                cancel: {
                    cancellations += 1
                    late?(.success(90))
                }
            )
            XCTFail("a missing callback must time out, not synthesize a frame")
        } catch WorkspaceMediaFrameAwait.Failure.timedOut {}
        XCTAssertEqual(cancellations, 1)
        late?(.success(99))

        let next: Int = try await WorkspaceMediaFrameAwait.read(
            timeout: .seconds(1),
            start: { $0(.success(8)) },
            cancel: { XCTFail("a fresh completed request is not cancelled") }
        )
        XCTAssertEqual(next, 8)
    }

    func testFrameWaitCancelsAnOutstandingRequest() async throws {
        let worker = Task {
            var cancellations = 0
            do {
                let _: Int = try await WorkspaceMediaFrameAwait.read(
                    timeout: .seconds(1),
                    start: { _ in withUnsafeCurrentTask { $0?.cancel() } },
                    cancel: { cancellations += 1 }
                )
                XCTFail("a cancelled request must not yield a frame")
            } catch is CancellationError {}
            return cancellations
        }
        let cancellations = try await worker.value
        XCTAssertEqual(cancellations, 1)
    }

    func testFrameWaitDoesNotStartAnAlreadyCancelledRequest() async throws {
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let _: Int = try await WorkspaceMediaFrameAwait.read(
                    timeout: .seconds(1),
                    start: { _ in XCTFail("already cancelled") },
                    cancel: { XCTFail("there is no started request to cancel") }
                )
                XCTFail("cancellation must escape before starting")
            } catch is CancellationError {}
        }
        try await worker.value
    }
}
