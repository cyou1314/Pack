#if DEBUG
import Foundation
import Combine
import Darwin

/// Developer-only simulated session. This is a presentation/transport adapter,
/// not another authorization system. The Node supervisor owns the actual lease.
@MainActor
package final class AgentDesktopFixtureModel: ObservableObject {
    package struct Configuration {
        package let node: URL
        package let script: URL
        package let root: URL

        package init(node: URL, script: URL, root: URL) {
            self.node = node
            self.script = script
            self.root = root
        }

        static func developerEnvironment() -> Configuration? {
            let env = ProcessInfo.processInfo.environment
            guard env["PACK_DESKTOP_FIXTURE"] == "1",
                  let node = env["PACK_DESKTOP_FIXTURE_NODE"], node.hasPrefix("/"),
                  let repo = env["PACK_DESKTOP_FIXTURE_REPO"], repo.hasPrefix("/"),
                  let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                          in: .userDomainMask).first else { return nil }
            return Configuration(node: URL(fileURLWithPath: node),
                script: URL(fileURLWithPath: repo, isDirectory: true)
                    .appendingPathComponent("runtime/computer-use/app-fixture.mjs"),
                root: support.appendingPathComponent("Pack/ComputerUseFixture", isDirectory: true))
        }
    }

    package static let shared = AgentDesktopFixtureModel(configuration: .developerEnvironment())
    package static var isEnabled: Bool { Configuration.developerEnvironment() != nil }
    private let configuration: Configuration?

    package init(configuration: Configuration?) {
        self.configuration = configuration
    }

    private struct Event: Decodable {
        let phase: String
        let inFlight: Bool
        let observed: Bool
        let reason: String?
    }

    @Published package private(set) var phase = "idle"
    @Published package private(set) var observed = false
    @Published package private(set) var inFlight = false
    @Published package private(set) var message = ""
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var runID: UUID?
    private var bytes = Data()
    private var stopped = false
    private var terminal = false
    private var eof = false
    private var exitCode: Int32?
    private var stopWatch: Task<Void, Never>?

    package var canStart: Bool { child == nil && phase == "idle" && configuration != nil }
    package var canObserve: Bool { child != nil && phase == "active" && !stopped && !inFlight }
    package var canStop: Bool { child != nil && !stopped && phase != "recovery_required" }
    package var canRecover: Bool { child != nil && phase == "recovery_required" }

    /// Only called by the explicit confirmation button in the local sheet.
    package func startConfirmed() {
        guard canStart, let configuration,
              configuration.node.isFileURL, configuration.script.isFileURL,
              configuration.root.isFileURL else { return }
        do {
            let fm = FileManager.default
            let root = configuration.root
            try fm.createDirectory(at: root, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            let p = Process()
            let stdin = Pipe()
            let stdout = Pipe()
            // A pipe closed by a crashing fixture must not SIGPIPE the App.
            guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            p.executableURL = configuration.node
            p.arguments = [configuration.script.path, "--fixture-root", root.resolvingSymlinksInPath().path]
            // Do not inherit provider credentials or NODE_OPTIONS from the App.
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            p.standardInput = stdin
            p.standardOutput = stdout
            p.standardError = FileHandle.nullDevice
            let id = UUID()
            child = p
            input = stdin.fileHandleForWriting
            output = stdout.fileHandleForReading
            runID = id
            bytes = Data()
            stopped = false
            terminal = false
            eof = false
            exitCode = nil
            observed = false
            inFlight = false
            phase = "starting"
            message = ""
            p.terminationHandler = { [weak self] process in
                let code = process.terminationStatus
                DispatchQueue.main.async { self?.didExit(code, id: id) }
            }
            do { try p.run() }
            catch {
                try? stdin.fileHandleForWriting.close()
                try? stdout.fileHandleForReading.close()
                resetProcess()
                phase = "idle"
                message = "模拟 Runtime 未能启动。请检查开发环境。"
                return
            }
            // Use one ordered reader. FileHandle readiness notifications may
            // coalesce; a serial reader preserves all line fragments and EOF.
            let reader = stdout.fileHandleForReading
            DispatchQueue.global(qos: .utility).async { [weak self] in
                do {
                    while let data = try reader.read(upToCount: 4096), !data.isEmpty {
                        DispatchQueue.main.async { self?.receive(data, id: id) }
                    }
                    DispatchQueue.main.async { self?.receive(Data(), id: id) }
                } catch {
                    DispatchQueue.main.async { self?.readFailed(id: id) }
                }
            }
            // The child's own default-deny state accepts only this fixed grant.
            send("authorize")
        } catch {
            message = "无法准备私有模拟会话目录。"
        }
    }

    package func observe() {
        guard canObserve else { return }
        inFlight = true
        send("observe")
    }

    package func stop() {
        guard child != nil, !stopped else { return }
        stopped = true
        phase = "draining"
        send("stop")
        watchStop()
    }

    package func recover() {
        guard canRecover else { return }
        stopped = true
        phase = "draining"
        send("recover")
        watchStop()
    }

    private func watchStop() {
        stopWatch?.cancel()
        let id = runID
        stopWatch = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, self.runID == id, self.child != nil else { return }
            self.phase = "recovery_required"
            self.message = "尚未确认旧执行主体停止；禁止开始新会话。"
        }
    }

    private func send(_ command: String) {
        do {
            guard let input else { throw CocoaError(.fileWriteUnknown) }
            try input.write(contentsOf: Data((command + "\n").utf8))
        } catch {
            stopped = true
            phase = "recovery_required"
            message = "模拟 Runtime 通道异常；等待退出确认。"
            try? input?.close()
        }
    }

    private func receive(_ data: Data, id: UUID) {
        guard runID == id else { return }
        if data.isEmpty {
            eof = true
            if !bytes.isEmpty { failClosed() }
            settle()
            return
        }
        bytes.append(data)
        // Only small, metadata-only protocol lines are accepted.
        while let newline = bytes.firstIndex(of: 10) {
            let line = Data(bytes[..<newline])
            bytes.removeSubrange(...newline)
            guard line.count <= 512,
                  let event = try? JSONDecoder().decode(Event.self, from: line),
                  ["awaiting_authorization", "starting", "active", "draining",
                   "idle", "recovery_required"].contains(event.phase) else {
                failClosed()
                return
            }
            if event.phase == "awaiting_authorization" { continue }
            if event.phase == "idle" {
                terminal = true
                stopped = true
                phase = "draining" // Wait for actual process exit as well.
            } else if event.phase == "recovery_required" {
                stopped = true
                phase = event.phase
                let allowed = ["desktop_lease_held", "desktop_lease_unavailable",
                               "desktop_lease_lost", "hub_authorization_lost",
                               "desktop_driver_failed", "session_inactive",
                               "recovery_required", "fixture_start_failed"]
                let detail = event.reason.flatMap { allowed.contains($0) ? $0 : nil }
                message = "旧执行主体或互斥状态尚未确认；不会自动重启。"
                    + (detail.map { " (" + $0 + ")" } ?? "")
            } else if event.phase == "draining" {
                stopped = true
                phase = event.phase
            } else if !stopped {
                phase = event.phase
            }
            if !stopped { observed = event.observed }
            inFlight = event.inFlight
        }
        if bytes.count > 512 { failClosed() }
    }

    private func readFailed(id: UUID) {
        guard runID == id else { return }
        failClosed()
        eof = true
        settle()
    }

    private func failClosed() {
        terminal = false
        stopped = true
        phase = "recovery_required"
        message = "模拟 Runtime 状态回执无效；禁止重新授权。"
        bytes = Data()
        try? input?.close()
    }

    private func didExit(_ code: Int32, id: UUID) {
        guard runID == id else { return }
        exitCode = code
        stopped = true
        if phase != "recovery_required" { phase = "draining" }
        settle()
    }

    private func settle() {
        guard eof, let exitCode else { return }
        let clean = terminal && exitCode == 0
        resetProcess()
        phase = clean ? "idle" : "recovery_required"
        inFlight = false
        if clean {
            message = "模拟会话已停止，进程已退出。"
        } else if message.isEmpty {
            message = "模拟 Runtime 未提供可靠退出回执；保留互斥标记，禁止自动恢复。"
        }
    }

    private func resetProcess() {
        stopWatch?.cancel()
        stopWatch = nil
        try? output?.close()
        try? input?.close()
        output = nil
        input = nil
        child = nil
        runID = nil
    }
}

#endif
