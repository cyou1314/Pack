import Foundation
import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// The picker is the only product source. Read just its one regular, materialized
/// file, then strip the container/metadata by rendering into a new raster.
enum LocalScreenshot {
    static let maxBytes = 8 * 1024 * 1024
    static let maxSide = 4096
    static let maxPixels = 8_000_000

    enum Rejected: Error { case notLocal, badFile, limits, format, openFailed(Int32) }

    private enum Kind: String {
        case png, jpeg
        init?(fileExtension: String) {
            switch fileExtension.lowercased() {
            case "png": self = .png
            case "jpg", "jpeg": self = .jpeg
            default: return nil
            }
        }
        var type: UTType { self == .png ? .png : .jpeg }
    }

    static func load(_ selected: URL) throws -> CGImage {
        guard selected.isFileURL, selected.host == nil || selected.host == "" || selected.host == "localhost"
        else { throw Rejected.notLocal }
        guard Kind(fileExtension: selected.pathExtension) != nil else { throw Rejected.format }
        // This function never suspends: the policy applies only to its current
        // thread and is restored before returning. No File Provider hydration.
        let policyType = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let old = getiopolicy_np(policyType, scope)
        guard old >= 0,
              setiopolicy_np(policyType, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Rejected.notLocal }
        defer { _ = setiopolicy_np(policyType, scope, old) }
        let opened = selected.startAccessingSecurityScopedResource()
        defer { if opened { selected.stopAccessingSecurityScopedResource() } }
        let components = selected.standardizedFileURL.pathComponents.map { $0.lowercased() }
        let managed = zip(components, components.dropFirst()).contains {
            $0.0 == "library" && ($0.1 == "cloudstorage" || $0.1 == "mobile documents")
        }
        guard !managed else { throw Rejected.notLocal }
        let traits = try selected.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
        guard traits.volumeIsLocal == true, traits.isUbiquitousItem != true else {
            throw Rejected.notLocal
        }
        var initial = stat()
        guard lstat(selected.path, &initial) == 0,
              (initial.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (initial.st_flags & UInt32(SF_DATALESS)) == 0 else { throw Rejected.badFile }
        guard initial.st_size > 0, initial.st_size <= Int64(maxBytes) else { throw Rejected.limits }

        // No symlink at any component, no waiting for a named pipe, and no fd
        // passed to future processes. Recheck both descriptor and local volume.
        let literal = selected.path
        // Foundation may spell even a canonical /private/var or /private/tmp
        // URL using one of macOS's two system-owned aliases. Expand only those
        // exact leading components; never realpath a user-selected filename.
        let openPath = literal.hasPrefix("/var/") || literal.hasPrefix("/tmp/") ? "/private" + literal : literal
        let fd = Darwin.open(openPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw Rejected.openFailed(errno) }
        defer { Darwin.close(fd) }
        var openedStat = stat()
        var volume = statfs()
        guard fstat(fd, &openedStat) == 0, fstatfs(fd, &volume) == 0,
              (volume.f_flags & UInt32(MNT_LOCAL)) != 0,
              (openedStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (openedStat.st_flags & UInt32(SF_DATALESS)) == 0,
              openedStat.st_dev == initial.st_dev, openedStat.st_ino == initial.st_ino,
              openedStat.st_size == initial.st_size, openedStat.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              openedStat.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
        else { throw Rejected.badFile }

        var bytes = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while !Task.isCancelled {
            let size = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if size == 0 { break }
            if size < 0 && errno == EINTR { continue }
            guard size > 0, size <= maxBytes - bytes.count else { throw Rejected.badFile }
            bytes.append(contentsOf: chunk.prefix(size))
        }
        var finalStat = stat()
        guard !Task.isCancelled, fstat(fd, &finalStat) == 0,
              finalStat.st_size == openedStat.st_size, bytes.count == Int(openedStat.st_size),
              finalStat.st_mtimespec.tv_sec == openedStat.st_mtimespec.tv_sec,
              finalStat.st_mtimespec.tv_nsec == openedStat.st_mtimespec.tv_nsec
        else { throw Rejected.badFile }
        return try decode(bytes, fileExtension: selected.pathExtension)
    }

    static func decode(_ data: Data, fileExtension: String) throws -> CGImage {
        guard !data.isEmpty, data.count <= maxBytes else { throw Rejected.limits }
        guard let kind = Kind(fileExtension: fileExtension) else { throw Rejected.format }
        let raw = Array(data)
        let size = kind == .png ? pngSize(raw) : jpegSize(raw)
        guard let size else { throw Rejected.format }
        guard (1...maxSide).contains(size.0), (1...maxSide).contains(size.1),
              size.0 <= maxPixels / size.1 else { throw Rejected.limits }

        // Only now can ImageIO parse properties, then decode. Its dimensions
        // must agree with the bounded container dimensions. No animation, EXIF
        // rotation or secondary frame is made available to the view or Vision.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == kind.type.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
              (props[kCGImagePropertyPixelWidth as String] as? Int) == size.0,
              (props[kCGImagePropertyPixelHeight as String] as? Int) == size.1,
              (props[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == size.0, image.height == size.1, !Task.isCancelled
        else { throw Rejected.format }
        guard let raster = CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Rejected.badFile }
        raster.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(size.0), height: CGFloat(size.1)))
        guard !Task.isCancelled, let copied = raster.makeImage() else { throw Rejected.badFile }
        return copied
    }

    private static let pngCRCTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        return crc
    }

    private static func pngSize(_ b: [UInt8]) -> (Int, Int)? {
        guard b.count >= 45, b.prefix(8).elementsEqual([137,80,78,71,13,10,26,10]) else { return nil }
        func word(_ i: Int) -> Int {
            (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
        }
        var i = 8
        var size: (Int, Int)?
        var data = false
        while i <= b.count - 12 {
            let length = word(i)
            guard length <= b.count - i - 12 else { return nil }
            let tag = word(i + 4)
            let end = i + length + 12
            var checksum: UInt32 = 0xffff_ffff
            for byte in b[(i + 4)..<(end - 4)] {
                checksum = (checksum >> 8) ^ pngCRCTable[Int((checksum ^ UInt32(byte)) & 0xff)]
            }
            guard (checksum ^ 0xffff_ffff) == UInt32(word(end - 4)) else { return nil }
            if i == 8 {
                guard tag == 0x49484452, length == 13 else { return nil } // IHDR
                size = (word(i + 8), word(i + 12))
            } else {
                switch tag {
                case 0x49484452, 0x6163544c, 0x6663544c, 0x66644154: return nil // IHDR, APNG
                case 0x49444154: data = true // IDAT
                case 0x49454e44: return data && length == 0 && end == b.count ? size : nil // IEND
                default: break
                }
            }
            i = end
        }
        return nil
    }

    private static func jpegSize(_ b: [UInt8]) -> (Int, Int)? {
        guard b.count >= 12, b[0] == 0xff, b[1] == 0xd8 else { return nil }
        var i = 2
        var inScan = false, sawScan = false
        var size: (Int, Int)?
        while i < b.count {
            if inScan { while i < b.count && b[i] != 0xff { i += 1 } }
            guard i < b.count, b[i] == 0xff else { return nil }
            while i < b.count && b[i] == 0xff { i += 1 }
            guard i < b.count else { return nil }
            let tag = b[i]
            i += 1
            if inScan && (tag == 0 || (0xd0...0xd7).contains(tag)) { continue }
            inScan = false
            if tag == 0xd9 { return sawScan && i == b.count ? size : nil }
            guard tag != 0, tag != 1, !(0xd0...0xd8).contains(tag), i <= b.count - 2 else { return nil }
            let length = Int(b[i]) * 256 + Int(b[i + 1])
            guard length >= 2, length <= b.count - i else { return nil }
            switch tag {
            case 0xc0, 0xc1, 0xc2: // sequential or progressive 8-bit DCT
                guard size == nil, length >= 8, b[i + 2] == 8 else { return nil }
                size = (Int(b[i + 5]) * 256 + Int(b[i + 6]), Int(b[i + 3]) * 256 + Int(b[i + 4]))
            case 0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf: return nil
            case 0xe2:
                if length >= 6 && b[(i + 2)..<(i + 6)].elementsEqual([77,80,70,0]) { return nil } // MPO
            case 0xda:
                guard size != nil else { return nil }
                sawScan = true
                inScan = true
            default: break
            }
            i += length
        }
        return nil
    }
}
