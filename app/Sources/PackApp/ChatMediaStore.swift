import AVFoundation
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum ChatMediaFile {
    static func decode(_ raw: Data, expected: MediaPlan? = nil) throws -> CGImage {
        guard !raw.isEmpty, raw.count <= ArkMedia.imageMax,
              let src = CGImageSourceCreateWithData(raw as CFData, nil), CGImageSourceGetCount(src) == 1,
              let type = CGImageSourceGetType(src) as String?,
              [UTType.jpeg.identifier, UTType.png.identifier, UTType.webP.identifier].contains(type),
              let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(w), (1...4096).contains(h),
              let bitmap = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete
        else { throw ChatMediaError.badFile }
        if let expected {
            guard type == UTType.jpeg.identifier, "\(w)x\(h)" == expected.size else { throw ChatMediaError.badFile }
        }
        return bitmap
    }

    // Take only the current attachment's pixels, not a path that could change or
    // the source metadata. This exact new JPEG is previewed, hashed and sent.
    static func reference(_ raw: Data, plan: MediaPlan) throws -> Data {
        _ = try decode(raw)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 2048]
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw ChatMediaError.badFile }
        let ratio = Double(image.width) / Double(image.height)
        guard min(image.width, image.height) > 14, (0.0625...16.0).contains(ratio) else { throw ChatMediaError.badFile }
        if plan.kind == .video {
            guard min(image.width, image.height) >= 300, (0.4...2.5).contains(ratio) else { throw ChatMediaError.badFile }
            let faces = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([faces])
            guard faces.results?.isEmpty == true else { throw ChatMediaError.blocked }
        }
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ChatMediaError.badFile }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(writer), output.length <= ArkMedia.imageMax else { throw ChatMediaError.badFile }
        return output as Data
    }

    static func movie(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    static func validateMovie(_ url: URL, bytes: Data, plan: MediaPlan) async throws {
        guard bytes.count >= 16, bytes.count <= ArkMedia.movieMax, bytes[4..<8] == Data("ftyp".utf8),
              ["isom", "iso2", "mp41", "mp42", "avc1"].contains(String(decoding: bytes[8..<12], as: UTF8.self))
        else { throw ChatMediaError.badFile }
        let asset = movie(url)
        let seconds = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard audio.isEmpty, seconds.isFinite, abs(seconds - Double(plan.seconds)) <= 0.5,
              tracks.count == 1, let track = tracks.first, try await asset.load(.isPlayable)
        else { throw ChatMediaError.badFile }
        let size = try await track.load(.naturalSize)
        guard size.width == (plan.portrait ? 720 : 1280), size.height == (plan.portrait ? 1280 : 720) else {
            throw ChatMediaError.badFile
        }
        _ = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
    }
}

/// A private trial-local box. It is deliberately outside the portable agent-file
/// allowlist, yet makes a destination non-empty for the existing restore guard.
struct ChatMediaStore {
    let session: PackTrialLaunch.Session
    private let fm = FileManager.default
    private var directory: URL { session.workspace.appendingPathComponent("Agents/ChatMedia", isDirectory: true) }
    #if DEBUG
    private let testAfterImagePublish: (() throws -> Void)?
    #endif

    init(session: PackTrialLaunch.Session) {
        self.session = session
        #if DEBUG
        testAfterImagePublish = nil
        #endif
    }

    #if DEBUG
    // Local test dependency only. No production constructor, environment,
    // workspace state or network value can opt into this interruption.
    init(session: PackTrialLaunch.Session, testAfterImagePublish: @escaping () throws -> Void) {
        self.session = session
        self.testAfterImagePublish = testAfterImagePublish
    }
    #endif

    func url(_ card: MediaCard, reference: Bool = false) -> URL {
        let suffix = reference ? ".ref.jpg" : (card.plan.kind == .image ? ".jpg" : ".mp4")
        return directory.appendingPathComponent(card.id.uuidString + suffix)
    }

    private func privateDirectory(_ dir: URL, create: Bool) throws {
        if create && !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let values = try fm.attributesOfItem(atPath: dir.path)
        guard values[.type] as? FileAttributeType == .typeDirectory,
              (values[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = values[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0
        else { throw ChatMediaError.unavailable }
    }

    private func locked<T>(_ action: (Int32) throws -> T) throws -> T {
        try privateDirectory(session.workspace, create: false)
        try privateDirectory(directory.deletingLastPathComponent(), create: true)
        try privateDirectory(directory, create: true)
        let fd = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard fd >= 0 else { throw ChatMediaError.unavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ChatMediaError.stale }
        defer { flock(fd, LOCK_UN) }
        let result = try action(fd)
        guard fsync(fd) == 0 else { throw ChatMediaError.unavailable }
        return result
    }

    private func write(_ data: Data, to url: URL) throws {
        let tmp = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ChatMediaError.unavailable
        }
        defer { try? fm.removeItem(at: tmp) }
        let output = try FileHandle(forWritingTo: tmp)
        try output.write(contentsOf: data)
        try output.synchronize()
        try output.close()
        guard rename(tmp.path, url.path) == 0 else { throw ChatMediaError.unavailable }
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ChatMediaError.badFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o170000 == 0o100000, info.st_mode & 0o077 == 0, info.st_size > 0,
              info.st_size <= limit, let bytes = try handle.read(upToCount: limit + 1), bytes.count == info.st_size
        else { throw ChatMediaError.badFile }
        return bytes
    }

    func bytes(_ card: MediaCard, reference: Bool = false) throws -> Data {
        try privateDirectory(directory.deletingLastPathComponent(), create: false)
        try privateDirectory(directory, create: false)
        let bytes = try read(url(card, reference: reference), limit: reference || card.plan.kind == .image
            ? ArkMedia.imageMax : ArkMedia.movieMax)
        guard mediaDigest(bytes) == (reference ? card.reference : card.output) else { throw ChatMediaError.badFile }
        return bytes
    }

    func all() throws -> [MediaCard] {
        guard fm.fileExists(atPath: directory.path) else { return [] }
        try privateDirectory(directory.deletingLastPathComponent(), create: false)
        try privateDirectory(directory, create: false)
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        guard files.count <= 500 else { throw ChatMediaError.limit }
        return try files.map { file in
            let card = try JSONDecoder().decode(MediaCard.self, from: read(file, limit: 32768))
            guard card.trial == session.id, card.id.uuidString + ".json" == file.lastPathComponent, card.valid
            else { throw ChatMediaError.invalid }
            return card
        }.sorted { $0.created < $1.created }
    }

    private func imageCommitURL(_ card: MediaCard) -> URL {
        directory.appendingPathComponent(card.id.uuidString + ".image-commit-v1")
    }

    /// Only a saved, matching receipt can finish an interrupted local image
    /// commit. This never retries generation or infers success from a stray file.
    func recoverImageCompletions() throws {
        guard fm.fileExists(atPath: directory.path) else { return }
        try privateDirectory(directory.deletingLastPathComponent(), create: false)
        try privateDirectory(directory, create: false)
        guard try fm.contentsOfDirectory(atPath: directory.path).contains(where: {
            $0.hasSuffix(".image-commit-v1")
        }) else { return }
        try locked { fd in
            for prior in try all() where prior.status == .invalidOutput && prior.plan.kind == .image {
                let receipt = imageCommitURL(prior)
                guard let raw = try? read(receipt, limit: 32768),
                      let next = try? JSONDecoder().decode(MediaCard.self, from: raw),
                      next.status == .completed, next.valid, next.follows(prior),
                      let data = try? bytes(next),
                      (try? ChatMediaFile.decode(data, expected: prior.plan)) != nil else { continue }
                try write(raw, to: directory.appendingPathComponent(prior.id.uuidString + ".json"))
                guard fsync(fd) == 0 else { throw ChatMediaError.unavailable }
                try? fm.removeItem(at: receipt)
            }
        }
    }

    /// Commit by comparing against the last on-disk record, not a view's cache.
    /// Persist uncertainty (and its hold) BEFORE a non-idempotent external POST.
    func save(_ card: MediaCard, replacing old: MediaCard? = nil, data: Data? = nil) throws {
        try commit(card, replacing: old, data: data, localReview: false)
    }

    /// Never create a durable reusable review for a volatile character draft.
    /// Its first durable state is the unrepeatable claim, before crossing the wire.
    func claimCharacter(_ card: MediaCard, from review: MediaCard, jpeg: Data?) throws {
        guard review.valid, review.status == .review, card.status == .uncertain,
              card.plan.kind == .image else { throw ChatMediaError.stale }
        try commit(card, replacing: review, data: jpeg, localReview: true)
    }

    private func commit(_ card: MediaCard, replacing old: MediaCard?, data: Data?, localReview: Bool) throws {
        try locked { fd in
            let prior = try all()
            let creating = old == nil || localReview
            let expectedOnDisk: MediaCard? = localReview ? nil : old
            guard card.valid, card.follows(old),
                  (data != nil) == (creating ? card.reference != nil : card.status == .completed),
                  card.trial == session.id, prior.first(where: { $0.id == card.id }) == expectedOnDisk else {
                throw ChatMediaError.stale
            }
            if old == nil || old?.status == .review && card.status == .uncertain {
                let active = prior.filter { $0.id != card.id && $0.account != nil }
                if old != nil {
                    let spent = active.reduce(0) { sum, item in
                        let held = item.status == .uncertain || item.status == .polling || item.status == .downloading
                        let recent = item.submitted.map { $0.timeIntervalSinceNow > -86400 } ?? true
                        return sum + ((held || recent) && item.status != .rejected ? item.plan.holdFen : 0)
                    }
                    guard spent + card.plan.holdFen <= 2400 else { throw ChatMediaError.limit }
                }
                let used = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]).reduce(0) {
                    $0 + ((try $1.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
                }
                let pending = active.filter { [.uncertain, .polling, .downloading].contains($0.status) }
                    .reduce(0) { $0 + ($1.plan.kind == .image ? ArkMedia.imageMax + 32768 : ArkMedia.movieMax) }
                // An image submission also reserves one bounded completion receipt.
                let resultSpace = old == nil ? 0 : (card.plan.kind == .image ? ArkMedia.imageMax + 32768 : ArkMedia.movieMax)
                let need = resultSpace + (creating ? (data?.count ?? 0) : 0)
                guard (!creating || prior.count < 500), used + pending + need + 32768 <= 512 * 1024 * 1024
                else { throw ChatMediaError.limit }
            }
            let record = try JSONEncoder().encode(card)
            var imageReceipt: URL?
            if let data {
                guard mediaDigest(data) == (creating ? card.reference : card.output) else { throw ChatMediaError.invalid }
                if card.plan.kind == .image, old?.status == .invalidOutput, card.status == .completed {
                    let receipt = imageCommitURL(card)
                    try write(record, to: receipt)
                    guard fsync(fd) == 0 else { throw ChatMediaError.unavailable }
                    imageReceipt = receipt
                }
                try write(data, to: url(card, reference: creating))
                #if DEBUG
                if imageReceipt != nil { try testAfterImagePublish?() }
                #endif
            }
            try write(record, to: directory.appendingPathComponent(card.id.uuidString + ".json"))
            if let imageReceipt {
                guard fsync(fd) == 0 else { throw ChatMediaError.unavailable }
                try? fm.removeItem(at: imageReceipt)
            }
        }
    }

    func verifyVideo(_ data: Data, plan: MediaPlan) async throws {
        guard data.count <= ArkMedia.movieMax else { throw ChatMediaError.badFile }
        let file = directory.appendingPathComponent(UUID().uuidString + ".check.mp4")
        try locked { _ in try write(data, to: file) }
        defer { try? fm.removeItem(at: file) }
        try await ChatMediaFile.validateMovie(file, bytes: data, plan: plan)
    }
}
