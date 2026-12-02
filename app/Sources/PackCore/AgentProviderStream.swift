import Foundation

/// The receiver returns false at the provider's terminal event. Transports
/// must stop the underlying request at that point or on cancellation.
public protocol AgentHTTPStreamingTransport: AgentHTTPTransport {
    func stream(_ request: AgentHTTPRequest,
                onResponse: @Sendable (AgentHTTPResponse) async throws -> Void,
                onBytes: @Sendable (Data) async throws -> Bool) async throws
}

enum AgentProviderStream {
    typealias TextDelta = @Sendable (String) async -> Void

    static func read(_ request: AgentHTTPRequest, providerID: String,
                     transport: any AgentHTTPStreamingTransport,
                     onTextDelta: @escaping TextDelta) async throws -> (AgentHTTPResponse, String) {
        let reader = Reader(providerID: providerID, onTextDelta: onTextDelta)
        return try await withThrowingTaskGroup(of: (AgentHTTPResponse, String).self) { group in
            group.addTask {
                try await transport.stream(request, onResponse: { try await reader.accept($0) },
                                           onBytes: { try await reader.consume($0) })
                return try await reader.result()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(request.timeoutSeconds))
                throw AgentProviderError.requestTimedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private actor Reader {
        let providerID: String
        let onTextDelta: TextDelta
        var head: AgentHTTPResponse?
        var totalBytes = 0
        var line = Data()
        var event = Data()
        var text = ""
        var terminal: Data?
        var geminiOutputSteps: Set<Int> = []
        var arkID: String?
        var arkModel: String?
        var arkTier: String?
        var arkFinished = false
        var arkUsage: Data?

        init(providerID: String, onTextDelta: @escaping TextDelta) {
            self.providerID = providerID
            self.onTextDelta = onTextDelta
        }

        func accept(_ response: AgentHTTPResponse) throws {
            _ = try AgentProviderHTTP.checked(response, providerID: providerID)
            let contentType = response.headers["content-type"]?.split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard head == nil, contentType == "text/event-stream" else {
                throw AgentProviderError.invalidHTTPResponse
            }
            head = response
        }

        func consume(_ bytes: Data) async throws -> Bool {
            try Task.checkCancellation()
            guard head != nil, terminal == nil else { throw AgentProviderError.invalidHTTPResponse }
            guard bytes.count <= 8 * 1024 * 1024 - totalBytes else {
                throw AgentProviderError.responseTooLarge
            }
            totalBytes += bytes.count
            for byte in bytes {
                if byte != 10 {
                    line.append(byte)
                    continue
                }
                if line.last == 13 { line.removeLast() }
                if line.isEmpty {
                    if !event.isEmpty {
                        let delta = try handleEvent()
                        event.removeAll(keepingCapacity: true)
                        if let delta, !delta.isEmpty {
                            text += delta
                            try Task.checkCancellation()
                            await onTextDelta(delta)
                        }
                        if terminal != nil { return false }
                    }
                } else if line.starts(with: "data:".utf8) {
                    var value = line.dropFirst(5)
                    if value.first == 32 { value = value.dropFirst() }
                    if !event.isEmpty { event.append(10) }
                    event.append(contentsOf: value)
                }
                line.removeAll(keepingCapacity: true)
            }
            return true
        }

        func result() throws -> (AgentHTTPResponse, String) {
            try Task.checkCancellation()
            guard let head, let terminal else {
                throw AgentProviderError.incompleteResponse(providerID, status: "stream_interrupted")
            }
            return (.init(statusCode: head.statusCode, headers: head.headers, body: terminal), text)
        }

        private func handleEvent() throws -> String? {
            if providerID == "volcengine" { return try handleArkEvent() }
            if event.elementsEqual("[DONE]".utf8) { return nil }
            guard let object = try? JSONSerialization.jsonObject(with: event) as? [String: Any],
                  let type = object[providerID == "openai" ? "type" : "event_type"] as? String else {
                throw AgentProviderError.malformedResponse(providerID)
            }
            switch (providerID, type) {
            case ("openai", "response.output_text.delta"), ("openai", "response.refusal.delta"):
                guard let delta = object["delta"] as? String else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                return delta
            case ("gemini-api", "step.start"):
                if let index = object["index"] as? Int,
                   let step = object["step"] as? [String: Any], step["type"] as? String == "model_output" {
                    geminiOutputSteps.insert(index)
                }
            case ("gemini-api", "step.delta"):
                if let index = object["index"] as? Int, geminiOutputSteps.contains(index),
                   let delta = object["delta"] as? [String: Any], delta["type"] as? String == "text" {
                    guard let value = delta["text"] as? String else {
                        throw AgentProviderError.malformedResponse(providerID)
                    }
                    return value
                }
            case ("gemini-api", "step.stop"):
                if let index = object["index"] as? Int { geminiOutputSteps.remove(index) }
            case ("openai", "response.completed"), ("gemini-api", "interaction.completed"):
                let field = providerID == "openai" ? "response" : "interaction"
                guard let response = object[field] as? [String: Any],
                      let body = try? JSONSerialization.data(withJSONObject: response) else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                terminal = body
            case (_, "error"), ("openai", "response.failed"), ("openai", "response.incomplete"),
                 ("gemini-api", "interaction.failed"):
                throw AgentProviderError.incompleteResponse(providerID, status: "stream_error")
            default:
                break
            }
            return nil
        }

        /// Ark returns content deltas, a stop choice, a separate optional
        /// usage-only chunk, and [DONE]. EOF or a stop choice alone is not a
        /// complete receipt. Only content (never reasoning_content) is previewed.
        private func handleArkEvent() throws -> String? {
            if event.elementsEqual("[DONE]".utf8) {
                guard arkFinished, let id = arkID, let model = arkModel else {
                    throw AgentProviderError.incompleteResponse(providerID, status: "stream_interrupted")
                }
                var result: [String: Any] = [
                    "id": id, "model": model,
                    "choices": [["index": 0, "finish_reason": "stop",
                                 "message": ["role": "assistant", "content": text]]]
                ]
                if let arkTier { result["service_tier"] = arkTier }
                if let arkUsage { result["usage"] = try JSONSerialization.jsonObject(with: arkUsage) }
                terminal = try JSONSerialization.data(withJSONObject: result)
                return nil
            }
            guard let object = try? JSONSerialization.jsonObject(with: event) as? [String: Any],
                  object["error"] == nil,
                  object["object"] as? String == "chat.completion.chunk",
                  let id = object["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  let model = object["model"] as? String, !model.isEmpty, model.utf8.count <= 128,
                  let choices = object["choices"] as? [[String: Any]], choices.count <= 1,
                  arkID == nil || arkID == id, arkModel == nil || arkModel == model else {
                throw AgentProviderError.malformedResponse(providerID)
            }
            arkID = id
            arkModel = model
            if let tier = object["service_tier"] as? String {
                guard arkTier == nil || arkTier == tier else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                arkTier = tier
            }
            if let usage = object["usage"] as? [String: Any] {
                guard arkUsage == nil, arkFinished || choices.first?["finish_reason"] as? String == "stop" else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                // Keep only typed billing fields, not arbitrary response data.
                var fields: [String: Int] = [:]
                for key in ["prompt_tokens", "completion_tokens", "total_tokens"] {
                    if let value = usage[key] as? Int { fields[key] = value }
                }
                arkUsage = try JSONSerialization.data(withJSONObject: fields)
            }
            guard let choice = choices.first else {
                guard arkFinished, arkUsage != nil else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                return nil
            }
            guard !arkFinished, choice["index"] as? Int == 0,
                  let delta = choice["delta"] as? [String: Any],
                  delta["tool_calls"] == nil || delta["tool_calls"] is NSNull,
                  delta["function_call"] == nil || delta["function_call"] is NSNull else {
                throw AgentProviderError.malformedResponse(providerID)
            }
            if let role = delta["role"] as? String, role != "assistant" {
                throw AgentProviderError.malformedResponse(providerID)
            }
            if let reason = choice["finish_reason"] as? String {
                guard reason == "stop" else {
                    throw AgentProviderError.incompleteResponse(providerID, status: "not_completed")
                }
                arkFinished = true
            }
            if let content = delta["content"], !(content is NSNull) {
                guard let value = content as? String else {
                    throw AgentProviderError.malformedResponse(providerID)
                }
                return value
            }
            return nil
        }
    }
}
