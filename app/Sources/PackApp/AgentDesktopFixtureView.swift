#if DEBUG
import Foundation
import SwiftUI

/// Developer-only simulated session. This is a presentation/transport adapter,
/// not another authorization system. The Node supervisor owns the actual lease.
@MainActor
final class AgentDesktopFixtureModel: ObservableObject {
    static let shared = AgentDesktopFixtureModel()
    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["PACK_DESKTOP_FIXTURE"] == "1"
            && env["PACK_DESKTOP_FIXTURE_NODE"]?.hasPrefix("/") == true
            && env["PACK_DESKTOP_FIXTURE_REPO"]?.hasPrefix("/") == true
    }

    private struct Event: Decodable {
        let phase: String
        let inFlight: Bool
        let observed: Bool
    }

    @Published private(set) var phase = "idle"
    @Published private(set) var observed = false
    @Published private(set) var inFlight = false
    @Published private(set) var message = ""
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

    var canStart: Bool { child == nil && phase == "idle" && Self.isEnabled }
    var canObserve: Bool { child != nil && phase == "active" && !stopped && !inFlight }
    var canStop: Bool { child != nil && !stopped && phase != "recovery_required" }
    var canRecover: Bool { child != nil && phase == "recovery_required" }

    /// Only called by the explicit confirmation button in the local sheet.
    func startConfirmed() {
        guard canStart else { return }
        let env = ProcessInfo.processInfo.environment
        guard let node = env["PACK_DESKTOP_FIXTURE_NODE"],
              let repo = env["PACK_DESKTOP_FIXTURE_REPO"],
              node.hasPrefix("/"), repo.hasPrefix("/") else { return }
        let script = URL(fileURLWithPath: repo, isDirectory: true)
            .appendingPathComponent("runtime/computer-use/app-fixture.mjs")
        do {
            let fm = FileManager.default
            let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: false)
            let root = support.appendingPathComponent("Pack/ComputerUseFixture", isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let p = Process()
            let stdin = Pipe()
            let stdout = Pipe()
            p.executableURL = URL(fileURLWithPath: node)
            p.arguments = [script.path, "--fixture-root", root.path]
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
            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                DispatchQueue.main.async { self?.receive(data, id: id) }
            }
            do { try p.run() }
            catch {
                stdout.fileHandleForReading.readabilityHandler = nil
                try? stdin.fileHandleForWriting.close()
                try? stdout.fileHandleForReading.close()
                resetProcess()
                phase = "idle"
                message = "模拟 Runtime 未能启动。请检查开发环境。"
                return
            }
            // The child's own default-deny state accepts only this fixed grant.
            send("authorize")
        } catch {
            message = "无法准备私有模拟会话目录。"
        }
    }

    func observe() {
        guard canObserve else { return }
        inFlight = true
        send("observe")
    }

    func stop() {
        guard child != nil, !stopped else { return }
        stopped = true
        phase = "draining"
        send("stop")
        watchStop()
    }

    func recover() {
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
                message = "旧执行主体或互斥状态尚未确认；不会自动重启。"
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
        message = clean ? "模拟会话已停止，进程已退出。" :
            "模拟 Runtime 未提供可靠退出回执；保留互斥标记，禁止自动恢复。"
    }

    private func resetProcess() {
        stopWatch?.cancel()
        stopWatch = nil
        output?.readabilityHandler = nil
        try? output?.close()
        try? input?.close()
        output = nil
        input = nil
        child = nil
        runID = nil
    }
}

struct AgentDesktopFixtureView: View {
    @StateObject private var model = AgentDesktopFixtureModel.shared
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Computer Use · 仅模拟测试").font(.headline)
            Text("Agent：synthetic-agent（测试身份）")
            Text("任务：#19（合成任务，不连接真实 Hub）")
            Text("目标：com.example.PackFixture / pack-fixture-window")
            Text("范围：仅 readAX；30 秒，最多 4 次操作。")
            Text("状态：\(model.phase)\(model.inFlight ? " · 执行中" : "")")
                .font(.system(.body, design: .monospaced))
            if model.observed { Text("模拟 AX 操作已收到回执（内容未外发）。") }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
            HStack {
                Button("审阅并授权") { confirm = true }.disabled(!model.canStart)
                Button("模拟读取") { model.observe() }.disabled(!model.canObserve)
                Button("停止") { model.stop() }.disabled(!model.canStop)
                Button("重新检查退出") { model.recover() }.disabled(!model.canRecover)
            }
            Text("不读取真实窗口、不使用真实账号或凭证、不申请系统权限。生产后端保持关闭。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 540)
        .confirmationDialog("仅授权上述合成窗口的只读模拟操作？",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button("明确授权并启动") { model.startConfirmed() }
            Button("拒绝", role: .cancel) {}
        }
        .onDisappear { model.stop() }
    }
}
#endif
