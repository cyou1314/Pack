import Foundation
import CryptoKit

enum ChatMediaError: Error {
    case invalid, unavailable, uncertain, blocked, stale, limit, badFile
}

struct MediaPlan: Equatable, Codable {
    enum Kind: String, Codable { case image, video }
    let kind: Kind
    let portrait: Bool
    let seconds: Int
    let prompt: String
    var model: String { kind == .image ? "doubao-seedream-5-0-flash-260915" : "doubao-seedance-2-0-260128" }
    var ratio: String { portrait ? "9:16" : "16:9" }
    var size: String { portrait ? "720x1280" : "1280x720" }
    var estimateFen: Int { kind == .image ? 12 : (9936 * seconds + 99) / 100 }
    var holdFen: Int { kind == .image ? 12 : seconds * 120 }

    // Parse only the owner's composer, never received chat, quoted messages or model output.
    static func parse(_ raw: String, references: Int) throws -> Self? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = text.replacingOccurrences(of: "：", with: ":").filter { !$0.isWhitespace }.lowercased()
        func matches(_ pattern: String) -> Bool { compact.range(of: pattern, options: .regularExpression) != nil }
        guard !matches(#"(@|提示词|如何|怎么|能否|能不能|不要生成|别生成|不用生成|为什么|教程|费用|多少钱|举例|假如|是否|[?？])"#),
              matches(#"^(请|请你|帮我|给我|麻烦|再|直接|用|按|参考|把|根据|将|画|绘制|生成|制作|做|生图|来一)"#) else { return nil }
        let video = !matches(#"视频封面|视频海报"#) && matches(#"(生成|做成|制作|做|转为|转成|出|来一).{0,18}(视频|短片|动画)|图生视频"#)
        let image = matches(#"(生成|做成|绘制|画|制作|做|出|来一).{0,16}(图|照片|海报|插画|剧照|画面)|生图|参考图.{0,6}生成一版|画一张"#)
        guard image || video else { return nil }
        guard !matches(#"--[a-z]|[一二三四五六七八九十几两多]+秒|[二三四五六七八九十两多2-9](条|段|个|版)|[0-9]+[～~–至到-][0-9]+秒"#),
              !matches(#"视频封面|视频海报"#) || image,
              references <= 1, references > 0 || !matches(#"(这张|参考图|这幅|上传的图|图生图|图生视频)"#),
              text.utf8.count <= 4000, !matches(#"(21:9|1:1|4:3|3:4|4k|1080p|多张|多版|[二三四五2-9]张)"#)
        else { throw ChatMediaError.invalid }
        var seconds = 0
        if video {
            seconds = 5
            if let span = compact.range(of: #"[0-9.]+(秒|s)"#, options: .regularExpression) {
                guard let requested = Int(compact[span].dropLast()), (4...15).contains(requested)
                else { throw ChatMediaError.invalid }
                seconds = requested
            }
        }
        return Self(kind: video ? .video : .image, portrait: matches(#"(竖屏|竖版|9[:：]16)"#),
                    seconds: seconds, prompt: text)
    }
}

func mediaDigest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

struct MediaCard: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case review, cancelled, uncertain, polling, downloading, failed, completed }
    let id: UUID
    let trial: String
    let room: Int
    let anchor: Int?
    let plan: MediaPlan
    let reference: String?
    let created: Date
    var status: Status = .review
    var account: String?
    var submitted: Date?
    var receipt: String?
    var output: String?
    var tokens: Int?
}

protocol MediaWire {
    func request(_ url: URL, key: String?, body: Data?, limit: Int) async throws -> Data
}

private final class MediaNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ArkWire: MediaWire {
    func request(_ url: URL, key: String?, body: Data?, limit: Int) async throws -> Data {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              key != nil ? url.host == "ark.cn-beijing.volces.com" : ArkMedia.permitsDownload(url)
        else { throw ChatMediaError.invalid }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: MediaNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        if let key { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw ChatMediaError.invalid }
        guard http.statusCode == 200, response.expectedContentLength <= limit else { throw ChatMediaError.uncertain }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ChatMediaError.badFile }
            data.append(byte)
        }
        return data
    }
}

struct ArkMedia {
    let wire: any MediaWire
    private let base = "https://ark.cn-beijing.volces.com/api/v3/"
    static let imageMax = 10 * 1024 * 1024
    static let movieMax = 64 * 1024 * 1024
    enum Response { case image(Data), accepted(String), waiting, failed, download(URL?, Int?) }

    static func validKey(_ value: String) -> Bool {
        (16...256).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func permitsDownload(_ url: URL) -> Bool {
        let allowed = ["ark-content-generation-cn-beijing.tos-cn-beijing.volces.com",
                       "ark-acg-cn-beijing.tos-cn-beijing.volces.com"]
        return url.scheme == "https" && allowed.contains(url.host ?? "") && url.user == nil
            && url.password == nil && url.port == nil && url.fragment == nil && !url.path.isEmpty
    }

    private static func validID(_ id: String) -> Bool {
        id.hasPrefix("cgt-") && (8...128).contains(id.utf8.count)
            && id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
    }

    func submit(_ plan: MediaPlan, image: Data?, key: String) async throws -> Response {
        guard Self.validKey(key) else { throw ChatMediaError.invalid }
        let input = image.map { "data:image/jpeg;base64," + $0.base64EncodedString() }
        let path: String
        var fields: [String: Any] = ["model": plan.model, "watermark": true]
        if plan.kind == .image {
            path = "images/generations"
            fields["prompt"] = plan.prompt
            fields["size"] = plan.size
            fields["response_format"] = "b64_json"
            fields["output_format"] = "jpeg"
            if let input { fields["image"] = input }
        } else {
            path = "contents/generations/tasks"
            var content: [[String: Any]] = [["type": "text", "text": plan.prompt]]
            if let input {
                content.append(["type": "image_url", "role": "first_frame", "image_url": ["url": input]])
            }
            fields["content"] = content
            fields["duration"] = plan.seconds
            fields["resolution"] = "720p"
            fields["ratio"] = plan.ratio
            fields["generate_audio"] = false
        }
        let raw = try await wire.request(URL(string: base + path)!, key: key,
            body: JSONSerialization.data(withJSONObject: fields), limit: plan.kind == .image ? 15 * 1024 * 1024 : 32768)
        guard let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw ChatMediaError.uncertain
        }
        if json["error"] is [String: Any] { return .failed }
        if plan.kind == .video {
            guard let id = json["id"] as? String, Self.validID(id) else { throw ChatMediaError.uncertain }
            return .accepted(id)
        }
        guard json["model"] as? String == plan.model,
              let usage = json["usage"] as? [String: Any], usage["generated_images"] as? Int == 1,
              let rows = json["data"] as? [[String: Any]], rows.count == 1, !(rows.first?["error"] is [String: Any]),
              (rows.first?["size"] as? String ?? plan.size) == plan.size,
              let value = rows.first?["b64_json"] as? String, let data = Data(base64Encoded: value),
              data.count <= Self.imageMax else { throw ChatMediaError.uncertain }
        return .image(data)
    }

    func poll(_ id: String, plan: MediaPlan, key: String) async throws -> Response {
        guard plan.kind == .video, Self.validID(id), Self.validKey(key) else { throw ChatMediaError.invalid }
        let url = URL(string: base + "contents/generations/tasks/" + id)!
        let raw = try await wire.request(url, key: key, body: nil, limit: 65536)
        guard let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              json["id"] as? String == id, json["model"] as? String == plan.model,
              let status = json["status"] as? String else { throw ChatMediaError.invalid }
        switch status {
        case "queued", "running": return .waiting
        case "failed", "cancelled", "expired": return .failed
        case "succeeded":
            let content = json["content"] as? [String: Any]
            let usage = json["usage"] as? [String: Any]
            let total = usage?["total_tokens"] as? Int
            let completed = usage?["completion_tokens"] as? Int
            let count = completed ?? total
            let valid = (total == nil || completed == nil || total == completed) && (count ?? -1) >= 0
            let url = (content?["video_url"] as? String).flatMap { URL(string: $0) }
            return .download(url, valid ? count : nil)
        default: throw ChatMediaError.invalid
        }
    }
}
