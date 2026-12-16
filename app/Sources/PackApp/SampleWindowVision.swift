import Foundation
import CoreGraphics
import CoreText
import Vision

/// A second, independent source of advice, NOT Freefall's fake:demo.
/// There is no initializer for a captured image, file, URL or external label.
enum SampleWindowVision {
    typealias Sample = FreefallFixtureBridge.Sample
    typealias Request = FreefallFixtureBridge.Request
    typealias Scope = SingleWindowReadScope<Sample>

    enum Layout: Sendable {
        case left, right
        var flipped: Layout { self == .left ? .right : .left }
    }

    struct Frame: Sendable {
        let id = UUID()
        let sample: Sample
        let layout: Layout
        let image: CGImage

        init?(sample: Sample, layout: Layout) {
            guard let raster = SampleWindowVision.render(sample: sample, layout: layout) else { return nil }
            self.sample = sample
            self.layout = layout
            self.image = raster
        }
    }

    struct Observation {
        let text: String
        let confidence: Float
        /// Vision normalized coordinates, bottom left.
        let box: CGRect
    }

    struct Reading: Sendable {
        let permission: Scope.FramePass
        /// View normalized coordinates, top left. Never display or OS coordinates.
        let highlight: CGRect

        fileprivate init(permission: Scope.FramePass, highlight: CGRect) {
            self.permission = permission
            self.highlight = highlight
        }
    }

    static func label(_ sample: Sample) -> String {
        sample == .compose ? "GENERATE" : "EXPORT"
    }

    /// No access to layout, expected points or a fixed fallback position.
    /// Reject ambiguity before checking confidence, including a weak duplicate.
    static func locate(_ observations: [Observation], sample: Sample) -> CGRect? {
        let matches = observations.filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == label(sample)
        }
        guard matches.count == 1, let item = matches.first,
              item.confidence.isFinite, (0.72...1).contains(item.confidence) else { return nil }
        let b = item.box
        guard b.origin.x.isFinite, b.origin.y.isFinite, b.size.width.isFinite, b.size.height.isFinite,
              (0.06...0.42).contains(b.size.width), (0.0375...0.27).contains(b.size.height),
              b.minX >= 0.025, b.maxX <= 0.975, b.minY >= 0.06, b.maxY <= 0.45,
              b.maxX <= 0.5 || b.minX >= 0.5 else { return nil }
        return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }

    /// Rasterize a synthetic panel in memory. The same immutable image is used
    /// by Image and Vision. No text or label geometry is passed to the OCR engine.
    private static func render(sample: Sample, layout: Layout) -> CGImage? {
        guard let context = CGContext(data: nil, width: 960, height: 320, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        func panel(_ rect: CGRect, gray: CGFloat) {
            context.setFillColor(gray: gray, alpha: 1)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 18, cornerHeight: 18, transform: nil))
            context.fillPath()
        }
        func title(_ text: String, at center: CGPoint, size: CGFloat) {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.08, alpha: 1)
            ]
            let string = NSAttributedString(string: text, attributes: attrs)
            let line = CTLineCreateWithAttributedString(string as CFAttributedString)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            context.textPosition = CGPoint(x: center.x - bounds.midX, y: center.y - bounds.midY)
            CTLineDraw(line, context)
        }
        context.setFillColor(gray: 0.93, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 320))
        let x: CGFloat = layout == .left ? 240 : 720
        panel(CGRect(x: 40, y: 174, width: 880, height: 116), gray: 0.86)
        title("PREVIEW", at: CGPoint(x: 480, y: 232), size: 36)
        panel(CGRect(x: x - 200, y: 30, width: 400, height: 110), gray: 1)
        title(label(sample), at: CGPoint(x: x, y: 85), size: 48)
        return context.makeImage()
    }
}

/// Serial, non-main worker. Only an internally created sample frame can enter;
/// strings, observations and pixels never go to Python, chat or the Hub.
actor SampleWindowVisionWorker {
    static let shared = SampleWindowVisionWorker()

    func inspect(_ frame: SampleWindowVision.Frame,
                 for request: FreefallFixtureBridge.Request,
                 permission: SampleWindowVision.Scope.FramePass) -> SampleWindowVision.Reading? {
        guard !Task.isCancelled, frame.sample == request.sample,
              permission.claim(window: frame.sample, sourceID: frame.id, frameID: frame.id,
                               requestID: request.id, now: ContinuousClock().now)
        else { return nil }
        return autoreleasepool {
            guard let observations = OnDeviceLabelScan.read(frame.image, chinese: false),
                  permission.canDeliver(at: ContinuousClock().now),
                  let highlight = SampleWindowVision.locate(observations, sample: request.sample)
            else { return nil }
            return .init(permission: permission, highlight: highlight)
        }
    }
}


/// No paths, files, logs or provider APIs. Callers discard any text that
/// isn't the requested exact label. Observations never reach view state.
enum OnDeviceLabelScan {
    static func read(_ image: CGImage, chinese: Bool) -> [SampleWindowVision.Observation]? {
        guard !Task.isCancelled else { return nil }
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .accurate
        recognition.usesLanguageCorrection = false
        recognition.recognitionLanguages = chinese ? ["zh-Hans", "en-US"] : ["en-US"]
        recognition.usesCPUOnly = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([recognition]) } catch { return nil }
        guard !Task.isCancelled, let results = recognition.results else { return nil }
        return results.compactMap { result in
            guard let best = result.topCandidates(1).first else { return nil }
            return .init(text: best.string, confidence: best.confidence, box: result.boundingBox)
        }
    }
}
