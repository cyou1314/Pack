import CoreServices
import CryptoKit
import Darwin
import Foundation

/// Byte fingerprints are transient and never logged or copied into Pack data.
enum FreefallNativeBundleAudit {
    static let maximumExpandedBytes = 1_073_741_824
    static let maximumEntries = 60_000
    static let quarantineAttribute = "com.apple.quarantine"

    enum Entry: Equatable {
        case directory
        case link(String)
        case regular(size: Int, mode: UInt16, digest: String)
    }

    struct Snapshot: Equatable {
        let entries: [String: Entry]
        let quarantine: [String: Data]
    }

    static func quarantineMark(at url: URL) throws -> Data? {
        let size = url.path.withCString { getxattr($0, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW) }
        if size < 0 {
            if errno == ENOATTR { return nil }
            throw FreefallDeploymentError.invalidBundle
        }
        guard (1...4096).contains(size) else { throw FreefallDeploymentError.invalidBundle }
        var buffer = Data(count: size)
        let n = buffer.withUnsafeMutableBytes { bytes in
            url.path.withCString { getxattr($0, quarantineAttribute, bytes.baseAddress, size, 0, XATTR_NOFOLLOW) }
        }
        guard n == size else { throw FreefallDeploymentError.invalidBundle }
        return buffer
    }

    static func ensureQuarantineIfAbsent(at target: URL, source: URL) throws {
        if try quarantineMark(at: target) != nil { return }
        // Set through Launch Services, not by inventing or removing flag bits.
        let properties: [String: Any] = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "Pack",
            kLSQuarantineDataURLKey as String: source,
            kLSQuarantineTimeStampKey as String: Date()
        ]
        try (target as NSURL).setResourceValue(properties, forKey: .quarantinePropertiesKey)
        guard try quarantineMark(at: target) != nil else { throw FreefallDeploymentError.invalidBundle }
    }

    static func snapshot(at app: URL, cancelled: () -> Bool) throws -> Snapshot {
        var root = stat()
        guard lstat(app.path, &root) == 0, kind(root) == mode_t(S_IFDIR),
              root.st_flags & UInt32(SF_DATALESS) == 0 else { throw FreefallDeploymentError.invalidBundle }
        var recorded: [String: Entry] = [:]
        var marks: [String: Data] = [:]
        if let rootMark = try quarantineMark(at: app) { marks[""] = rootMark }
        var bytes = 0
        var pending: [(URL, String, Int)] = [(app, "", 0)]
        let fm = FileManager.default
        while let (directory, prefix, depth) = pending.popLast() {
            if cancelled() { throw FreefallDeploymentError.cancelled }
            guard depth < 40 else { throw FreefallDeploymentError.invalidBundle }
            let children = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for child in children {
                if cancelled() { throw FreefallDeploymentError.cancelled }
                let name = child.lastPathComponent
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                      name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
                else { throw FreefallDeploymentError.invalidBundle }
                let path = prefix.isEmpty ? name : prefix + "/" + name
                guard path.utf8.count < 1024, recorded.count < maximumEntries, recorded[path] == nil else {
                    throw FreefallDeploymentError.invalidBundle
                }
                var file = stat()
                guard lstat(child.path, &file) == 0, root.st_dev == file.st_dev,
                      file.st_flags & UInt32(SF_DATALESS) == 0, (file.st_mode & 0o6000) == 0 else {
                    throw FreefallDeploymentError.invalidBundle
                }
                switch kind(file) {
                case mode_t(S_IFDIR):
                    recorded[path] = .directory
                    pending.append((child, path, depth + 1))
                case mode_t(S_IFLNK):
                    let target = try fm.destinationOfSymbolicLink(atPath: child.path)
                    guard !target.isEmpty, !target.hasPrefix("/"), target.utf8.count < 1024,
                          target.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                        throw FreefallDeploymentError.invalidBundle
                    }
                    recorded[path] = .link(target)
                case mode_t(S_IFREG):
                    guard file.st_size >= 0, file.st_size <= Int64(maximumExpandedBytes - bytes) else {
                        throw FreefallDeploymentError.invalidBundle
                    }
                    let digest = try hash(from: child, limit: Int(file.st_size), cancelled: cancelled)
                    guard digest.bytes == Int(file.st_size) else { throw FreefallDeploymentError.invalidBundle }
                    bytes += digest.bytes
                    recorded[path] = .regular(size: digest.bytes, mode: UInt16(file.st_mode & 0o777), digest: digest.hex)
                default:
                    throw FreefallDeploymentError.invalidBundle
                }
                if let mark = try quarantineMark(at: child) { marks[path] = mark }
            }
        }
        for (relative, entry) in recorded {
            if case .link = entry, !internalLinkResolves(relative, entries: recorded) {
                throw FreefallDeploymentError.invalidBundle
            }
        }
        return Snapshot(entries: recorded, quarantine: marks)
    }

    static func internalLinkResolves(_ relative: String, entries: [String: Entry]) -> Bool {
        var parts = relative.split(separator: "/").map(String.init)
        var current: [String] = []
        var linkCount = 0
        while !parts.isEmpty && parts.count + current.count < 256 {
            let part = parts.removeFirst()
            if part == "." { continue }
            if part == ".." {
                guard current.popLast() != nil else { return false }
                continue
            }
            let key = (current + [part]).joined(separator: "/")
            guard let entry = entries[key] else { return false }
            switch entry {
            case .link(let target):
                linkCount += 1
                guard linkCount <= 24, !target.hasPrefix("/") else { return false }
                parts = target.split(separator: "/").map(String.init) + parts
            case .directory:
                current.append(part)
            case .regular:
                guard parts.isEmpty else { return false }
                current.append(part)
            }
        }
        return parts.isEmpty && !current.isEmpty
    }

    static func hash(from url: URL, limit: Int, cancelled: () -> Bool) throws -> FreefallDeploymentDigest {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FreefallDeploymentError.invalidBundle }
        defer { _ = Darwin.close(fd) }
        var first = stat()
        guard fstat(fd, &first) == 0, kind(first) == mode_t(S_IFREG),
              first.st_flags & UInt32(SF_DATALESS) == 0, first.st_size <= Int64(limit) else {
            throw FreefallDeploymentError.invalidBundle
        }
        var meter = FreefallDeploymentMeter(maximum: limit)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while !cancelled() {
            let max = meter.maxNextReadWithSentinel
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, max) }
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw FreefallDeploymentError.invalidBundle }
            try meter.add(Data(buffer.prefix(n)))
        }
        if cancelled() { throw FreefallDeploymentError.cancelled }
        var last = stat()
        let result = meter.finish()
        guard fstat(fd, &last) == 0, sameInode(first, last),
              last.st_size == first.st_size, result.bytes == Int(first.st_size),
              last.st_ctimespec.tv_sec == first.st_ctimespec.tv_sec,
              last.st_ctimespec.tv_nsec == first.st_ctimespec.tv_nsec else {
            throw FreefallDeploymentError.invalidBundle
        }
        return result
    }

    static func isThinARM64Executable(at path: URL) -> Bool {
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, kind(info) == mode_t(S_IFREG), info.st_mode & 0o111 != 0 else { return false }
        var header = [UInt8](repeating: 0, count: 16)
        let n = header.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 16) }
        // Thin, little-endian MH_MAGIC_64, CPU_TYPE_ARM64, MH_EXECUTE.
        return n == header.count && header[0..<8].elementsEqual([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 1])
            && header[12..<16].elementsEqual([2, 0, 0, 0])
    }

    static func sameInode(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }
    static func kind(_ info: stat) -> mode_t { info.st_mode & mode_t(S_IFMT) }
}
