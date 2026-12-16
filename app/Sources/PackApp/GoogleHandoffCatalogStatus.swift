import Foundation

/// Timestamped directory evidence, not a presence client and not a delete
/// or dispatch capability. A fresh Drive read means only "listed on this
/// read", not online or reachable. Cached items belong to one login epoch.
struct GoogleHandoffCatalogStatus {
    struct Request: Equatable {
        fileprivate let epoch: UUID
        fileprivate let id: UUID
    }

    struct Snapshot: Equatable {
        let count: Int
        let checkedAt: Date
        fileprivate let tick: TimeInterval
    }

    enum Phase: Equatable { case notRead, reading, checked, stale, failed }

    struct Review {
        let phase: Phase
        let last: Snapshot?
        var canSelectListedDevice: Bool { phase == .checked }

        func recipient(id: String, in currentlyListed: [PackMac]) -> PackMac? {
            guard canSelectListedDevice, last?.count == currentlyListed.count else { return nil }
            return currentlyListed.first { $0.id == id }
        }

        var title: String {
            switch phase {
            case .notRead: return "交接名录尚未读取"
            case .reading: return "正在核对交接名录"
            case .checked: return "刚核对的登记 · \(last?.count ?? 0) 台其他 Mac"
            case .stale: return "交接名录已过期，请刷新"
            case .failed: return "交接名录未核对，请重试"
            }
        }

        var evidence: String? {
            guard let last else { return nil }
            let time = last.checkedAt.formatted(date: .abbreviated, time: .standard)
            return phase == .checked
                ? "上次读取：\(time)（本机时间）"
                : "上次读取：\(time) · 当时列出 \(last.count) 台其他 Mac（本机时间）"
        }

        static let limits = "只核对 Google 交接登记及公钥。其他 Mac 是否在线或已撤销没有核实，退出本机不会撤销登记。"
    }

    static let maxAge: TimeInterval = 300
    private var epoch: UUID?
    private var pending: Request?
    private var last: Snapshot?
    private var failed = false

    mutating func begin(epoch: UUID) -> Request {
        if self.epoch != epoch {
            self = Self()
            self.epoch = epoch
        }
        let request = Request(epoch: epoch, id: UUID())
        pending = request
        failed = false
        return request
    }

    @discardableResult
    mutating func accepted(_ request: Request, count: Int, at date: Date, uptime: TimeInterval) -> Bool {
        guard epoch == request.epoch, request == pending else { return false }
        pending = nil
        guard count >= 0, uptime.isFinite, uptime >= 0,
              last.map({ uptime >= $0.tick }) ?? true else {
            failed = true
            return false
        }
        last = Snapshot(count: count, checkedAt: date, tick: uptime)
        return true
    }

    mutating func reject(_ request: Request) {
        guard request == pending, epoch == request.epoch else { return }
        pending = nil
        failed = true
    }

    mutating func clear() { self = Self() }

    func review(epoch: UUID?, uptime: TimeInterval) -> Review {
        guard let epoch, epoch == self.epoch else { return Review(phase: .notRead, last: nil) }
        if pending != nil { return Review(phase: .reading, last: last) }
        if failed { return Review(phase: .failed, last: last) }
        guard let last else { return Review(phase: .notRead, last: nil) }
        let elapsed = uptime - last.tick
        return Review(phase: elapsed.isFinite && elapsed >= 0 && elapsed < Self.maxAge ? .checked : .stale, last: last)
    }
}
