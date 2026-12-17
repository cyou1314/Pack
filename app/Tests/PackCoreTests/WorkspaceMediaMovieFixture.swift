import AVFoundation
import CoreGraphics
import Foundation
import XCTest

/// No outside asset, model or account. Use the same AVAssetWriter strategy
/// as the chat receipt test, with a 9:16 portrait fixture for workspace export.
enum WorkspaceMediaMovieFixture {
    private enum Issue: Error { case encoding, decoding, timeout }

    static func make(in folder: URL) async throws -> URL {
        let url = folder.appendingPathComponent("portrait.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 360, AVVideoHeightKey: 640,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                    kCVPixelBufferWidthKey as String: 360, kCVPixelBufferHeightKey as String: 640]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        guard writer.canAdd(input) else { throw Issue.encoding }
        writer.add(input)
        guard writer.startWriting() else { throw Issue.encoding }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let until = Date().addingTimeInterval(15)
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData {
                guard Date() < until else { throw Issue.timeout }
                try await Task.sleep(for: .milliseconds(10))
            }
            var ref: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &ref) == kCVReturnSuccess, let buffer = ref else {
                throw Issue.encoding
            }
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Issue.encoding }
            do {
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let base = CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetHeight(buffer) == 640
                else { throw Issue.encoding }
                let row = CVPixelBufferGetBytesPerRow(buffer)
                memset(base, 18, row * CVPixelBufferGetHeight(buffer))
                // Move a bright stripe down the frame over five seconds.
                memset(base.advanced(by: row * 60 * i), 230, row * 60)
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 2)) else {
                throw Issue.encoding
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 5, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Issue.encoding }
        return url
    }

    static func decode(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 5.0, accuracy: 0.05)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
        let reader = AVAssetImageGenerator(asset: asset)
        reader.requestedTimeToleranceBefore = .zero
        reader.requestedTimeToleranceAfter = .zero
        for second in [0, 4] {
            let time = CMTime(value: Int64(second), timescale: 1)
            // Use the actual generator, but do not wait indefinitely for a
            // synthetic fixture frame if AVFoundation never calls back.
            let frame: (image: CGImage, actualTime: CMTime) = try await WorkspaceMediaFrameAwait.read(
                timeout: .seconds(12),
                start: { complete in
                    reader.generateCGImageAsynchronously(for: time) { image, actualTime, issue in
                        if let issue {
                            complete(.failure(issue))
                        } else if let image {
                            complete(.success((image, actualTime)))
                        } else {
                            complete(.failure(Issue.decoding))
                        }
                    }
                },
                cancel: { reader.cancelAllCGImageGeneration() }
            )
            XCTAssertEqual(frame.image.width, 360)
            XCTAssertEqual(frame.image.height, 640)
            XCTAssertEqual(frame.actualTime.seconds, Double(second), accuracy: 0.51)
        }
        return duration
    }
}
