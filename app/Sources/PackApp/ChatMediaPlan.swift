import Foundation
import CryptoKit

enum ChatMediaError: Error {
    case invalid, unavailable, uncertain, blocked, stale, limit, badFile, rejected, meter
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
        guard !matches(#"^[@＠]|^(请|请你|请问|先|暂时|这次|帮我|我想知道|你)?(别|不要|不用|不需要|不想|禁止|停止|如何|怎么|为什么|假如|是否|能否|能不能|可不可以)"#),
              !matches(#"^(帮我|给我|请|请你|麻烦)?((写|编写|设计|修改|优化|整理|分析|解释|提供|给出).{0,32}|生成(一份|一段|[^,，。:]{1,24}的)?)提示词([，。、？：:]|$)"#),
              !matches(#"^(图片|视频|图像)?生成.{0,12}(教程|费用|多少钱|怎么|如何)|生成的(图|视频).{0,8}(怎么样|好看吗|了吗)"#)
        else { return nil }
        let imperative = matches(#"^(请|帮|给|麻烦|再|重新|直接|用|按|参考|把|根据|将|让|画|绘制|生成|制作|做|生图|图生|来一|我想|我要|以这|这张)"#)
        let cover = matches(#"视频(的)?(封面|海报)"#)
        let video = !cover && matches(#"(生成|做成|制作|做|转为|转成|变成|出|来一).{0,24}(视频|短片|动画)|图生视频|动起来"#)
        let image = matches(#"(生成|做成|绘制|画|制作|做|出|来一).{0,20}(图|照片|海报|插画|剧照|画面|封面)|生图|画一张|(参考图|这张|这幅|照片|这幅画).{0,12}(生成|做|出)一(版|张)"#)
        guard imperative && (image || video) else {
            // Never turn an ambiguous instruction with a selected private source
            // into a broadcast just because we cannot build a plan.
            if references > 0 && matches(#"生成|重画|重绘|做成|图生|转成|动起来|制作|变成"#) {
                throw ChatMediaError.invalid
            }
            return nil
        }
        // A trailing explicit refusal of video is not a request to buy one.
        // Keep mixed requests in the composer rather than silently rerouting.
        if image && video && matches(#"(?:^|[,，;；。!?！？、])(?:请)?(?:不要|不用|不需要|别)(?:再)?(?:生成|制作|做成|做|转成|转为|变成)?(?:视频|短片|动画)(?:了)?(?=[,，;；。!?！？、]|$)"#) {
            throw ChatMediaError.invalid
        }
        // Normalize only the duration view, not the original prompt sent for review.
        // A fullwidth ３０秒 is an explicit 30 seconds, never the five-second default.
        let durationText = compact.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? compact
        let portrait = matches(#"竖屏|竖版|9:16"#)
        let landscape = matches(#"横屏|横版|16:9"#)
        guard text.utf8.count <= 4000, references <= 1,
              references > 0 || !matches(#"这张|参考图|这幅|上传的图|图生图|图生视频|动起来"#),
              !matches(#"--[a-z]|[一二三四五六七八九十几两多半]+秒|分钟|([二三四五六七八九十几两多2-9]|[0-9]{2,})(条|段|版|张|个(?=(视频|短片|动画|图|海报|版本)))"#),
              durationText.range(of: #"\p{Nd}+[～~–—至到-]\p{Nd}+(秒|s)|\p{Nd}+(秒|s).*\p{Nd}+(秒|s)"#,
                                 options: .regularExpression) == nil,
              !matches(#"[0-9]k|1080p"#),
              !(video && matches(#"(?<!不要)(?<!不用)(?<!不需)(?<!无)(?<!不)(有声|配音)"#)),
              !matches(#"(?<![0-9])(?!(16:9|9:16)(?![0-9]))[0-9]+:[0-9]+"#),
              !(portrait && landscape), !(video && matches(#"(生图|一张图|一张照片).*(视频|动画)|视频.*生成一张"#))
        else { throw ChatMediaError.invalid }
        var seconds = video ? 5 : 0
        if let span = durationText.range(of: #"[\p{Nd}.]+(秒|s)"#, options: .regularExpression) {
            let digits = durationText[span].dropLast()
            guard video, digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let requested = Int(digits), (4...15).contains(requested)
            else { throw ChatMediaError.invalid }
            seconds = requested
        }
        return Self(kind: video ? .video : .image, portrait: portrait, seconds: seconds, prompt: text)
    }
}

func mediaDigest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

struct MediaCard: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case review, cancelled, uncertain, polling, downloading, failed, completed, rejected, invalidOutput, reconciled }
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

    // Historical receipts must not depend on a newer natural-language parser.
    // A new approval, unlike an old receipt, is re-parsed before submission.
    var valid: Bool {
        func digest(_ s: String?) -> Bool {
            guard let s, s.utf8.count == 64 else { return false }
            return s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let video = plan.kind == .video
        guard room > 0, !plan.prompt.isEmpty, plan.prompt.utf8.count <= 4000,
              video ? (4...15).contains(plan.seconds) : plan.seconds == 0,
              reference == nil || digest(reference), created.timeIntervalSince1970.isFinite,
              tokens == nil || (video && (tokens ?? -1) >= 0),
              receipt == nil || (video && ArkMedia.validID(receipt ?? "")),
              status == .completed ? digest(output) : output == nil else { return false }
        if status == .review || status == .cancelled {
            return submitted == nil && account == nil && receipt == nil && tokens == nil
        }
        guard digest(account), let submitted, submitted >= created else { return false }
        switch status {
        case .review, .cancelled: return false
        case .uncertain, .rejected: return receipt == nil && tokens == nil
        case .invalidOutput: return !video
        case .reconciled: return receipt != nil || tokens == nil
        case .polling: return receipt != nil && tokens == nil
        case .downloading: return receipt != nil
        case .failed: return tokens == nil
        case .completed: return !video || receipt != nil
        }
    }

    func follows(_ old: MediaCard?) -> Bool {
        guard let old else { return status == .review }
        guard id == old.id, trial == old.trial, room == old.room, anchor == old.anchor,
              plan == old.plan, reference == old.reference, created == old.created else { return false }
        if old.status == .review { return status == .uncertain || status == .cancelled }
        guard account == old.account, submitted == old.submitted,
              old.receipt == nil || old.receipt == receipt, old.tokens == nil || old.tokens == tokens else { return false }
        switch old.status {
        case .uncertain: return [.rejected, .invalidOutput, .polling, .failed, .reconciled].contains(status)
        case .invalidOutput: return status == .completed
        case .polling: return [.downloading, .failed, .reconciled].contains(status)
        case .downloading: return [.downloading, .completed, .reconciled].contains(status)
        default: return false
        }
    }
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
    static func refused(_ status: Int, body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["id"] == nil, object["data"] == nil, object["usage"] == nil,
              let error = object["error"] as? [String: Any], let code = error["code"] as? String else { return false }
        return status == 401 && code == "AuthenticationError"
            || status == 403 && ["AccessDenied", "OperationDenied.ServiceNotOpen"].contains(code)
    }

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
        if body != nil && (http.statusCode == 401 || http.statusCode == 403) {
            var problem = Data()
            for try await byte in bytes {
                guard problem.count < 8192 else { throw ChatMediaError.uncertain }
                problem.append(byte)
            }
            if Self.refused(http.statusCode, body: problem) { throw ChatMediaError.rejected }
        }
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
    enum Response { case image(Data?), accepted(String), waiting, failed, download(URL?, Int?) }

    static func validKey(_ value: String) -> Bool {
        (16...256).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func permitsDownload(_ url: URL) -> Bool {
        let allowed = ["ark-content-generation-cn-beijing.tos-cn-beijing.volces.com",
                       "ark-acg-cn-beijing.tos-cn-beijing.volces.com"]
        return url.scheme == "https" && allowed.contains(url.host ?? "") && url.user == nil
            && url.password == nil && url.port == nil && url.fragment == nil && !url.path.isEmpty
    }

    static func validID(_ id: String) -> Bool {
        id.hasPrefix("cgt-") && (8...128).contains(id.utf8.count)
            && id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
    }

    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: n.objCType)), let result = n as? Int, result >= 0 else { return nil }
        return result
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
        guard json["error"] == nil || json["error"] is NSNull else { throw ChatMediaError.uncertain }
        if plan.kind == .video {
            guard let id = json["id"] as? String, Self.validID(id) else { throw ChatMediaError.uncertain }
            return .accepted(id)
        }
        guard json["model"] as? String == plan.model,
              let usage = json["usage"] as? [String: Any], Self.integer(usage["generated_images"]) == 1
        else { throw ChatMediaError.uncertain }
        guard let rows = json["data"] as? [[String: Any]], rows.count == 1, let row = rows.first,
              row["error"] == nil || row["error"] is NSNull,
              row["size"] == nil || row["size"] as? String == plan.size,
              row["output_format"] == nil || row["output_format"] as? String == "jpeg",
              json["output_format"] == nil || json["output_format"] as? String == "jpeg",
              let value = row["b64_json"] as? String, let data = Data(base64Encoded: value),
              data.count <= Self.imageMax else { return .image(nil) }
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
            guard json["error"] == nil || json["error"] is NSNull else { throw ChatMediaError.invalid }
            let content = json["content"] as? [String: Any]
            let usage = json["usage"] as? [String: Any]
            let total = Self.integer(usage?["total_tokens"])
            let completed = Self.integer(usage?["completion_tokens"])
            let count = completed ?? total
            let valid = (total == nil || completed == nil || total == completed)
                && (usage?["total_tokens"] == nil || total != nil)
                && (usage?["completion_tokens"] == nil || completed != nil)
            guard valid, json["usage"] == nil || usage != nil else { throw ChatMediaError.meter }
            let url = (content?["video_url"] as? String).flatMap { URL(string: $0) }
            return .download(url, count)
        default: throw ChatMediaError.invalid
        }
    }
}
