import Foundation

/// Offline protocol fixture, NOT a Drive adapter. A v2 listing cannot supply
/// the trusted account-wide, full-lifetime reference journals required here.
/// IDs are synthetic UUIDs, not file locators. There is no apply/delete path.
enum WorkspaceRetentionInventory {
    struct Scope: Equatable {
        let account: UUID
        let client: UUID
        let generation: UUID
    }

    enum Source: Hashable {
        case uploads, manualBackups, media
        case space(UUID), device(UUID)

        var label: String {
            switch self {
            case .uploads: return "uploads"
            case .manualBackups: return "manual"
            case .media: return "media"
            case .space(let id): return "space:" + id.uuidString
            case .device(let id): return "device:" + id.uuidString
            }
        }
    }

    struct Event: Equatable {
        enum Kind: String {
            // Only this exact pair, in order, in the uploads journal can
            // establish a positively abandoned, never-published v2 staging block.
            case stagedV2Block, confirmedAbortBeforePublication
            // Every other observation protects the object indefinitely, even
            // after an old reference was removed or a conflict was resolved.
            case referenced, released, draft, activeChunk, pendingRestore
            case lostAcknowledgement, unsynced, unknown
        }

        let object: UUID
        let kind: Kind
    }

    struct Observation {
        let scope: Scope
        let tick: UInt64
        var journals: [Source: [Event]]

        // The fixture authority commits to each ordered journal from inception,
        // including empty journals, independently of the two inventory reads.
        // Digests bind contents to a namespace; they do NOT authorize anything.
        func digest(for source: Source) -> String {
            var data = Data("pack-retention-fixture-v1|\(scope.account)|\(scope.client)|\(scope.generation)|\(source.label)\n".utf8)
            for event in journals[source] ?? [] {
                data.append(contentsOf: "\(event.object)|\(event.kind.rawValue)\n".utf8)
            }
            return WorkspaceHistory.hexDigest(data)
        }
    }

    struct Anchor: Equatable {
        let scope: Scope
        let spaces: Set<UUID>
        let devices: Set<UUID>
        var digests: [Source: String]

        fileprivate func verify(_ observation: Observation) throws {
            var required: Set<Source> = [.uploads, .manualBackups, .media]
            required.formUnion(spaces.map { Source.space($0) })
            required.formUnion(devices.map { Source.device($0) })
            guard !spaces.isEmpty, !devices.isEmpty, observation.scope == scope,
                  Set(digests.keys) == required, Set(observation.journals.keys) == required,
                  required.allSatisfy({ digests[$0] == observation.digest(for: $0) })
            else { throw Issue.incompleteOrChanged }
        }
    }

    enum Issue: Error { case incompleteOrChanged, stale }

    struct Preview {
        fileprivate let anchor: Anchor
        fileprivate let started: UInt64
        fileprivate let observed: UInt64
        fileprivate let candidates: Set<UUID>

        var reviewCount: Int { candidates.count }

        // Force a third check against the current authoritative inventory before
        // exposing even synthetic IDs. This is a dry run, not a deletion grant.
        func review(_ latest: Observation, against current: Anchor, now: UInt64) throws -> Set<UUID> {
            guard current == anchor else { throw Issue.incompleteOrChanged }
            guard latest.tick > observed, latest.tick == now, now - started <= 30
            else { throw Issue.stale }
            try current.verify(latest)
            return candidates
        }
    }

    static func preview(first: Observation, second: Observation, against anchor: Anchor,
                        now: UInt64) throws -> Preview {
        // Monotonic ticks supplied by the synthetic authority, never a device's
        // wall clock. Staleness never makes an object more eligible.
        guard first.tick < second.tick, second.tick == now, now - first.tick <= 30
        else { throw Issue.stale }
        try anchor.verify(first)
        try anchor.verify(second)

        var receipts: [UUID: [Event.Kind]] = [:]
        var protected = Set<UUID>()
        for (source, events) in second.journals {
            for event in events {
                if source == .uploads {
                    receipts[event.object, default: []].append(event.kind)
                } else {
                    protected.insert(event.object)
                }
            }
        }
        let candidates = Set(receipts.keys.filter { id in
            !protected.contains(id) && receipts[id] == [.stagedV2Block, .confirmedAbortBeforePublication]
        })
        return Preview(anchor: anchor, started: first.tick, observed: second.tick, candidates: candidates)
    }
}
