import Foundation
import CryptoKit

/// A narrow trial-only adapter. User text, paths and model configuration never
/// reach the child. Non-trial launches have no executable route.
enum FreefallFixtureBridge {
    struct Point: Equatable, Sendable {
        let x: Int
        let y: Int
    }

    enum Sample: String, CaseIterable, Identifiable, Sendable {
        case compose, delivery

        var id: String { rawValue }
        var frame: (width: Int, height: Int) {
            self == .compose ? (160, 96) : (704, 416)
        }
        var expected: Point {
            self == .compose ? Point(x: 80, y: 48) : Point(x: 640, y: 360)
        }
    }

    /// An enum case and a fresh correlation ID, never a window handle or user text.
    struct Request: Equatable, Sendable {
        let sample: Sample
        let id = UUID()
        var token: String { id.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        var arguments: [String] { ["--window", sample.rawValue, "--request", token] }

        /// Exactly one canonical answer per scripted fixture. Unknown keys, duplicate
        /// keys, other windows, stale requests and trailing bytes are not accepted.
        func decode(_ data: Data) -> Point? {
            let point = sample.expected
            let frame = sample.frame
            let expected = """
            {"version":1,"window":"\(sample.rawValue)","request":"\(token)","frame":[\(frame.width),\(frame.height)],"mode":"synthetic-read-only","provider":"fake:demo","point":[\(point.x),\(point.y)],"executed":false}
            """ + "\n"
            return data == Data(expected.utf8) ? point : nil
        }
    }

    // Unbound format retained exclusively for the pre-existing packaging smoke.
    private struct Receipt: Decodable {
        let mode: String
        let provider: String
        let point: [Int]
        let executed: Bool
    }

    static func decode(_ data: Data) -> Point? {
        guard data.count <= 512,
              let r = try? JSONDecoder().decode(Receipt.self, from: data),
              r.mode == "synthetic-read-only", r.provider == "fake:demo",
              !r.executed, r.point.count == 2,
              (0..<160).contains(r.point[0]), (0..<96).contains(r.point[1])
        else { return nil }
        return Point(x: r.point[0], y: r.point[1])
    }

    static func fromTrial(_ request: Request) -> Point? {
        let bundle = Bundle.main
        guard PackTrialLaunch.current.session != nil,
              let script = bundle.url(forResource: "freefall-preview", withExtension: "py")
        else { return nil }
        // The existing signed trial launcher opens .trial-runtime/Pack.app.
        // Its previously checked Python 3.12 venv is a sibling, not on PATH.
        let root = bundle.bundleURL.deletingLastPathComponent()
        guard root.lastPathComponent == ".trial-runtime",
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
        else { return nil }
        let venv = root.appendingPathComponent("venv", isDirectory: true)
        guard (try? venv.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
        else { return nil }
        return run(python: venv.appendingPathComponent("bin/python"), script: script, request: request)
    }

    /// Call on a worker. Output is bounded and unavailable/invalid means no highlight.
    static func run(python: URL, script: URL, request: Request? = nil) -> Point? {
        guard FileManager.default.isExecutableFile(atPath: python.path),
              (try? script.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                  $0.isRegularFile == true && $0.isSymbolicLink == false
              }) == true else { return nil }

        // Refuse changes to the helper itself, not just to its embedded source table.
        guard let length = try? script.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...65536).contains(length),
              let bytes = try? Data(contentsOf: script),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() ==
                "7fb2814992879cf34239000a2ae9b6f2a34632ddbd031a542064831ad3c3147f"
        else { return nil }

        let p = Process()
        let pipe = Pipe()
        let finished = DispatchSemaphore(value: 0)
        p.executableURL = python
        p.arguments = ["-I", "-S", "-B", script.path] + (request?.arguments ?? [])
        p.environment = [:]
        p.currentDirectoryURL = script.deletingLastPathComponent()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { _ in finished.signal() }
        do { try p.run() } catch { return nil }

        try? pipe.fileHandleForWriting.close()

        if finished.wait(timeout: .now() + 4) == .timedOut {
            if p.isRunning { p.terminate() }
            return nil
        }
        // The audited helper writes at most one small JSON object. The timeout
        // handles a child that unexpectedly fills the bounded kernel pipe.
        guard p.terminationReason == .exit, p.terminationStatus == 0,
              let data = try? pipe.fileHandleForReading.read(upToCount: 513)
        else { return nil }
        if let request { return request.decode(data) }
        return decode(data)
    }
}

/// Serialize helper launches even if a window changes while work is pending.
actor FreefallSampleWorker {
    static let shared = FreefallSampleWorker()

    func advise(_ request: FreefallFixtureBridge.Request) -> FreefallFixtureBridge.Point? {
        guard !Task.isCancelled else { return nil }
        return FreefallFixtureBridge.fromTrial(request)
    }
}
