import Foundation
import Security
import PackCore

struct PackConfig {
    var hubUrl: String
    var token: String
    var ownerToken: String?

    struct LoadResult {
        let config: PackConfig?
        let credentialStatus: String
    }

    static var pinHubAtLaunch: Bool {
        PackTrialLaunch.current.isCandidate || ProcessInfo.processInfo.environment["PACK_PIN_HUB_URL"] == "1"
    }

    static var configurationURL: URL {
        if let trial = PackTrialLaunch.current.session { return trial.config }
        if let override = ProcessInfo.processInfo.environment["PACK_CONFIG_PATH"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pack/config.json")
    }

    static func load() -> LoadResult {
        switch PackTrialLaunch.current {
        case .regular:
            return load(path: configurationURL, service: Bundle.main.bundleIdentifier ?? "com.cyou.pack")
        case .trial(let trial):
            return load(path: trial.config, service: trial.service("hub"), requiredHubURL: PackTrialLaunch.hubURL)
        case .blocked:
            return LoadResult(config: nil, credentialStatus: "请从试用包的启动器打开 Pack。")
        }
    }

    static func load(path: URL, service: String, requiredHubURL: String? = nil) -> LoadResult {
        guard let data = try? Data(contentsOf: path),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let url = object["hubUrl"] as? String else {
            return LoadResult(config: nil, credentialStatus: "无法读取本机配置。")
        }
        guard requiredHubURL.map({ $0 == url }) ?? true, PackHubURLPolicy.isAllowed(url) else {
            return LoadResult(config: nil, credentialStatus: "Hub 地址不在允许范围内，已阻止发送凭证。")
        }
        var values: [String: String] = [:]
        var failure: String?
        var migratedFields: [String] = []
        for (field, account) in [("token", "dispatcher"), ("ownerToken", "owner")] {
            let fileValue = (object[field] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: service,
                                        kSecAttrAccount as String: account]
            var readQuery = query
            readQuery[kSecReturnData as String] = true
            readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let readStatus = SecItemCopyMatching(readQuery as CFDictionary, &result)
            if readStatus == errSecSuccess {
                guard let bytes = result as? Data, let stored = String(data: bytes, encoding: .utf8), !stored.isEmpty else {
                    failure = "钥匙串凭证无法读取，配置文件保持原样。"
                    if let fileValue { values[account] = fileValue }
                    continue
                }
                if let fileValue, fileValue != stored {
                    failure = "钥匙串与配置文件中的凭证不一致，配置文件保持原样。"
                    values[account] = fileValue
                } else {
                    values[account] = stored
                    if fileValue != nil { migratedFields.append(field) }
                }
            } else if readStatus == errSecItemNotFound, let fileValue {
                var addQuery = query
                addQuery[kSecValueData as String] = Data(fileValue.utf8)
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                let added = SecItemAdd(addQuery as CFDictionary, nil)
                var verified: CFTypeRef?
                let check = added == errSecSuccess ? SecItemCopyMatching(readQuery as CFDictionary, &verified) : added
                if check == errSecSuccess, let bytes = verified as? Data, bytes == Data(fileValue.utf8) {
                    values[account] = fileValue
                    migratedFields.append(field)
                } else {
                    values[account] = fileValue
                    failure = "钥匙串写入或回读校验失败，配置文件保持原样。"
                }
            } else if readStatus != errSecItemNotFound {
                if let fileValue { values[account] = fileValue }
                failure = "钥匙串读取失败，配置文件保持原样。"
            }
        }
        if failure == nil && !migratedFields.isEmpty {
            do {
                guard try Data(contentsOf: path) == data else { throw CocoaError(.fileWriteUnknown) }
                for field in migratedFields { object.removeValue(forKey: field) }
                let updated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                let temporary = path.deletingLastPathComponent().appendingPathComponent(".config-\(UUID().uuidString).tmp")
                guard FileManager.default.createFile(atPath: temporary.path, contents: updated, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
                defer { try? FileManager.default.removeItem(at: temporary) }
                _ = try FileManager.default.replaceItemAt(path, withItemAt: temporary)
            } catch { failure = "凭证已写入钥匙串，但配置文件清理失败；原配置已保留。" }
        }
        guard let token = values["dispatcher"] else {
            return LoadResult(config: nil, credentialStatus: failure ?? "未找到调度员凭证。")
        }
        return LoadResult(config: PackConfig(hubUrl: url, token: token, ownerToken: values["owner"]),
                          credentialStatus: failure ?? "凭证已存入钥匙串。")
    }

}

enum HubError: Error {
    case badResponse(String)
    case toolError(String)
}

/// Hand-rolled MCP JSON-RPC client for the Pack hub.
/// Port of the proven runtime.mjs logic: all calls serialized through this
/// actor, session re-initialized transparently when the hub forgets it,
/// and the App coordinates URL discovery and client replacement.
actor HubClient {
    private var cfg: PackConfig
    private var sessionId: String?
    private var rpcId = 0
    private let canonicalCollaboration: Bool
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: NoHubRedirects(), delegateQueue: nil)
    }()

    init(cfg: PackConfig, canonicalCollaboration: Bool = false) {
        self.cfg = cfg
        self.canonicalCollaboration = canonicalCollaboration
    }

    // Discovery is coordinated by AppState so both identities use the same
    // persisted address, throttle and manual-override rule.
    func discoverBeforeSending() async { }

    private func post(body: [String: Any], isNotification: Bool) async throws -> (Data, HTTPURLResponse) {
        guard PackHubURLPolicy.isAllowed(cfg.hubUrl),
              let url = URL(string: cfg.hubUrl) else {
            throw HubError.badResponse("untrusted hub url")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        req.setValue("close", forHTTPHeaderField: "Connection")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
        if let sid = sessionId { req.setValue(sid, forHTTPHeaderField: "mcp-session-id") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if canonicalCollaboration, data.count > 1_048_576 {
            throw HubError.badResponse("canonical collaboration response too large")
        }
        guard let http = resp as? HTTPURLResponse else { throw HubError.badResponse("no http response") }
        if isNotification { return (data, http) }
        if http.statusCode != 200 { throw HubError.badResponse("http \(http.statusCode)") }
        return (data, http)
    }

    private func rpc(method: String, params: [String: Any]) async throws -> [String: Any] {
        rpcId += 1
        let expectedID = rpcId
        let body: [String: Any] = ["jsonrpc": "2.0", "id": expectedID, "method": method, "params": params]
        let (data, http) = try await post(body: body, isNotification: false)
        if let sid = http.value(forHTTPHeaderField: "mcp-session-id") { sessionId = sid }
        // Streamable HTTP may answer with SSE framing; take the data: line if so.
        var payload = data
        if let text = String(data: data, encoding: .utf8), text.contains("data:") {
            for line in text.components(separatedBy: .newlines) where line.hasPrefix("data:") {
                payload = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
            }
        }
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw HubError.badResponse("unparseable response")
        }
        if canonicalCollaboration,
           (obj["jsonrpc"] as? String != "2.0" || optIntVal(obj["id"]) != expectedID) {
            throw HubError.badResponse("canonical collaboration RPC identity mismatch")
        }
        if let err = obj["error"] as? [String: Any] {
            throw HubError.badResponse((err["message"] as? String) ?? "rpc error")
        }
        return (obj["result"] as? [String: Any]) ?? [:]
    }

    private func connect() async throws {
        sessionId = nil
        _ = try await rpc(method: "initialize", params: [
            "protocolVersion": "2025-03-26",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "pack-app", "version": "0.1"],
        ])
        let note: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        _ = try? await post(body: note, isNotification: true)
    }

    private func callOnce(name: String, args: [String: Any]) async throws -> [String: Any] {
        if sessionId == nil { try await connect() }
        let result = try await rpc(method: "tools/call", params: ["name": name, "arguments": args])
        if let isErr = result["isError"] as? Bool, isErr {
            let texts = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
            throw HubError.toolError(texts.joined(separator: " "))
        }
        if let sc = result["structuredContent"] as? [String: Any] { return sc }
        if let content = result["content"] as? [[String: Any]],
           let text = content.first?["text"] as? String,
           let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            return obj
        }
        return [:]
    }

    // Queue writes carry member credentials. A lost receipt must not trigger
    // the generic session retry or log task data.
    func roomWorkerCall(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        do {
            return try await callOnce(name: name, args: args)
        } catch {
            sessionId = nil
            throw error
        }
    }

    // Explicit owner publication must not retry a potentially committed write.
    func publishAgentReply(roomID: Int, room: String, body: String) async throws -> [String: Any] {
        try await callOnce(name: "room_publish_agent_reply",
                           args: ["room_id": roomID, "room": room, "body": body])
    }

    /// Single-use canonical collaboration session. No general call retry,
    /// no raw error logging, and no legacy task claim/publication tools.
    private func canonicalCallOnce(name: String, args: [String: Any]) async throws -> [String: Any] {
        guard Self.canonicalCollaborationTools.contains(name) else {
            throw HubError.badResponse("invalid canonical collaboration operation")
        }
        try Task.checkCancellation()
        do {
            let isolated = HubClient(cfg: cfg, canonicalCollaboration: true)
            let result = try await isolated.callOnce(name: name, args: args)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HubError.badResponse("canonical collaboration request failed; reconcile before retry")
        }
    }

    private static let canonicalCollaborationTools: Set<String> = [
        "collaboration_executor_status", "collaboration_run_create", "collaboration_run_get",
        "collaboration_run_cancel", "collaboration_executor_pair", "collaboration_executor_revoke",
        "collaboration_executor_command", "collaboration_run_publish", "collaboration_run_return",
        "collaboration_run_skills", "collaboration_extension_list",
        "collaboration_extension_review_v2", "collaboration_extension_set_v2",
        "collaboration_extension_input_v1", "collaboration_extension_submissions"
    ]

    func isolatedCollaborationCommand(_ command: AgentSignedExecutorCommand) async throws
        -> AgentExecutorCommandReply {
        try await collaborationExecutorCommand(command)
    }

    func collaborationCapability() async throws -> Int {
        let result = try await canonicalCallOnce(name: "collaboration_executor_status", args: [:])
        guard result["available"] as? Bool == true,
              let owner = optIntVal(result["owner_id"]), owner > 0 else {
            throw HubError.badResponse("collaboration transport unavailable")
        }
        return owner
    }

    private func collaborationPreview(_ result: [String: Any]) throws -> AgentCollaborationPreview {
        guard let run = result["run"] as? [String: Any] else {
            throw HubError.badResponse("invalid collaboration run")
        }
        return try AgentCollaborationPreview(hubURL: cfg.hubUrl,
            data: JSONSerialization.data(withJSONObject: run))
    }

    func roomTeamRoster(room: String) async throws -> PackRoomTeam {
        let result = try await call(name: "room_team_get", args: ["room": room])
        return try JSONDecoder().decode(PackRoomTeam.self, from: JSONSerialization.data(withJSONObject: result))
    }

    func reserveCollaboration(room: String, sourceMessageID: Int, mode: String,
                              leader: String, workers: [String], reviewer: String,
                              maxCalls: Int, workflowRef: String? = nil,
                              revisionOf: UUID? = nil) async throws -> AgentCollaborationPreview {
        var args: [String: Any] = [
            "room": room, "source_message_id": sourceMessageID, "mode": mode,
            "leader_name": leader, "worker_names": workers, "reviewer_name": reviewer,
            "max_calls": maxCalls, "deadline_seconds": 900
        ]
        let previous = revisionOf.map { $0.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        if let workflowRef { args["workflow_ref"] = workflowRef }
        if let previous { args["revision_of"] = previous }
        let preview = try collaborationPreview(await canonicalCallOnce(name: "collaboration_run_create", args: args))
        guard preview.workflowRef == workflowRef, preview.revisionOf == previous else {
            throw HubError.badResponse("collaboration workflow version does not match")
        }
        return preview
    }

    func readCollaboration(runID: UUID) async throws -> AgentCollaborationPreview {
        let wire = runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return try collaborationPreview(await canonicalCallOnce(name: "collaboration_run_get",
                                                        args: ["run_id": wire]))
    }

    func roomExtensions(roomID: Int) async throws -> [AgentRoomExtension] {
        struct List: Decodable { let extensions: [AgentRoomExtension] }
        let result = try await canonicalCallOnce(name: "collaboration_extension_list", args: ["room_id": roomID])
        guard optIntVal(result["room_id"]) == roomID else { throw HubError.badResponse("extension room changed") }
        return try JSONDecoder().decode(List.self, from: JSONSerialization.data(withJSONObject: result)).extensions
    }

    func scopedRoomExtensions(roomID: Int, requireReleaseChecks: Bool = false)
        async throws -> ([AgentRoomExtension], AgentExtensionSubmissionScope) {
        let result = try await canonicalCallOnce(name: "collaboration_extension_list",
                                                 args: ["room_id": roomID, "include_submission_scope": true])
        return try Self.decodeScopedRoomExtensions(result, roomID: roomID, requireReleaseChecks: requireReleaseChecks)
    }

    nonisolated static func decodeScopedRoomExtensions(_ result: [String: Any], roomID: Int, requireReleaseChecks: Bool)
        throws -> ([AgentRoomExtension], AgentExtensionSubmissionScope) {
        struct List: Decodable { let extensions: [AgentRoomExtension] }
        let scope = try decodeExtensionSubmissionScope(result, roomID: roomID)
        if requireReleaseChecks && optIntVal(result["scoped_release_version"]) != 2 {
            throw HubError.badResponse("Hub does not support scoped extension releases")
        }
        let list = try JSONDecoder().decode(List.self, from: JSONSerialization.data(withJSONObject: result))
        return (list.extensions, scope)
    }

    private nonisolated func extensionSubmissionScope(_ result: [String: Any], roomID: Int) throws -> AgentExtensionSubmissionScope {
        try Self.decodeExtensionSubmissionScope(result, roomID: roomID)
    }

    private nonisolated static func decodeExtensionSubmissionScope(_ result: [String: Any], roomID: Int) throws -> AgentExtensionSubmissionScope {
        guard optIntVal(result["room_id"]) == roomID,
              let raw = result["submission_scope"] as? [String: Any],
              let instanceID = raw["instance_id"] as? String,
              let ownerID = optIntVal(raw["owner_id"]), optIntVal(raw["room_id"]) == roomID else {
            throw HubError.badResponse("extension submission scope unavailable")
        }
        let scope = AgentExtensionSubmissionScope(instanceID: instanceID, ownerID: ownerID, roomID: roomID)
        guard scope.isValid else { throw HubError.badResponse("invalid extension submission scope") }
        return scope
    }

    struct ExtensionSubmission: Decodable, Identifiable, Sendable {
        let id: Int
        let reference: String

        enum CodingKeys: String, CodingKey {
            case id = "message_id"
            case reference = "workflow_ref"
        }
    }

    func roomExtensionSubmissions(roomID: Int) async throws -> [ExtensionSubmission] {
        struct List: Decodable { let submissions: [ExtensionSubmission] }
        let result = try await canonicalCallOnce(name: "collaboration_extension_submissions",
                                                 args: ["room_id": roomID])
        guard optIntVal(result["room_id"]) == roomID else { throw HubError.badResponse("extension room changed") }
        let list = try JSONDecoder().decode(List.self, from: JSONSerialization.data(withJSONObject: result))
        guard list.submissions.count <= 25, list.submissions.allSatisfy({ $0.id > 0 }),
              Set(list.submissions.map(\.id)).count == list.submissions.count else {
            throw HubError.badResponse("invalid extension submission list")
        }
        return list.submissions
    }

    func readExtensionSubmission(roomID: Int, messageID: Int, reference: String) async throws -> String {
        let result = try await canonicalCallOnce(name: "collaboration_extension_submissions",
            args: ["room_id": roomID, "message_id": messageID])
        guard optIntVal(result["room_id"]) == roomID,
              let submission = result["submission"] as? [String: Any],
              optIntVal(submission["message_id"]) == messageID, submission["workflow_ref"] as? String == reference,
              let body = submission["body"] as? String, !body.isEmpty, body.utf8.count <= 16_384 else {
            throw HubError.badResponse("extension submission differs")
        }
        return body
    }

    func extensionSubmissionOperation(messageID: Int, reference: String,
                                      scope: AgentExtensionSubmissionScope) async throws -> String {
        let result = try await canonicalCallOnce(name: "collaboration_extension_submissions",
            args: ["room_id": scope.roomID, "message_id": messageID, "include_operation_id": true])
        let returned = try extensionSubmissionScope(result, roomID: scope.roomID)
        guard scope == returned, let submission = result["submission"] as? [String: Any],
              optIntVal(submission["message_id"]) == messageID, submission["workflow_ref"] as? String == reference,
              let operation = submission["operation_id"] as? String,
              operation.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else {
            throw HubError.badResponse("extension submission receipt differs")
        }
        return operation
    }

    func lookupExtensionSubmission(operationID: String, reference: String,
                                   scope: AgentExtensionSubmissionScope) async throws -> Int? {
        let result = try await canonicalCallOnce(name: "collaboration_extension_submissions",
            args: ["room_id": scope.roomID, "lookup_operation_id": operationID])
        let returned = try extensionSubmissionScope(result, roomID: scope.roomID)
        guard returned == scope else { throw HubError.badResponse("extension submission scope changed") }
        if result["submission"] is NSNull { return nil }
        guard let submission = result["submission"] as? [String: Any],
              let id = optIntVal(submission["message_id"]), id > 0,
              submission["operation_id"] as? String == operationID,
              submission["workflow_ref"] as? String == reference else {
            throw HubError.badResponse("extension submission receipt differs")
        }
        return id
    }

    struct ExtensionReleaseProof: Sendable {
        fileprivate let value: String
        fileprivate let scope: AgentExtensionSubmissionScope
        fileprivate let family: String
        fileprivate let reference: String?
        fileprivate let revision: Int
        let deadline: ContinuousClock.Instant
        let seconds: Int
    }

    private func releaseArguments(scope: AgentExtensionSubmissionScope, family: String,
                                  current: AgentRoomExtension?, reference: String?) throws -> ([String: Any], Int) {
        let revision: Int
        if let current {
            guard let value = current.releaseRevision, value > 0, value < Int.max else {
                throw HubError.badResponse("extension release revision unavailable")
            }
            revision = value
        } else {
            revision = 0
        }
        return ([
            "room_id": scope.roomID, "family_id": family, "workflow_ref": reference ?? "",
            "expected_ref": current?.activeReference ?? "", "expected_previous_ref": current?.previousReference ?? "",
            "expected_instance_id": scope.instanceID, "expected_owner_id": scope.ownerID,
            "expected_revision": revision
        ], revision)
    }

    func prepareRoomExtension(_ review: AgentExtensionReleaseReview) async throws -> ExtensionReleaseProof {
        let scope = review.scope
        let reference = review.version?.id
        let (args, revision) = try releaseArguments(scope: scope, family: review.family,
                                                    current: review.current, reference: reference)
        let started = ContinuousClock.now
        let response = try await canonicalCallOnce(name: "collaboration_extension_review_v2", args: args)
        guard try extensionSubmissionScope(response, roomID: scope.roomID) == scope,
              response["family_id"] as? String == review.family,
              response["workflow_ref"] as? String == (reference ?? ""),
              optIntVal(response["release_revision"]) == revision,
              let seconds = optIntVal(response["expires_in"]), (1...120).contains(seconds),
              let value = response["review_proof"] as? String,
              value.range(of: #"^[0-9]{1,24}\.[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
            throw HubError.badResponse("extension release review receipt differs")
        }
        let deadline = started.advanced(by: .seconds(seconds))
        guard ContinuousClock.now < deadline else { throw HubError.badResponse("extension release review expired") }
        return .init(value: value, scope: scope, family: review.family, reference: reference, revision: revision,
                     deadline: deadline, seconds: seconds)
    }

    func setRoomExtension(_ ticket: AgentExtensionReleaseTicket, proof: ExtensionReleaseProof) async throws -> AgentRoomExtension {
        let scope = ticket.scope
        let (base, revision) = try releaseArguments(scope: scope, family: ticket.family,
                                                    current: ticket.current, reference: ticket.reference)
        guard proof.scope == scope, proof.family == ticket.family, proof.reference == ticket.reference,
              proof.revision == revision, ContinuousClock.now < proof.deadline else {
            throw HubError.badResponse("extension release review expired or changed")
        }
        var args = base
        args["review_proof"] = proof.value
        // No fallback to the v1 or legacy setters. Only the server can
        // consume a current revision and a still-valid proof atomically.
        let result = try await canonicalCallOnce(name: "collaboration_extension_set_v2", args: args)
        let entry = try JSONDecoder().decode(AgentRoomExtension.self, from: JSONSerialization.data(withJSONObject: result))
        let returned = try extensionSubmissionScope(result, roomID: scope.roomID)
        guard returned == scope, entry.familyKey == ticket.family, entry.activeReference == ticket.reference,
              entry.previousReference == (ticket.current?.activeReference ?? ticket.current?.previousReference),
              entry.releaseRevision == revision + 1 else {
            throw HubError.badResponse("extension activation receipt differs")
        }
        return entry
    }

    func postExtensionInput(roomID: Int, reference: String, operationID: UUID, body: String,
                            scope: AgentExtensionSubmissionScope) async throws -> Int {
        guard scope.isValid, scope.roomID == roomID else {
            throw HubError.badResponse("invalid extension submission target")
        }
        try Task.checkCancellation()
        let isolated = HubClient(cfg: cfg, canonicalCollaboration: true)
        // Check capability without form bytes, then use that same MCP session.
        // The separate write endpoint does not fall back if the Hub is replaced.
        let probe = try await isolated.callOnce(name: "collaboration_extension_list",
                                               args: ["room_id": roomID, "include_submission_scope": true])
        guard optIntVal(probe["scoped_submission_version"]) == 1,
              try extensionSubmissionScope(probe, roomID: roomID) == scope else {
            throw HubError.badResponse("Hub changed or does not support scoped extension inputs")
        }
        let id = operationID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try Task.checkCancellation()
        let result = try await isolated.callOnce(name: "collaboration_extension_input_v1", args: [
            "room_id": roomID, "workflow_ref": reference, "operation_id": id, "body": body,
            "expected_instance_id": scope.instanceID, "expected_owner_id": scope.ownerID
        ])
        try Task.checkCancellation()
        return try confirmedExtensionInputID(result, scope: scope, reference: reference, operationID: id)
    }

    nonisolated func confirmedExtensionInputID(_ result: [String: Any], scope: AgentExtensionSubmissionScope,
                                   reference: String, operationID: String) throws -> Int {
        guard try extensionSubmissionScope(result, roomID: scope.roomID) == scope,
              result["workflow_ref"] as? String == reference, result["operation_id"] as? String == operationID,
              let id = optIntVal(result["message_id"]), id > 0 else {
            throw HubError.badResponse("extension input receipt differs; reconcile before retry")
        }
        return id
    }

    func readCollaborationSkills(_ preview: AgentCollaborationPreview) async throws -> AgentCollaborationSkills {
        let wireID = preview.runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let result: [String: Any]
        do {
            result = try await canonicalCallOnce(name: "collaboration_run_skills",
                args: ["run_id": wireID, "room_id": preview.roomID])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentCollaborationSkillError.unavailable
        }
        return try AgentCollaborationSkills(data: JSONSerialization.data(withJSONObject: result), preview: preview)
    }

    func readCollaboration(taskID: Int, roomID: Int) async throws -> AgentCollaborationPreview {
        let preview = try collaborationPreview(await canonicalCallOnce(name: "collaboration_run_get",
            args: ["task_id": taskID, "room_id": roomID]))
        guard preview.roomID == roomID, preview.steps.contains(where: { $0.taskID == taskID }) else {
            throw HubError.badResponse("collaboration task does not match the current room")
        }
        return preview
    }

    func returnCollaboration(runID: UUID, roomID: Int, room: String) async throws {
        let id = runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let receipt = try await canonicalCallOnce(name: "collaboration_run_return",
            args: ["run_id": id, "room_id": roomID, "room": room])
        guard receipt["run_id"] as? String == id, optIntVal(receipt["room_id"]) == roomID,
              receipt["returned_for_revision"] as? Bool == true else {
            throw HubError.badResponse("collaboration return receipt does not match")
        }
    }

    func publishCollaboration(runID: UUID, executionID: UUID, roomID: Int,
                              room: String, body: String) async throws -> Int {
        let run = runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let execution = executionID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let receipt = try await canonicalCallOnce(name: "collaboration_run_publish", args: [
            "run_id": run, "execution_id": execution, "room_id": roomID, "room": room, "body": body
        ])
        guard receipt["run_id"] as? String == run, optIntVal(receipt["room_id"]) == roomID,
              let messageID = optIntVal(receipt["message_id"]), messageID > 0 else {
            throw HubError.badResponse("collaboration publication receipt does not match")
        }
        return messageID
    }

    func cancelCollaboration(runID: UUID) async throws -> AgentCollaborationPreview {
        let wire = runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // canonicalCallOnce always captures a fresh single-use session.
        let result = try await canonicalCallOnce(name: "collaboration_run_cancel",
                                                 args: ["run_id": wire])
        return try collaborationPreview(result)
    }

    func pairCollaborationExecutor(executorID: UUID, publicKey: String,
                                   hubURL: String) async throws {
        guard try AgentHubMemberBindingStore.canonicalHubURL(cfg.hubUrl) == hubURL else {
            throw HubError.badResponse("executor hub identity changed")
        }
        let wireID = executorID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let reply = try await canonicalCallOnce(name: "collaboration_executor_pair",
            args: ["executor_id": wireID, "public_key": publicKey])
        guard reply["paired"] as? Bool == true else {
            throw HubError.badResponse("executor pairing not accepted")
        }
    }

    func revokeCollaborationExecutor(executorID: UUID, hubURL: String) async throws -> Bool {
        guard try AgentHubMemberBindingStore.canonicalHubURL(cfg.hubUrl) == hubURL else {
            throw HubError.badResponse("executor hub identity changed")
        }
        let wireID = executorID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let reply = try await canonicalCallOnce(name: "collaboration_executor_revoke",
                                       args: ["executor_id": wireID])
        guard let revoked = reply["revoked"] as? Bool else {
            throw HubError.badResponse("invalid executor revocation response")
        }
        return revoked
    }

    func collaborationExecutorCommand(_ command: AgentSignedExecutorCommand) async throws
        -> AgentExecutorCommandReply {
        guard try AgentHubMemberBindingStore.canonicalHubURL(cfg.hubUrl) == command.hubURL else {
            throw HubError.badResponse("executor hub identity changed")
        }
        let reply = try await canonicalCallOnce(name: "collaboration_executor_command", args: [
            "executor_id": command.executorID, "issued_at": command.issuedAt,
            "nonce": command.nonce, "payload": command.payload, "signature": command.signature
        ])
        guard let accepted = reply["accepted"] as? Bool else {
            throw HubError.badResponse("invalid executor command response")
        }
        let fence = reply["fence"] as? String
        if let fence, !accepted || !AgentExecutorCommand.validFence(fence) {
            throw HubError.badResponse("invalid executor claim receipt")
        }
        let status = reply["step_status"] as? String
        if let status, !["succeeded", "failed", "cancelled"].contains(status) {
            throw HubError.badResponse("invalid executor step status")
        }
        return .init(accepted: accepted, fence: fence, stepStatus: status)
    }

    func call(name: String, args: [String: Any] = [:]) async throws -> [String: Any] {
        do {
            return try await callOnce(name: name, args: args)
        } catch {
            let s = String(describing: error)
            if s.contains("Session not found") || s.contains("Missing session ID") {
                sessionId = nil
                return try await callOnce(name: name, args: args)
            }
            NSLog("Pack App hub call %@ failed: %@", name, String(describing: error))
            throw error
        }
    }

}

/// Hub requests carry dispatcher credentials. Never follow redirects, even
/// when the original host passed the Pack URL allowlist.
private final class NoHubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
