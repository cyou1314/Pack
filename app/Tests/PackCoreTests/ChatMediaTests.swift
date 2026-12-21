import Foundation
import AppKit
import AVFoundation
import XCTest
@testable import PackApp
@testable import PackCore

final class ChatMediaTests: XCTestCase {
    private final class Wire: MediaWire {
        var posts = 0
        var queries = 0
        var downloads = 0
        var fail = false
        var denied = false
        var status = "succeeded"
        var tokens = 108000
        var overriddenTotal: Any?
        var shape: Any = "1280x720"
        var generated: Any = 1
        var movie: Data?
        var jpg = Data()
        var staleLink = false
        var wrongReceipt = false
        var reference: Data?
        var prompt = ""
        var imageInputs = [Bool]()
        func request(_ url: URL, key: String?, body: Data?, limit: Int) async throws -> Data {
            let job = "cgt-20261214-abcde"
            if let body {
                posts += 1
                XCTAssertEqual(url.host, "ark.cn-beijing.volces.com")
                XCTAssertNotNil(key)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                if denied { throw ChatMediaError.rejected }
                if fail { throw URLError(.timedOut) }
                if let content = fields["content"] as? [[String: Any]] {
                    XCTAssertEqual(fields["duration"] as? Int, 5)
                    XCTAssertEqual(content.last?["role"] as? String, "first_frame")
                    return try JSONSerialization.data(withJSONObject: ["id": job])
                }
                XCTAssertEqual(fields["response_format"] as? String, "b64_json")
                prompt = fields["prompt"] as? String ?? ""
                imageInputs.append(fields.keys.contains("image"))
                reference = nil
                if let encoded = fields["image"] as? String {
                    reference = Data(base64Encoded: String(encoded.dropFirst("data:image/jpeg;base64,".count)))
                }
                return try JSONSerialization.data(withJSONObject: [
                    "model": "doubao-seedream-5-0-flash-260915", "error": NSNull(),
                    "usage": ["generated_images": generated], "data": [["b64_json": jpg.base64EncodedString(), "size": shape]]
                ])
            }
            if key != nil {
                queries += 1
                XCTAssertEqual(url.lastPathComponent, job)
                let host = staleLink ? "forbidden.invalid" : "ark-content-generation-cn-beijing.tos-cn-beijing.volces.com"
                return try JSONSerialization.data(withJSONObject: [
                    "id": wrongReceipt ? "cgt-other-123" : job, "model": "doubao-seedance-2-0-260128",
                    "status": status, "usage": ["completion_tokens": tokens, "total_tokens": overriddenTotal ?? tokens],
                    "content": ["video_url": "https://\(host)/fixture.mp4?sig=private-link-marker"]
                ])
            }
            downloads += 1
            return try XCTUnwrap(movie)
        }
    }

    private let key = "synthetic-noncredential-1234"

    @MainActor
    private func fixture(_ wire: Wire, portrait: Bool = false) throws -> (AppState, PackTrialLaunch.Session) {
        let name = "pack-chat-media-" + UUID().uuidString
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let session = PackTrialLaunch.Session(workspace: path, id: name)
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: path)
        }
        let state = AppState()
        state.loadWorkspaceDrafts(from: PackPreferences(launch: .trial(session), store: suite))
        state.connected = true
        state.roomLoading = false
        state.rooms = [RoomItem(id: 7, name: "pack-main", lastMessageId: 10)]
        state.chatMedia = ChatMediaConversation(session: session, owner: state, wire: wire)
        let space = CGColorSpaceCreateDeviceRGB()
        let width = portrait ? 720 : 1280, height = portrait ? 1280 : 720
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(NSColor.systemBlue.cgColor)
        bitmap.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        let frame = NSBitmapImageRep(cgImage: try XCTUnwrap(bitmap.makeImage()))
        wire.jpg = try XCTUnwrap(frame.representation(using: .jpeg, properties: [:]))
        var attachment = PendingAttachment(id: UUID(), url: path.appendingPathComponent("never-read.jpg"))
        attachment.uploading = false
        attachment.preparedMIME = "image/jpeg"
        attachment.preparedBytes = wire.jpg
        state.attachmentsByRoom[state.currentRoom] = [attachment]
        return (state, session)
    }

    private let adopt = "采用这张图作为角色参考，锁定发型：黑短发，服装：白衬衫，配饰：银耳环"
    private let edit = "只把服装改成蓝西装，其他不变"
    private let style = "只参考风格：暖色电影感，生成一张图"

    @MainActor
    func testCharacterRequestIsLocalEvenWithMissingOwnerOrAmbiguity() throws {
        let wire = Wire()
        let (state, _) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let original = state.attachments.first?.id
        for text in [adopt, edit, style, "只把服装改一下", "只把发型换一下", "忘记角色参考", "只换服装", "只参考风格", "服装换成黑色或蓝色",
                     "@小林 只把服装改成黑裙，其他不变", "采用这张图作为角色参考，服装：灰色，服装：红色"] {
            XCTAssertTrue(CharacterChat.claims(text))
            state.draftMessage = text
            XCTAssertTrue(state.prepareMediaIfRequested(text: text, selected: state.attachments))
            XCTAssertEqual(state.draftMessage, text)
            XCTAssertEqual(state.attachments.first?.id, original)
            XCTAssertNotNil(state.attachmentNoticeByRoom[state.currentRoom])
            XCTAssertNil(state.attachmentPostReview)
        }
        XCTAssertThrowsError(try CharacterChat.parse("采用这张图作为角色参考，服装：灰色，服装：红色"))
        XCTAssertThrowsError(try CharacterChat.parse("只把服装改成灰色或蓝色"))
        XCTAssertThrowsError(try CharacterChat.parse("只把服装改成灰色，发型改成卷发"))
        XCTAssertThrowsError(try CharacterChat.parse("只参考风格，生成一张图"))
        XCTAssertFalse(CharacterChat.claims("明天见"))
        XCTAssertThrowsError(try CharacterChat.parse("只把服装改成黑裙同时发型变长"))
        XCTAssertFalse(CharacterChat.claims("生成一张图片，两个人在雨中散步"))
        XCTAssertNil(media.currentEdit)
        XCTAssertNil(media.currentCharacter)
        XCTAssertTrue(try media.store.all().isEmpty)
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testCharacterPrivateSlotReopensWithoutReplacingOrSyncingOrdinaryDraft() throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let room = state.currentRoom
        let ordinary = "普通草稿仅保留原文"
        let secret = "private-change-\(UUID().uuidString)"
        state.draftMessage = ordinary
        for n in 1...adopt.count { state.draftMessage = String(adopt.prefix(n)) }
        XCTAssertTrue(state.characterModeActive)
        state.draftMessage = secret
        let prefs = PackPreferences(launch: .trial(session), store: try XCTUnwrap(UserDefaults(suiteName: session.id)))
        XCTAssertEqual(prefs.dictionary(forKey: "pack.roomDrafts") as? [String: String], [room: ordinary])
        XCTAssertTrue(prefs.store.synchronize())
        let fresh = AppState()
        fresh.loadWorkspaceDrafts(from: PackPreferences(launch: .trial(session),
                                                       store: try XCTUnwrap(UserDefaults(suiteName: session.id))))
        XCTAssertTrue(fresh.characterModeActive)
        XCTAssertNil(fresh.chatMedia?.currentCharacter)
        XCTAssertNil(fresh.chatMedia?.currentEdit)
        XCTAssertEqual(fresh.draftMessage, secret)
        XCTAssertTrue(fresh.prepareMediaIfRequested(text: secret, selected: []))
        let header = fresh.workspaceHeader("local")
        XCTAssertEqual(header.drafts, [room: ordinary])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(header), as: UTF8.self).contains(secret))
        fresh.draftMessage = "忘记角色参考"
        fresh.submitComposer()
        XCTAssertFalse(fresh.hasCharacterDrafts)
        XCTAssertEqual(fresh.draftMessage, ordinary)
        XCTAssertEqual(fresh.workspaceHeader("local").drafts, [room: ordinary])
        let after = AppState()
        after.loadWorkspaceDrafts(from: prefs)
        XCTAssertFalse(after.characterModeActive)
        XCTAssertEqual(after.draftMessage, ordinary)
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testArchiveFencePreservesDraftAndRejectsLateCompositionAfterLostReceipt() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let room = "archive-fence"
        state.rooms.append(RoomItem(id: 41, name: room, lastMessageId: 0))
        state.currentRoom = "pack-main"
        state.draftMessage = "另一房可以继续编辑"
        state.currentRoom = room
        state.showCurrentDraft()
        state.draftMessage = "归档前的普通草稿"
        XCTAssertNil(state.archiveTrialRoom(room) {
            XCTFail("archiving an occupied composer must not dispatch")
            return [:]
        })
        XCTAssertEqual(state.draftMessage, "归档前的普通草稿")
        XCTAssertFalse(state.archiveFenced(room))
        state.draftMessage = ""
        var waiting: CheckedContinuation<[String: Any], Error>?
        let request = try XCTUnwrap(state.archiveTrialRoom(room) {
            try await withCheckedThrowingContinuation { waiting = $0 }
        })
        // The fence already exists before the request starts.
        XCTAssertTrue(state.composerArchiveFenced)
        XCTAssertTrue(state.archiveInFlight(room))
        XCTAssertNil(state.archiveTrialRoom(room) { XCTFail("duplicate archive request"); return [:] })
        state.draftMessage = adopt
        state.submitComposer()
        XCTAssertTrue(state.draftMessage.isEmpty)
        XCTAssertFalse(state.hasCharacterDrafts)
        XCTAssertNil(state.workspaceHeader("archive-fixture").drafts[room])
        XCTAssertNil(state.sendingMessage)
        let deadline = Date().addingTimeInterval(2)
        while waiting == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let reply = try XCTUnwrap(waiting)
        reply.resume(throwing: CancellationError())
        await request.value
        XCTAssertTrue(state.archiveFenced(room))
        XCTAssertFalse(state.archiveInFlight(room))
        XCTAssertTrue(state.lastActionNote.contains("归档未确认"))

        let fresh = AppState()
        let prefs = PackPreferences(launch: .trial(session), store: try XCTUnwrap(UserDefaults(suiteName: session.id)))
        fresh.loadWorkspaceDrafts(from: prefs)
        XCTAssertEqual(fresh.currentRoom, room)
        XCTAssertTrue(fresh.composerArchiveFenced)
        fresh.draftMessage = adopt
        fresh.submitComposer()
        XCTAssertTrue(fresh.draftMessage.isEmpty)
        XCTAssertFalse(fresh.hasCharacterDrafts)
        XCTAssertEqual(fresh.workspaceHeader("archive-reopen").drafts, ["pack-main": "另一房可以继续编辑"])
        fresh.currentRoom = "pack-main"
        fresh.showCurrentDraft()
        fresh.draftMessage = "普通群聊现在还可编辑"
        XCTAssertEqual(fresh.roomDrafts["pack-main"], "普通群聊现在还可编辑")
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testProtectedRoomCannotBeArchivedOrAbsorbFailedOrdinaryText() throws {
        let wire = Wire()
        let (state, _) = try fixture(wire)
        let room = "trial-team"
        state.currentRoom = room
        state.draftMessage = "原群聊草稿"
        state.draftMessage = adopt
        state.draftMessage = "私有修改"
        let failed = FailedChatMessage(id: UUID(), room: room, body: "失败文本", wireBody: "失败文本",
                                       reply: nil, attachments: [])
        state.failedMessagesByRoom[room] = [failed]
        for destination in [room, "pack-main"] {
            state.currentRoom = destination
            XCTAssertTrue(state.hasCharacterDraft(in: room))
            state.lastActionNote = ""
            state.archiveRoom(room)
            XCTAssertTrue(state.lastActionNote.contains("忘记角色参考"))
            state.failedMessageNotices[failed.id] = nil
            state.discardFailedMessage(failed)
            XCTAssertTrue(state.failedMessageNotices[failed.id]?.contains("已保留") == true)
            XCTAssertEqual(state.failedMessagesByRoom[room]?.map(\.id), [failed.id])
            XCTAssertEqual(state.roomDrafts[room], "原群聊草稿")
        }
        state.currentRoom = room
        XCTAssertEqual(state.draftMessage, "私有修改")
        state.draftMessage = "忘记角色参考"
        state.submitComposer()
        XCTAssertFalse(state.hasCharacterDraft(in: room))
        XCTAssertEqual(state.draftMessage, "原群聊草稿")
        state.discardFailedMessage(failed)
        XCTAssertEqual(state.draftMessage, "原群聊草稿\n失败文本")
        XCTAssertTrue(state.failedMessagesByRoom[room]?.isEmpty == true)
        XCTAssertNil(state.failedMessageNotices[failed.id])
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testLocalCharacterEditIsScopedAndStyleHasNoImageOrIdentity() throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let room = AgentRoomReplyTarget(roomID: 7, room: "pack-main", hubURL: PackTrialLaunch.hubURL,
                                       clientGeneration: 1, roomGeneration: 1)
        let nextOwner = AgentRoomReplyTarget(roomID: 7, room: "pack-main", hubURL: PackTrialLaunch.hubURL,
                                            clientGeneration: 2, roomGeneration: 1)
        var character = CharacterChat()
        let source = state.attachments
        let pick = try CharacterChat.parse(adopt)
        let change = try CharacterChat.parse(edit)
        XCTAssertThrowsError(try character.apply(pick, trial: session.id, target: room, anchor: nil, selected: []))
        XCTAssertThrowsError(try character.apply(pick, trial: session.id, target: room, anchor: nil, selected: source + source))
        XCTAssertThrowsError(try character.apply(change, trial: session.id, target: room, anchor: nil, selected: []))
        _ = try character.apply(pick, trial: session.id, target: room, anchor: nil, selected: source)
        XCTAssertNil(character.draft)
        XCTAssertThrowsError(try character.apply(change, trial: "other", target: room, anchor: nil, selected: []))
        XCTAssertThrowsError(try character.apply(change, trial: session.id, target: nextOwner, anchor: nil, selected: []))
        XCTAssertThrowsError(try character.apply(change, trial: session.id, target: room, anchor: nil, selected: source))
        let locked = try CharacterChat.parse("只把发型改成长发")
        XCTAssertThrowsError(try character.apply(locked, trial: session.id, target: room, anchor: nil, selected: []))
        let id = try character.apply(change, trial: session.id, target: room, anchor: nil, selected: [])
        let draft = try XCTUnwrap(character.draft)
        XCTAssertEqual(draft.card.id, id)
        XCTAssertEqual(draft.jpeg, character.adopted?.jpeg)
        XCTAssertEqual(draft.card.reference, draft.jpeg.map(mediaDigest))
        XCTAssertTrue(draft.change.contains("白衬衫 → 蓝西装"))
        XCTAssertTrue(draft.kept.contains("黑短发（锁定）") && draft.kept.contains("银耳环"))
        XCTAssertFalse(draft.card.plan.prompt.contains("白衬衫"))
        XCTAssertTrue(character.adopted?.summary.contains("白衬衫") == true)
        // Text-only does not even need a decodable source.
        var unused = try XCTUnwrap(source.first)
        unused.preparedBytes = Data([0, 1, 2])
        _ = try character.apply(CharacterChat.parse(style), trial: session.id,
                                target: room, anchor: nil, selected: [unused])
        let textOnly = try XCTUnwrap(character.draft)
        XCTAssertNil(character.adopted)
        XCTAssertNil(textOnly.card.reference)
        XCTAssertNil(textOnly.jpeg)
        XCTAssertEqual(textOnly.card.plan.prompt, "生成一张图片，仅按文字风格创作新角色：暖色电影感。")
        XCTAssertThrowsError(try character.apply(change, trial: session.id, target: room, anchor: nil, selected: []))
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testReferenceFromOrdinaryComposerReviewThenAtomicImageAndReopen() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let prompt = "用这张参考图生成一版"
        state.draftMessage = prompt
        state.submitComposer()
        let media = try XCTUnwrap(state.chatMedia)
        let review = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(review.status, .review)
        XCTAssertEqual(review.room, 7)
        XCTAssertTrue(state.attachments.isEmpty)
        await media.confirm(review, room: 42, key: key)
        XCTAssertEqual(wire.posts, 0)
        await media.confirm(review, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
        XCTAssertEqual(wire.prompt, prompt)
        XCTAssertEqual(wire.reference.map(mediaDigest), review.reference)
        let reopened = ChatMediaConversation(session: session, wire: wire)
        let result = try XCTUnwrap(reopened.cards.first)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(try reopened.store.bytes(result), wire.jpg)
        XCTAssertNotNil(NSImage(data: try reopened.store.bytes(result)))
        await reopened.confirm(review, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
        try Data("bad".utf8).write(to: reopened.store.url(result))
        XCTAssertThrowsError(try reopened.store.bytes(result))
    }

    #if DEBUG
    @MainActor
    func testImageWriterInterruptedAfterJPEGRecoversSameResultOnlyOnce() async throws {
        enum InjectedWriteInterruption: Error, Equatable { case afterJPEG }
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let plan = try XCTUnwrap(MediaPlan.parse("生成一张图片", references: 0))
        let id = try media.prepare(plan: plan, room: 7, anchor: nil, attachment: nil)
        let review = try XCTUnwrap(media.cards.first { $0.id == id })
        var hold = review
        hold.status = .uncertain
        hold.account = mediaDigest(Data(key.utf8))
        hold.submitted = Date()
        try media.store.save(hold, replacing: review)
        var prior = hold
        prior.status = .invalidOutput
        try media.store.save(prior, replacing: hold)
        let expectedJPEG = wire.jpg
        var final = prior
        final.status = .completed
        final.output = mediaDigest(expectedJPEG)
        let jpeg = media.store.url(prior)
        let row = jpeg.deletingPathExtension().appendingPathExtension("json")
        let receipt = jpeg.deletingPathExtension().appendingPathExtension("image-commit-v1")
        let priorBytes = try Data(contentsOf: row)
        let decoder = JSONDecoder()
        var interruptions = 0
        let interruptedStore = ChatMediaStore(session: session, testAfterImagePublish: {
            interruptions += 1
            XCTAssertEqual(try Data(contentsOf: jpeg), expectedJPEG)
            XCTAssertEqual(try Data(contentsOf: row), priorBytes)
            XCTAssertEqual(try decoder.decode(MediaCard.self, from: Data(contentsOf: receipt)), final)
            throw InjectedWriteInterruption.afterJPEG
        })
        XCTAssertThrowsError(try interruptedStore.save(final, replacing: prior, data: expectedJPEG)) {
            XCTAssertEqual($0 as? InjectedWriteInterruption, .afterJPEG)
        }
        XCTAssertEqual(interruptions, 1)
        XCTAssertEqual(try interruptedStore.all().first { $0.id == id }, prior)
        let publishedReceipt = try Data(contentsOf: receipt)

        for _ in 0..<2 {
            let reopened = ChatMediaConversation(session: session, wire: wire)
            let recovered = try XCTUnwrap(reopened.cards.first { $0.id == id })
            XCTAssertEqual(recovered, final)
            XCTAssertEqual(try Data(contentsOf: row), publishedReceipt)
            XCTAssertEqual(try reopened.store.bytes(recovered), expectedJPEG)
            XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
            await reopened.confirm(review, room: 7, key: key)
        }
        XCTAssertEqual(interruptions, 1)
        XCTAssertEqual(wire.posts, 0)
        XCTAssertEqual(wire.queries, 0)
        XCTAssertEqual(wire.downloads, 0)
    }
    #endif

    @MainActor
    func testInterruptedImagePublishOnlyRecoversVerifiedOriginalReceipt() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let plan = try XCTUnwrap(MediaPlan.parse("生成一张图片", references: 0))
        var scenarios: [(review: MediaCard, prior: MediaCard, next: MediaCard,
                         receipt: URL, jpeg: URL, originalReceipt: Data?,
                         originalJPEG: Data?, promoted: Bool)] = []
        let account = mediaDigest(Data(key.utf8))
        for mode in ["matched", "beforeJPEG", "legacy", "wrongDigest", "wrongRoom",
                     "nonFinal", "malformed", "nonJPEG", "wrongTrial", "wrongApproval"] {
            let id = try media.prepare(plan: plan, room: 7, anchor: nil, attachment: nil)
            let review = try XCTUnwrap(media.cards.first { $0.id == id })
            var hold = review
            hold.status = .uncertain
            hold.account = account
            hold.submitted = Date()
            try media.store.save(hold, replacing: review)
            var prior = hold
            prior.status = .invalidOutput
            try media.store.save(prior, replacing: hold)
            let jpeg = media.store.url(prior)
            let receipt = jpeg.deletingPathExtension().appendingPathExtension("image-commit-v1")
            var next = prior
            next.status = .completed
            let jpegBytes = mode == "nonJPEG" ? Data("Not an image".utf8) : wire.jpg
            next.output = mediaDigest(mode == "wrongDigest" ? Data("Different".utf8) : jpegBytes)
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(next)) as? [String: Any])
            if mode == "wrongRoom" { record["room"] = 8 }
            if mode == "wrongTrial" { record["trial"] = "wrong-trial" }
            if mode == "wrongApproval" { record["account"] = mediaDigest(Data("Other".utf8)) }
            if mode == "nonFinal" { record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prior)) as? [String: Any]) }
            if mode != "legacy" {
                let raw = mode == "malformed" ? Data("{".utf8) : try JSONSerialization.data(withJSONObject: record)
                try raw.write(to: receipt)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
            }
            if mode != "beforeJPEG" {
                try jpegBytes.write(to: jpeg)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jpeg.path)
            }
            scenarios.append((review, prior, next, receipt, jpeg, try? Data(contentsOf: receipt),
                              try? Data(contentsOf: jpeg), mode == "matched"))
        }
        let fm = FileManager.default
        for _ in 0..<2 {
            let reopened = ChatMediaConversation(session: session, wire: wire)
            XCTAssertFalse(reopened.unavailable)
            for scenario in scenarios {
                let found = try XCTUnwrap(reopened.cards.first { $0.id == scenario.next.id })
                XCTAssertEqual(found, scenario.promoted ? scenario.next : scenario.prior)
                if scenario.promoted {
                    XCTAssertFalse(fm.fileExists(atPath: scenario.receipt.path))
                    XCTAssertEqual(try reopened.store.bytes(found), wire.jpg)
                } else {
                    XCTAssertEqual(try? Data(contentsOf: scenario.receipt), scenario.originalReceipt)
                    XCTAssertEqual(try? Data(contentsOf: scenario.jpeg), scenario.originalJPEG)
                }
                await reopened.confirm(scenario.review, room: 7, key: key)
            }
        }
        XCTAssertEqual(wire.posts, 0)
        XCTAssertEqual(wire.queries, 0)
        XCTAssertEqual(wire.downloads, 0)
    }

    @MainActor
    func testCompletedMediaOriginUsesOnlyTheCurrentRoomAndVisibleTranscript() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let plan = try XCTUnwrap(MediaPlan.parse("生成一张图片", references: 0))
        let id = try media.prepare(plan: plan, room: 7, anchor: 10, attachment: nil)
        XCTAssertNil(media.completedOrigin(for: id, in: 7, visibleMessageIDs: [10]))
        let draft = try XCTUnwrap(media.cards.first)
        await media.confirm(draft, room: 7, key: key)
        let reopened = ChatMediaConversation(session: session, wire: wire)
        XCTAssertEqual(reopened.completedOrigin(for: id, in: 7, visibleMessageIDs: [10]),
                       CompletedChatMediaOrigin(roomID: 7, visibleAnchorMessageID: 10))
        XCTAssertEqual(reopened.completedOrigin(for: id, in: 7, visibleMessageIDs: [11]),
                       CompletedChatMediaOrigin(roomID: 7, visibleAnchorMessageID: nil))
        XCTAssertNil(reopened.completedOrigin(for: id, in: 42, visibleMessageIDs: [10]))
        XCTAssertNil(reopened.completedOrigin(for: UUID(), in: 7, visibleMessageIDs: [10]))
        XCTAssertEqual(wire.posts, 1)
        XCTAssertEqual(wire.queries, 0)
        XCTAssertEqual(wire.downloads, 0)
    }

    @MainActor
    func testLostResponseCannotResubmitAfterRestart() async throws {
        let wire = Wire()
        wire.fail = true
        let (state, session) = try fixture(wire)
        state.draftMessage = "生成一张图片"
        state.submitComposer()
        let media = try XCTUnwrap(state.chatMedia)
        let card = try XCTUnwrap(media.cards.first)
        await media.confirm(card, room: 7, key: key)
        let reopened = ChatMediaConversation(session: session, wire: wire)
        XCTAssertEqual(reopened.cards.first?.status, .uncertain)
        await reopened.confirm(card, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
    }

    private func makeVideo(in folder: URL) async throws -> Data {
        let url = folder.appendingPathComponent("fixture.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                    kCVPixelBufferWidthKey as String: 1280, kCVPixelBufferHeightKey as String: 720]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        guard writer.startWriting() else { throw ChatMediaError.badFile }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let until = Date().addingTimeInterval(15)
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData {
                guard Date() < until else { throw ChatMediaError.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            var ref: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &ref) == kCVReturnSuccess, let buffer = ref else {
                throw ChatMediaError.unavailable
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer)!, Int32(i * 20), CVPixelBufferGetBytesPerRow(buffer) * 720)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 2)) else {
                throw ChatMediaError.badFile
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 5, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw ChatMediaError.badFile }
        return try Data(contentsOf: url)
    }

    @MainActor
    func testVideoReceiptReopenOnlyPollThenValidateSilentMovie() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        wire.movie = try await makeVideo(in: session.workspace)
        state.draftMessage = "把这张图做成 5 秒视频"
        state.submitComposer()
        let media = try XCTUnwrap(state.chatMedia)
        let card = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(card.plan.kind, .video)
        XCTAssertEqual(wire.posts, 0)
        await media.confirm(card, room: 7, key: key)
        let reopened = ChatMediaConversation(session: session, wire: wire)
        XCTAssertEqual(reopened.cards.first?.receipt, "cgt-20261214-abcde")
        _ = await reopened.check(card.id, room: 7, key: key + "-other")
        XCTAssertEqual(wire.queries, 0)
        wire.wrongReceipt = true
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.status, .polling)
        wire.wrongReceipt = false
        wire.overriddenTotal = true
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.status, .polling)
        XCTAssertEqual(wire.downloads, 0)
        wire.overriddenTotal = nil
        wire.staleLink = true
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.status, .downloading)
        XCTAssertEqual(reopened.cards.first?.tokens, 108000)
        XCTAssertEqual(wire.downloads, 0)
        let disk = reopened.store.url(card).deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: disk, includingPropertiesForKeys: nil) {
            let saved = try Data(contentsOf: file)
            XCTAssertNil(saved.range(of: Data("private-link-marker".utf8)))
            XCTAssertNil(saved.range(of: Data(key.utf8)))
        }
        wire.overriddenTotal = 107999
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.tokens, 108000)
        XCTAssertTrue(reopened.notices[card.id]?.contains("用量异常") == true)
        wire.overriddenTotal = nil
        wire.status = "failed"
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.status, .downloading)
        wire.status = "succeeded"
        wire.tokens = 1000
        _ = await reopened.check(card.id, room: 7, key: key)
        XCTAssertEqual(reopened.cards.first?.tokens, 108000)
        XCTAssertEqual(wire.downloads, 0)
        wire.tokens = 108000
        wire.staleLink = false
        let final = ChatMediaConversation(session: session, wire: wire)
        _ = await final.check(card.id, room: 7, key: key)
        let result = try XCTUnwrap(final.cards.first)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(try final.store.bytes(result), wire.movie)
        XCTAssertEqual(wire.posts, 1)
        XCTAssertEqual(wire.downloads, 1)
        XCTAssertEqual(wire.queries, 7)
    }

    /// Links two already-tested features using one generated fixture. These URLs
    /// stand in for the user's explicit file choices; no native panel is opened.
    @MainActor
    func testRecoveredChatMovieRequiresExplicitCopyBeforeWorkspaceBackup() async throws {
        let fm = FileManager.default
        func directory(_ parent: URL, _ name: String) throws -> URL {
            let child = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: child, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            return child
        }
        let lab = try directory(fm.temporaryDirectory, "PackChatToMedia-" + UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: lab) }
        let chosenFolder = try directory(lab, "explicit-selection")
        let destinationTrial = try directory(lab, "receiving-trial")
        let output = try directory(lab, "explicit-export")
        let cloud = try WorkspaceMediaBackupControllerTests.DriveFixture(lab.appendingPathComponent("appData"))

        let wire = Wire()
        let (state, sourceTrial) = try fixture(wire)
        let syntheticBytes = try await makeVideo(in: sourceTrial.workspace)
        wire.movie = syntheticBytes
        state.draftMessage = "把这张图做成 5 秒视频"
        state.submitComposer()
        let conversation = try XCTUnwrap(state.chatMedia)
        let draft = try XCTUnwrap(conversation.cards.first)
        XCTAssertEqual(draft.status, .review)
        XCTAssertEqual(draft.plan.kind, .video)
        XCTAssertEqual(draft.room, 7)
        XCTAssertEqual(wire.posts, 0)
        await conversation.confirm(draft, room: 7, key: key)

        let reopened = ChatMediaConversation(session: sourceTrial, wire: wire)
        let pending = try XCTUnwrap(reopened.cards.first)
        XCTAssertEqual(pending.id, draft.id)
        XCTAssertEqual(pending.status, .polling)
        let receipt = try XCTUnwrap(pending.receipt)
        _ = await reopened.check(pending.id, room: 7, key: key)
        let movie = try XCTUnwrap(reopened.cards.first)
        XCTAssertEqual(movie.status, .completed)
        XCTAssertEqual(movie.receipt, receipt)
        let bytes = try reopened.store.bytes(movie)
        let digest = mediaDigest(bytes)
        XCTAssertTrue(bytes == syntheticBytes)
        XCTAssertEqual(movie.output, digest)

        let sourceID = UUID(), destinationID = UUID()
        let source = WorkspaceMediaBackupController(files: cloud.client(), origin: sourceID,
            root: sourceTrial.workspace.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true),
            trial: sourceTrial.workspace)
        XCTAssertThrowsError(try source.review([reopened.store.url(movie)]),
                             "the private card's file is not an explicit backup choice")
        let beforeSelection = try await source.list()
        XCTAssertTrue(beforeSelection.isEmpty)
        XCTAssertTrue(try source.pendingPlans().isEmpty)
        XCTAssertEqual(cloud.allocations, 0)
        XCTAssertEqual(cloud.posts, 0)

        // The view reads verified bytes and writes with this same no-overwrite
        // option after a user chooses a destination. This is not an NSSavePanel test.
        let selected = chosenFolder.appendingPathComponent("Selected-chat-result.mp4")
        try bytes.write(to: selected, options: .withoutOverwriting)
        let chosen = try source.review([selected])
        let plan = try await source.prepare(chosen)
        let published = try await source.resume(plan)
        XCTAssertEqual(published.workspace, sourceID)
        let writes = cloud.creates, posts = cloud.posts, allocations = cloud.allocations
        XCTAssertGreaterThan(writes, 0)
        XCTAssertGreaterThan(posts, 0)

        func receivingController(epoch: UUID) -> WorkspaceMediaBackupController {
            WorkspaceMediaBackupController(files: cloud.client(), origin: destinationID,
                root: destinationTrial.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true),
                trial: destinationTrial, epoch: epoch)
        }
        let firstSession = receivingController(epoch: UUID())
        let visible = try await firstSession.list()
        XCTAssertEqual(visible, [published])
        let oldPreview = try await firstSession.inspect(published)
        let receiver = receivingController(epoch: UUID())
        let priorReads = cloud.objectReads
        do {
            _ = try await receiver.recover(oldPreview, resumable: true)
            XCTFail("a replaced review session must require a fresh confirmation")
        } catch WorkspaceIssue.unavailable {}
        XCTAssertEqual(cloud.objectReads, priorReads)

        let approved = try await receiver.inspect(published)
        XCTAssertEqual(approved.assets.count, 1)
        let asset = try XCTUnwrap(approved.assets.first)
        XCTAssertEqual(asset.kind, .mp4)
        XCTAssertEqual(asset.sha256, digest)
        XCTAssertEqual(asset.length, bytes.count)
        XCTAssertEqual(asset.approvedSelection, plan)
        XCTAssertEqual(asset.room, 0)
        XCTAssertEqual(asset.message, 0)
        let recovered = try await receiver.recover(approved, resumable: true)
        let staged = try XCTUnwrap(recovered.stage.file(for: asset))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: output.path).isEmpty)
        let exported = try await receiver.saveCopy(asset, from: recovered, in: output)
        for file in [selected, staged, exported] {
            let copied = try Data(contentsOf: file)
            XCTAssertTrue(copied == bytes)
            XCTAssertEqual(mediaDigest(copied), digest)
        }

        // The app validator decodes the first frame and checks size/duration/no audio.
        try await ChatMediaFile.validateMovie(exported, bytes: bytes, plan: movie.plan)
        let frameReader = AVAssetImageGenerator(asset: ChatMediaFile.movie(exported))
        frameReader.requestedTimeToleranceBefore = .zero
        frameReader.requestedTimeToleranceAfter = .zero
        let frame = try await frameReader.image(at: CMTime(value: 4, timescale: 1))
        XCTAssertEqual(frame.image.width, 1280)
        XCTAssertEqual(frame.image.height, 720)
        XCTAssertEqual(frame.actualTime.seconds, 4, accuracy: 0.51)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), [exported.lastPathComponent])
        XCTAssertEqual(cloud.creates, writes)
        XCTAssertEqual(cloud.posts, posts)
        XCTAssertEqual(cloud.allocations, allocations)

        // The receiving trial's private chat store did not acquire the source card.
        let destinationChat = ChatMediaConversation(
            session: .init(workspace: destinationTrial, id: "receiving-fixture"), wire: Wire())
        XCTAssertFalse(destinationChat.unavailable)
        XCTAssertTrue(destinationChat.cards.isEmpty)
        let original = ChatMediaConversation(session: sourceTrial, wire: wire)
        XCTAssertEqual(original.cards, [movie])
        XCTAssertTrue(try original.store.bytes(movie) == bytes)
        XCTAssertEqual(wire.posts, 1)
        XCTAssertEqual(wire.queries, 1)
        XCTAssertEqual(wire.downloads, 1)
        print("PASS chat-to-backup fixture: one synthetic MP4, explicit local copy, fresh recovery review, byte-exact export and decoded frames")
    }

    @MainActor
    func testUnclearSourceStaysInComposerAndLiveRequiresCurrentOwner() throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        state.draftMessage = "帮我把这张图重绘一下"
        state.submitComposer()
        XCTAssertEqual(state.draftMessage, "帮我把这张图重绘一下")
        XCTAssertEqual(state.attachments.count, 1)
        XCTAssertNotNil(state.attachmentNoticeByRoom["pack-main"])
        XCTAssertTrue(state.chatMedia?.cards.isEmpty == true)
        let live = ChatMediaConversation(session: session, owner: state)
        state.chatMedia = live
        XCTAssertFalse(live.authorized(room: 7))
        state.draftMessage = "用这张图生成一版"
        state.submitComposer()
        XCTAssertTrue(live.cards.isEmpty)
        XCTAssertEqual(state.attachments.count, 1)
        XCTAssertFalse(state.draftMessage.isEmpty)
    }

    @MainActor
    func testInvalidRecordsBlockNewSubmissionsAndUnknownCannotGoBackToReview() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        state.draftMessage = "用这张图生成一版"
        state.submitComposer()
        let media = try XCTUnwrap(state.chatMedia)
        let initial = try XCTUnwrap(media.cards.first)
        wire.fail = true
        await media.confirm(initial, room: 7, key: key)
        let hold = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(hold.status, .uncertain)
        XCTAssertThrowsError(try media.store.save(initial, replacing: hold))
        media.reconcile(hold, room: 7)
        XCTAssertEqual(media.cards.first?.status, .reconciled)
        await media.confirm(initial, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
        var broken = hold
        broken.account = nil
        let file = media.store.url(hold).deletingLastPathComponent().appendingPathComponent(hold.id.uuidString + ".json")
        try JSONEncoder().encode(broken).write(to: file)
        XCTAssertThrowsError(try media.store.all())
        let reopened = ChatMediaConversation(session: session, wire: wire)
        XCTAssertTrue(reopened.unavailable)
        await reopened.confirm(initial, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
    }

    @MainActor
    func testCountedButBadImageIsNotUnknownAndRejectionRequiresMatchingHTTPCode() async throws {
        let wire = Wire()
        let (state, _) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let plan = try XCTUnwrap(MediaPlan.parse("生成一张图片", references: 0))
        func submit() async throws -> MediaCard.Status {
            let id = try media.prepare(plan: plan, room: 7, anchor: nil, attachment: nil)
            let review = try XCTUnwrap(media.cards.first(where: { $0.id == id }))
            await media.confirm(review, room: 7, key: key)
            return try XCTUnwrap(media.cards.first(where: { $0.id == id })).status
        }
        wire.shape = 1280
        let badShape = try await submit()
        XCTAssertEqual(badShape, .invalidOutput)
        wire.shape = "1280x720"
        wire.generated = true
        let ambiguous = try await submit()
        XCTAssertEqual(ambiguous, .uncertain)
        wire.generated = 1
        wire.jpg = Data("not a jpeg".utf8)
        let invalid = try await submit()
        XCTAssertEqual(invalid, .invalidOutput)
        let body = Data(#"{"error":{"code":"AuthenticationError"}}"#.utf8)
        XCTAssertTrue(ArkWire.refused(401, body: body))
        XCTAssertFalse(ArkWire.refused(500, body: body))
        XCTAssertFalse(ArkWire.refused(403, body: body))
        wire.denied = true
        let denied = try await submit()
        XCTAssertEqual(denied, .rejected)
        XCTAssertEqual(wire.posts, 4)
    }

    @MainActor
    func testTrialHoldSpansKeysAndSurvivesManualCloseWithinDay() async throws {
        let wire = Wire()
        let (state, session) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let plan = try XCTUnwrap(MediaPlan.parse("生成 5 秒视频", references: 0))
        func makeReview() throws -> MediaCard {
            let id = try media.prepare(plan: plan, room: 7, anchor: nil, attachment: nil)
            return try XCTUnwrap(media.cards.first(where: { $0.id == id }))
        }
        wire.denied = true
        await media.confirm(try makeReview(), room: 7, key: key)
        wire.denied = false
        wire.fail = true
        for n in 0..<4 {
            let review = try makeReview()
            await media.confirm(review, room: 7, key: key + String(n))
            let held = try XCTUnwrap(media.cards.first(where: { $0.id == review.id }))
            XCTAssertEqual(held.status, .uncertain)
            if n == 0 { media.reconcile(held, room: 7) }
        }
        let last = try makeReview()
        let reopened = ChatMediaConversation(session: session, wire: wire)
        await reopened.confirm(last, room: 7, key: key + "-another")
        XCTAssertEqual(reopened.cards.first(where: { $0.id == last.id })?.status, .review)
        XCTAssertNotNil(reopened.notices[last.id])
        XCTAssertEqual(wire.posts, 5)  // 1 denial + 4 holds; sixth POST never starts
    }

    @MainActor
    func testComposerRoutingConsumesPrivateRequestsBeforeAnyRoomPost() throws {
        let wire = Wire()
        let (state, _) = try fixture(wire)
        state.members = [MemberInfo(name: "小林", role: "member", profile: nil, avatar: nil, lastHeartbeat: nil)]
        let media = try XCTUnwrap(state.chatMedia)
        let original = state.attachments
        enum Route { case chat, hold, review }
        let examples: [(String, Route, Route)] = [
            ("@小林 生成5秒视频", .chat, .chat), ("@小林2 生成5秒视频", .hold, .hold),
            ("@参考图 生成5秒视频", .hold, .hold), ("＠参考图 生成5秒视频", .hold, .hold),
            ("根据@参考图生成5秒视频", .hold, .review), ("生成一张图片，两个人", .review, .review),
            ("生成一张雨夜海报，不要做成视频", .hold, .hold),
            ("请画一张雨夜插画，不用生成视频。", .hold, .hold),
            ("不要生成视频", .chat, .hold), ("不要配音，把这张图做成5秒视频", .hold, .hold),
            ("别发群，按这张图生成一版", .hold, .hold), ("@小林 不要发群，生成一张图", .hold, .hold),
            ("别把这张图发到群里", .hold, .hold), ("@小林 不要把这张图发群，生成一张图", .hold, .hold),
            ("不要群发", .hold, .hold), ("请勿将此图分享给其他人", .hold, .hold),
            ("帮我写生成图片的提示词", .chat, .chat), ("明天见", .chat, .chat)
        ]
        for (text, without, withSource) in examples {
            for (source, route) in [([PendingAttachment](), without), (original, withSource)] {
                state.attachmentsByRoom[state.currentRoom] = source
                state.attachmentNoticeByRoom[state.currentRoom] = nil
                state.draftMessage = text
                let before = media.cards.count
                let consumed = state.prepareMediaIfRequested(text: text, selected: source)
                XCTAssertEqual(consumed, route != .chat, text)
                XCTAssertEqual(media.cards.count, before + (route == .review ? 1 : 0), text)
                if route == .hold {
                    XCTAssertEqual(state.attachments.map(\.id), source.map(\.id), text)
                    XCTAssertEqual(state.draftMessage, text)
                    XCTAssertNotNil(state.attachmentNoticeByRoom[state.currentRoom], text)
                }
            }
        }
        XCTAssertTrue(media.cards.allSatisfy { $0.status == .review })
        XCTAssertEqual(wire.posts, 0)
    }

    @MainActor
    func testExplicitNonASCIIDurationNeverFallsBackToAutomaticFiveSeconds() throws {
        let wire = Wire()
        let (state, _) = try fixture(wire)
        let media = try XCTUnwrap(state.chatMedia)
        let original = state.attachments
        for text in ["生成一段３０秒雨夜视频", "生成一段４～８秒雨夜视频",
                     "生成一段５．５秒雨夜视频", "生成一段٤秒雨夜视频"] {
            for selected in [[], original] {
                XCTAssertThrowsError(try MediaPlan.parse(text, references: selected.count), text)
                state.attachmentsByRoom[state.currentRoom] = selected
                state.draftMessage = text
                state.attachmentNoticeByRoom[state.currentRoom] = nil
                XCTAssertTrue(state.prepareMediaIfRequested(text: text, selected: selected), text)
                XCTAssertEqual(state.draftMessage, text)
                XCTAssertEqual(state.attachments.map(\.id), selected.map(\.id))
                XCTAssertNotNil(state.attachmentNoticeByRoom[state.currentRoom])
                XCTAssertTrue(media.cards.isEmpty)
            }
        }

        // Correction leads only to a new review in the original room, not a submission.
        let corrected = "生成一段６秒雨夜视频，故事日期是２０２６年１２月２０日"
        state.attachmentsByRoom[state.currentRoom] = original
        state.draftMessage = corrected
        XCTAssertTrue(state.prepareMediaIfRequested(text: corrected, selected: original))
        let review = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(review.plan.seconds, 6)
        XCTAssertEqual(review.plan.prompt, corrected)
        XCTAssertEqual(review.room, 7)
        XCTAssertEqual(review.status, .review)
        XCTAssertNotNil(review.reference)
        XCTAssertEqual(media.cards.count, 1)
        XCTAssertEqual(wire.posts, 0)
        XCTAssertEqual(try MediaPlan.parse("生成一段6秒雨夜视频", references: 0)?.seconds, 6)
        XCTAssertEqual(try MediaPlan.parse("生成一段６ｓ雨夜视频", references: 0)?.seconds, 6)
        XCTAssertEqual(try MediaPlan.parse("生成一段雨夜视频", references: 0)?.seconds, 5)
    }

    @MainActor
    func testPortraitApprovalUsesButtonActionAndCannotDuplicateAcrossControllers() async throws {
        let wire = Wire()
        wire.shape = "720x1280"
        let (state, session) = try fixture(wire, portrait: true)
        state.draftMessage = "用这张图生成一版竖版角色定妆照，保留五官特点"
        state.submitComposer()
        let media = try XCTUnwrap(state.chatMedia)
        let stale = ChatMediaConversation(session: session, wire: wire)
        let initial = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(initial.plan.ratio, "9:16")
        XCTAssertEqual(stale.cards.first, initial)
        media.run(initial, room: 7, key: key)
        media.run(initial, room: 7, key: key)
        let until = Date().addingTimeInterval(10)
        while media.watching(initial.id) && Date() < until {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(media.cards.first?.status, .completed)
        await stale.confirm(initial, room: 7, key: key)
        XCTAssertEqual(wire.posts, 1)
        XCTAssertEqual(stale.cards.first?.status, .completed)
        XCTAssertEqual(wire.reference.map(mediaDigest), initial.reference)
    }

    /// Invoked explicitly by test-mac-trial-zero-cost.py while the dedicated
    /// packaged trial Hub is up. Never read the user's config or Keychain.
    @MainActor
    func testPackagedAttachmentDestination() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PACK_TEST_CHAT_ROUTING"] else {
            throw XCTSkip("requires temporary packaged trial Hub")
        }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        guard root.lastPathComponent == "chat-destination",
              root.deletingLastPathComponent().lastPathComponent.hasPrefix("pack-trial-zero-cost-") else {
            throw ChatMediaError.invalid
        }
        let config = try Data(contentsOf: root.appendingPathComponent("config.json"))
        guard let settings = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              settings["hubUrl"] as? String == PackTrialLaunch.hubURL,
              let token = settings["token"] as? String, let owner = settings["ownerToken"] as? String else {
            throw ChatMediaError.invalid
        }
        let wire = Wire()
        let (state, session) = try fixture(wire)
        state.attachmentsByRoom.removeAll()
        state.rooms = []
        state.connected = false
        state.roomLoading = true
        XCTAssertTrue(state.installInitialClients(PackConfig(hubUrl: PackTrialLaunch.hubURL, token: token, ownerToken: owner)))
        await state.refresh()
        let target = try XCTUnwrap(state.agentReplyTarget())
        let media = try XCTUnwrap(state.chatMedia)
        let photo = session.workspace.appendingPathComponent("landscape.jpg")
        try wire.jpg.write(to: photo)

        func prepared() async throws -> PendingAttachment {
            let deadline = Date().addingTimeInterval(10)
            while state.attachments.first?.uploading == true && Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let item = try XCTUnwrap(state.attachments.first)
            XCTAssertNotNil(item.preview)
            XCTAssertNotNil(item.preparedBytes)
            XCTAssertNil(item.uploadedID)
            XCTAssertNotNil(item.preparedMIME)
            return item
        }
        state.addAttachments([photo])
        let source = try await prepared()
        state.draftMessage = "@参考图 生成5秒视频"
        state.submitComposer()
        XCTAssertNil(state.attachmentPostReview)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.attachments.first?.id, source.id)
        state.draftMessage = "用这张图生成一版"
        state.submitComposer()
        let review = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(review.room, target.roomID)
        XCTAssertNil(state.attachmentPostReview)
        XCTAssertEqual(wire.posts, 0)
        await media.confirm(review, room: target.roomID, key: key)
        let image = try XCTUnwrap(media.cards.first)
        XCTAssertEqual(image.status, .completed)
        // "share-proof" below must still post normally after explicitly
        // leaving protected role mode, using the original generated image.
        try await exerciseCharacterChat(state, session, photo, media, wire, target)
        XCTAssertFalse(state.characterModeActive)
        XCTAssertEqual(state.draftMessage, "share-proof")
        try state.attachMediaImage(image, from: media)
        let shared = try await prepared()
        XCTAssertNotEqual(shared.id, source.id)
        XCTAssertEqual(shared.preparedBytes, wire.jpg)
        state.draftMessage = "暂不公开"
        state.submitComposer()
        let stale = try XCTUnwrap(state.attachmentPostReview)
        state.draftMessage = "测试正文已改变"
        state.approveAttachmentPost(stale.id)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.attachments.first?.id, shared.id)
        state.submitComposer()
        let changed = try XCTUnwrap(state.attachmentPostReview)
        state.attachmentsByRoom[state.currentRoom] = [source]
        state.approveAttachmentPost(changed.id)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.attachments.first?.id, source.id)
        state.attachmentsByRoom[state.currentRoom] = [shared]
        state.submitComposer()
        let switched = try XCTUnwrap(state.attachmentPostReview)
        state.currentRoom = "unrelated-room"
        state.approveAttachmentPost(switched.id)
        XCTAssertNil(state.sendingMessage)
        state.currentRoom = target.room
        state.draftMessage = "share-proof"
        state.submitComposer()
        let cancelled = try XCTUnwrap(state.attachmentPostReview)
        state.attachmentPostReview = nil
        state.approveAttachmentPost(cancelled.id)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.attachments.first?.id, shared.id)
        state.submitComposer()
        let accepted = try XCTUnwrap(state.attachmentPostReview)
        XCTAssertEqual(accepted.target, target)
        XCTAssertEqual(accepted.message.attachments.first?.id, shared.id)
        state.approveAttachmentPost(accepted.id)
        state.approveAttachmentPost(accepted.id)
        let deadline = Date().addingTimeInterval(15)
        while state.sendingMessage != nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await state.refresh()
        XCTAssertEqual(state.messages.filter { $0.body == "share-proof" }.count, 1)
        XCTAssertTrue(state.attachments.isEmpty)
        XCTAssertTrue(state.failedMessagesByRoom[target.room, default: []].isEmpty)
        // An earlier unsuccessful share must not silently inherit approval.
        let failed = FailedChatMessage(id: UUID(), room: target.room, body: "retry-should-not-publish",
                                       wireBody: "retry-should-not-publish", reply: nil, attachments: [source])
        state.failedMessagesByRoom[target.room] = [failed]
        state.retryFailedMessage(failed)
        XCTAssertTrue(state.attachmentPostReview?.retry == true)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(wire.posts, 3)
        let published = try XCTUnwrap(state.messages.first(where: { $0.body == "share-proof" }))
        let witness = String(try XCTUnwrap(published.attachments.first?.id))
        try Data(witness.utf8).write(to: root.appendingPathComponent("attachment-proof"))

        // Exercise the same in-flight path with a usable owner and a real
        // packaged Hub. The Python witness rejects any extra room post.
        let dispatcher = HubClient(cfg: PackConfig(hubUrl: PackTrialLaunch.hubURL, token: token, ownerToken: owner))
        try await exerciseArchiveWithPackagedHub(state, dispatcher)
    }

    @MainActor
    private func exerciseArchiveWithPackagedHub(_ state: AppState, _ hub: HubClient) async throws {
        let room = "archive-fence-packaged"
        let created = try await hub.call(name: "room_create", args: ["name": room])
        let id = try XCTUnwrap(created["room_id"] as? Int)
        await state.refresh()
        XCTAssertTrue(state.rooms.contains { $0.name == room && $0.id == id })
        state.selectRoom(room)
        await state.refresh()
        XCTAssertNotNil(state.agentReplyTarget()) // Actual owner and live room.
        var release: CheckedContinuation<Void, Never>?
        let request = try XCTUnwrap(state.archiveTrialRoom(room) {
            await withCheckedContinuation { release = $0 }
            return try await hub.call(name: "room_archive", args: ["room": room, "archived": true])
        })
        let deadline = Date().addingTimeInterval(2)
        while release == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let latch = try XCTUnwrap(release)
        XCTAssertTrue(state.archiveInFlight(room))
        // Ordinary fallback is also blocked; there is a real owner client.
        state.draftMessage = "private-fenced-room-message"
        state.sendDraft()
        state.draftMessage = adopt
        state.submitComposer()
        XCTAssertFalse(state.hasCharacterDrafts)
        XCTAssertNil(state.workspaceHeader("archive-package").drafts[room])
        XCTAssertNil(state.sendingMessage)
        latch.resume()
        await request.value
        let remote = try await hub.call(name: "room_list", args: ["include_archived": true])
        let rooms = try XCTUnwrap(remote["rooms"] as? [[String: Any]])
        XCTAssertTrue(rooms.contains { $0["id"] as? Int == id &&
            $0["name"] as? String == room && $0["archived"] as? Bool == true })
        XCTAssertEqual(state.currentRoom, "pack-main")
        XCTAssertTrue(state.archiveFenced(room))
        XCTAssertFalse(state.archiveInFlight(room))
        print("PASS archive fence: real packaged room archived; late ordinary/role text neither stored nor posted")
    }

    /// Use the exact owner, packaged Hub and composer from the positive room
    /// post control. The independent Python witness permits only "share-proof".
    @MainActor
    private func exerciseCharacterChat(_ state: AppState, _ session: PackTrialLaunch.Session,
                                       _ photo: URL, _ media: ChatMediaConversation, _ wire: Wire,
                                       _ target: AgentRoomReplyTarget) async throws {
        let initial = wire.posts
        let prior = try media.store.all()
        func attach() async throws {
            state.addAttachments([photo])
            let end = Date().addingTimeInterval(10)
            while state.attachments.first?.uploading == true && Date() < end {
                try await Task.sleep(for: .milliseconds(10))
            }
            let selected = try XCTUnwrap(state.attachments.first)
            XCTAssertNotNil(selected.preparedBytes)
            XCTAssertNil(selected.uploadedID)
        }
        func say(_ text: String) {
            state.draftMessage = text
            state.submitComposer()
            XCTAssertNil(state.attachmentPostReview)
            XCTAssertNil(state.sendingMessage)
        }
        func adoptSource() async throws {
            try await attach()
            say(adopt)
            XCTAssertNotNil(media.currentCharacter)
            XCTAssertNil(media.currentEdit)
            XCTAssertTrue(state.attachments.isEmpty && state.draftMessage.isEmpty)
        }
        say(edit)
        XCTAssertEqual(state.draftMessage, edit)
        XCTAssertNil(media.currentEdit)
        state.draftMessage = "share-proof"
        try await adoptSource()
        XCTAssertTrue(state.characterModeActive)
        for text in ["请把蓝西装换个颜色", "不喜欢这个，换一下", "明天见", "@小林 明天见",
                     "只把服装改一下", "只把发型换一下", "换一下", "再改改",
                     "只换服装", "只把发型改成长发", "只把服装改成红色或蓝色", "只参考风格"] {
            say(text)
            XCTAssertNil(media.currentEdit)
            XCTAssertEqual(state.draftMessage, text)
            XCTAssertEqual(state.roomDrafts[target.room], "share-proof")
            XCTAssertEqual(state.workspaceHeader("local").drafts[target.room], "share-proof")
            XCTAssertTrue(state.attachmentNoticeByRoom[target.room]?.contains(CharacterChat.draftNote) == true)
        }
        state.replyByRoom[target.room] = ReplySnapshot(author: "owner", text: "share-proof")
        say("这句也别发")
        XCTAssertEqual(state.draftMessage, "这句也别发")
        state.replyByRoom[target.room] = nil
        state.showInlineTask = true
        say("不喜欢这个，换一下")
        XCTAssertFalse(state.inlineTaskSending)
        XCTAssertFalse(state.inlineTaskError.isEmpty)
        state.showInlineTask = false
        let retry = FailedChatMessage(id: UUID(), room: target.room, body: "prior", wireBody: "prior",
                                      reply: nil, attachments: [])
        state.failedMessagesByRoom[target.room] = [retry]
        state.retryFailedMessage(retry)
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.failedMessageNotices[retry.id], CharacterChat.modeNotice)
        state.failedMessagesByRoom[target.room] = []
        say(edit)
        let dismissed = try XCTUnwrap(media.currentEdit?.card)
        media.discard(dismissed, room: target.roomID)
        await media.confirm(dismissed, room: target.roomID, key: key)
        say(edit)
        let forgotten = try XCTUnwrap(media.currentEdit?.card)
        state.connected = false
        say("忘记角色参考")
        XCTAssertNil(media.character.adopted)
        state.connected = true
        XCTAssertNil(media.currentCharacter)
        XCTAssertFalse(state.characterModeActive)
        XCTAssertEqual(state.draftMessage, "share-proof")
        XCTAssertFalse(state.prepareMediaIfRequested(text: "明天见", selected: []))
        await media.confirm(forgotten, room: target.roomID, key: key)
        try await adoptSource()
        say("不喜欢这个，换一下")
        state.connected = false
        media.forgetCharacter() // same reference invalidation as installHubClients
        state.connected = true
        XCTAssertNil(media.currentCharacter)
        XCTAssertTrue(state.characterModeActive)
        state.submitComposer()
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.draftMessage, "不喜欢这个，换一下")
        XCTAssertEqual(state.roomDrafts[target.room], "share-proof")
        try await adoptSource()
        say(edit)
        let replaced = try XCTUnwrap(media.currentEdit?.card)
        try await adoptSource()
        await media.confirm(replaced, room: target.roomID, key: key)
        say(edit)
        let acrossRoom = try XCTUnwrap(media.currentEdit?.card)
        state.currentRoom = "other-room"
        say(edit)
        XCTAssertEqual(state.draftMessage, edit)
        state.currentRoom = target.room
        XCTAssertNil(media.currentCharacter)
        await media.confirm(acrossRoom, room: target.roomID, key: key)
        XCTAssertTrue(state.characterModeActive)
        say("不喜欢这个，换一下")
        state.currentRoom = "other-room"
        XCTAssertFalse(state.characterModeActive)
        state.currentRoom = target.room
        XCTAssertTrue(state.characterModeActive)
        XCTAssertEqual(state.draftMessage, "不喜欢这个，换一下")
        state.submitComposer()
        XCTAssertNil(state.sendingMessage)
        XCTAssertEqual(state.draftMessage, "不喜欢这个，换一下")
        try await adoptSource()
        say(edit)
        let draft = try XCTUnwrap(media.currentEdit)
        let reopened = ChatMediaConversation(session: session, owner: state, wire: wire)
        XCTAssertNil(reopened.character.draft)
        XCTAssertNil(reopened.character.adopted)
        await reopened.confirm(draft.card, room: target.roomID, key: key)
        await media.confirm(draft.card, room: target.roomID + 1, key: key)
        XCTAssertEqual(try media.store.all(), prior)
        XCTAssertEqual(wire.posts, initial)
        XCTAssertEqual(draft.jpeg, media.currentCharacter?.jpeg)
        XCTAssertTrue(draft.change.contains("白衬衫 → 蓝西装"))
        XCTAssertTrue(draft.kept.contains("黑短发（锁定）") && draft.kept.contains("银耳环"))

        // Same action as the chat approval button. Neither approval nor the
        // role adoption itself is a room publication.
        media.run(draft.card, room: target.roomID, key: key)
        media.run(draft.card, room: target.roomID, key: key)
        let end = Date().addingTimeInterval(10)
        while media.watching(draft.card.id) && Date() < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(wire.posts, initial + 1)
        XCTAssertEqual(wire.reference, draft.jpeg)
        XCTAssertEqual(wire.prompt, draft.card.plan.prompt)
        XCTAssertTrue(wire.prompt.contains("蓝西装") && wire.prompt.contains("黑短发"))
        XCTAssertFalse(wire.prompt.contains("白衬衫"))
        XCTAssertEqual(media.cards.first(where: { $0.id == draft.card.id })?.status, .completed)
        await media.confirm(draft.card, room: target.roomID, key: key)
        // A separate, clearly specified media request still needs one
        // ordinary approval and never inherits the adopted image.
        say("生成一张图片，蓝色海边")
        let independent = try XCTUnwrap(media.cards.first(where: { $0.status == .review }))
        XCTAssertNil(independent.reference)
        XCTAssertEqual(wire.posts, initial + 1)
        media.discard(independent, room: target.roomID)
        try await attach()
        say(style)
        let pure = try XCTUnwrap(media.currentEdit)
        XCTAssertNil(pure.jpeg)
        XCTAssertNil(pure.card.reference)
        XCTAssertNil(media.currentCharacter)
        XCTAssertEqual(wire.posts, initial + 1)
        await media.confirm(pure.card, room: target.roomID, key: key)
        XCTAssertEqual(wire.posts, initial + 2)
        XCTAssertEqual(Array(wire.imageInputs.suffix(2)), [true, false])
        XCTAssertNil(wire.reference)
        XCTAssertEqual(wire.prompt, "生成一张图片，仅按文字风格创作新角色：暖色电影感。")
        XCTAssertEqual(media.cards.first(where: { $0.id == pure.card.id })?.status, .completed)
        XCTAssertTrue(state.characterModeActive)
        say("换颜色")
        XCTAssertEqual(state.draftMessage, "换颜色")
        say(edit)
        XCTAssertNil(media.currentEdit)
        XCTAssertEqual(state.draftMessage, edit)
        XCTAssertEqual(wire.posts, initial + 2)
        say("忘记角色参考")
        XCTAssertEqual(state.draftMessage, "share-proof")
        XCTAssertFalse(state.hasCharacterDrafts)
        XCTAssertTrue(state.failedMessagesByRoom[target.room, default: []].isEmpty)
        print("PASS character chat: owner composer, local adoption, stale approvals blocked, one edit image, text-only style 0 images")
        print("PASS role draft gate: unknown text/replies/retry/task held through reference loss, room return and style; offline forget restores original draft")
    }

    func testComposerPlansDoNotTreatOrdinaryMessagesAsApprovals() throws {
        let image = try XCTUnwrap(MediaPlan.parse("用这张参考图生成一版", references: 1))
        XCTAssertEqual(image.kind, .image)
        XCTAssertEqual(image.holdFen, 12)
        let movie = try XCTUnwrap(MediaPlan.parse("把这张图做成 5 秒视频", references: 1))
        XCTAssertEqual(movie.kind, .video)
        XCTAssertEqual(movie.seconds, 5)
        XCTAssertEqual(movie.estimateFen, 497)
        for text in ["帮我把这张照片转成5秒视频，不要生成字幕", "让这张图动起来", "用这张图做成视频？",
                     "根据@参考图生成5秒视频", "把这张图做成5秒视频，不要配音"] {
            XCTAssertEqual(try MediaPlan.parse(text, references: 1)?.kind, .video)
        }
        for text in ["用这张图生成一版", "生成一张视频封面图", "按下面的提示词生成一张图片：晴天",
                     "生成一张图片，两个人在雨中散步", "重新生成一张图", "生成一张图片，提示词：天空"] {
            XCTAssertEqual(try MediaPlan.parse(text, references: 1)?.kind, .image)
        }
        for text in ["生成十秒视频", "生成 3–4 秒视频", "生成三条视频", "生成 1：1 的视频", "生成视频 --dur 5",
                     "生成5.5秒视频", "麻烦生成两个视频", "这次要重新生成一版"] {
            XCTAssertThrowsError(try MediaPlan.parse(text, references: 1), text)
        }
        for text in ["怎么生成视频？", "帮我写生成图片的提示词", "不要生成图片", "明天见", "@张三 生成图片"] {
            XCTAssertNil(try MediaPlan.parse(text, references: 1))
        }
        XCTAssertThrowsError(try MediaPlan.parse("把这张图做成 5 秒视频", references: 0))
        XCTAssertThrowsError(try MediaPlan.parse("用这张参考图生成一版", references: 2))
        for n in 0...1 {
            XCTAssertThrowsError(try MediaPlan.parse("生成一张雨夜海报，不要做成视频", references: n))
            XCTAssertThrowsError(try MediaPlan.parse("请画一张雨夜插画，不用生成视频。", references: n))
            XCTAssertEqual(try MediaPlan.parse("生成一段5秒的雨夜视频，不要配音", references: n)?.kind, .video)
            XCTAssertEqual(try MediaPlan.parse("生成一张雨夜海报，不要生成字幕", references: n)?.kind, .image)
        }
        XCTAssertThrowsError(try MediaPlan.parse("生成30秒视频", references: 0))
        XCTAssertFalse(ArkMedia.permitsDownload(URL(string: "https://example.invalid/out.mp4")!))
        XCTAssertFalse(ArkMedia.permitsDownload(URL(string: "https://ark-acg-cn-beijing.tos-cn-beijing.volces.com@invalid.test/file")!))
    }
}
