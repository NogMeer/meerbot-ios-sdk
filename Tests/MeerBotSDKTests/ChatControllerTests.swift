// Поведение экрана: что видит пользователь при нормальном ответе, при обрыве связи
// и при повторной отправке.

import XCTest
@testable import MeerBotSDK

@MainActor
final class ChatControllerTests: XCTestCase {

    private let registerPath = "/api/v1/mobile/register"
    private let streamPath = "/api/v1/mobile/chat/stream"
    private let messagesPath = "/api/v1/mobile/messages"

    /// Свой домен настроек: смена identity пишет флаг выхода на диск, и `.standard` пронёс
    /// бы его в соседние тесты и следующий прогон.
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUpWithError() throws {
        try super.setUpWithError()
        StubURLProtocol.reset()
        suiteName = "MeerBotSDKTests.ChatController.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeClient() -> APIClient {
        APIClient(
            config: MeerBotConfiguration(
                apiKey: "pk_live_test",
                baseURL: URL(string: "https://meerbot.test")!
            ),
            visitorUuid: "11111111-2222-4333-8444-555555555555",
            installationId: "99999999-8888-4777-8666-555555555555",
            sessionConfiguration: .stubbed(),
            flagStore: IdentityFlagStore(defaults: defaults)
        )
    }

    private func makeController() -> ChatController {
        let controller = ChatController(client: makeClient())
        addTeardownBlock { @MainActor [weak controller] in controller?.stop() }
        return controller
    }

    private func stubRegister() {
        StubURLProtocol.enqueue(
            path: registerPath,
            .json([
                "deviceId": "42",
                "jwt": "jwt-1",
                "expiresIn": 900,
                "attestationRequired": false,
                "identity": ["status": "not_provided"],
            ])
        )
    }

    private func stubHistory(_ messages: [[String: Any]] = [], mode: String = "ai") {
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": messages, "hasMore": false, "mode": mode])
        )
    }

    /// Ждём выполнения условия, не завязываясь на конкретные тайминги планировщика.
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("не дождались: \(description)")
    }

    func testQuoteIsAvailableForEitherSideOnlyAfterDelivery() {
        let mine = ChatMessage(serverId: 3, role: "user", content: "Файл")
        let reply = ChatMessage(serverId: 5, role: "assistant", author: "manager", content: "Получен")
        XCTAssertEqual(mine.quote, MessageQuote(id: 3, authorKind: "user", text: "Файл"))
        XCTAssertEqual(reply.quote, MessageQuote(id: 5, authorKind: "manager", text: "Получен"))
        XCTAssertNil(ChatMessage(role: "user", content: "Локальное").quote)
        XCTAssertNil(ChatMessage(serverId: 1, role: "assistant", content: "…", streaming: true).quote)
        XCTAssertNil(ChatMessage(serverId: 2, role: "user", content: "Сбой", failed: true).quote)
    }

    func testReactionHistoryQueriesOnlyRequestedIdsEvenWithoutNewRows() async throws {
        let client = makeClient()
        stubRegister()
        StubURLProtocol.enqueue(path: messagesPath, .json([
            "messages": [], "hasMore": false, "mode": "ai",
            "reactions": [
                ["messageId": 8, "reaction": NSNull(), "managerReaction": "👍"],
                ["messageId": 9, "managerReaction": "🙏"],
                ["messageId": 11, "reaction": "❤️"],
            ] as [[String: Any]],
        ]))
        let page = try await client.history(since: 10, reactionIds: [8, 9, 8, -1, Int.max])
        let request = try XCTUnwrap(StubURLProtocol.requests(path: messagesPath).first)
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "reactionIds" }?.value, "8,9")
        XCTAssertEqual(query?.first { $0.name == "since" }?.value, "10")
        XCTAssertTrue(page.messages.isEmpty)
        XCTAssertEqual(page.reactions.map(\.messageId), [8, 9])
        XCTAssertTrue(page.reactions[0].hasReaction)
        XCTAssertNil(page.reactions[0].reaction)
        XCTAssertFalse(page.reactions[1].hasReaction)
        XCTAssertEqual(page.reactions.map(\.managerReaction), ["👍", "🙏"])
    }

    func testRotatingReactionWindowCoversOldRowsAsNewerOnesArrive() {
        let store = ChatStore()
        store.replaceAll((1...90).map { ChatMessage(serverId: $0, role: "user", content: "m\($0)") })
        var requested = Set<Int>()
        for last in 90...92 {
            if last > 90 {
                _ = store.mergeServerMessages([ChatMessage(serverId: last, role: "assistant", content: "Ответ")])
            }
            let ids = store.nextReactionIds()
            XCTAssertEqual(ids.first, last)
            XCTAssertLessThanOrEqual(ids.count, 50)
            XCTAssertEqual(Set(ids).count, ids.count)
            requested.formUnion(ids)
        }
        XCTAssertEqual(requested, Set(1...92))
    }

    func testReactionRaceDoesNotRevertNewerFieldOrEraseTheOtherSide() throws {
        let store = ChatStore()
        store.replaceAll([ChatMessage(serverId: 8, role: "user", content: "Вопрос", reaction: "😮")])
        let oldRead = store.nextReactionSequence()
        store.applyReaction(messageId: 8, emoji: "❤️")
        let stale = try XCTUnwrap(MessageReactions.parse(["messageId": 8, "reaction": "🙏", "managerReaction": "👍"]))
        store.applyReactions(stale, sequence: oldRead)
        XCTAssertEqual(store.messages.first?.reaction, "❤️")
        XCTAssertEqual(store.messages.first?.managerReaction, "👍")
        let event = SSEEvent(name: "reaction", data: #"{"messageId":8,"managerReaction":null}"#)
        let removed = try XCTUnwrap(ChatStreamEvent.reaction(from: event))
        store.applyReactions(removed, sequence: store.nextReactionSequence())
        store.applyReactions(stale, sequence: oldRead)
        XCTAssertNil(store.messages.first?.managerReaction)
        XCTAssertEqual(store.messages.first?.reaction, "❤️")
        XCTAssertNil(ChatStreamEvent.reaction(from: SSEEvent(name: "reaction", data: #"{"messageId":true,"reaction":"👍"}"#)))
        XCTAssertNil(MessageReactions.parse(["messageId": 8, "reaction": "unknown"]))
    }

    func testManagerStreamDeliversQuoteAndBothReactions() throws {
        let event = SSEEvent(name: "manager_message", data:
            #"{"messageId":9,"text":"Ответ","replyTo":{"id":8,"authorKind":"user","text":"Вопрос"},"reaction":"🙏","managerReaction":"👍"}"#)
        guard case let .managerMessage(message) = ChatStreamEvent.from(event) else {
            return XCTFail("Нет ответа оператора")
        }
        XCTAssertEqual(message.replyTo, MessageQuote(id: 8, authorKind: "user", text: "Вопрос"))
        XCTAssertEqual(message.reaction, "🙏")
        XCTAssertEqual(message.managerReaction, "👍")
    }

    func testRoutingHistoryCannotBecomeABroadcastOrReactionTarget() async throws {
        stubRegister()
        let joined: [String: Any] = [
            "id": 7, "role": "system", "authorKind": "system", "content": "Менеджер подключен",
            "routingEvent": "manager_joined", "createdAt": "2026-01-01T00:00:00.500+07:00",
            "reaction": "🙏", "managerReaction": "👍",
            "replyTo": ["id": 1, "text": "Текст", "authorKind": "user"],
        ]
        var resumed = joined
        resumed["id"] = 8
        resumed["routingEvent"] = "ai_resumed"
        resumed["content"] = "Чат передан ИИ"
        resumed["createdAt"] = "2026-01-01T00:01:00+07:00"
        stubHistory([joined, resumed])
        let controller = makeController()
        controller.start()
        try await waitUntil("загрузки событий") { controller.isReady }
        let messages = controller.store.messages
        XCTAssertEqual(messages.map(\.routingEvent), [.managerJoined, .aiResumed])
        XCTAssertEqual(messages.first?.timestamp.timeIntervalSince1970, 1_767_200_400.5)
        XCTAssertTrue(controller.store.nextReactionIds().isEmpty)
        for row in messages {
            XCTAssertFalse(row.isBroadcast)
            XCTAssertNil(row.quote)
            XCTAssertNil(row.reaction)
            XCTAssertNil(row.managerReaction)
            XCTAssertNil(row.replyTo)
        }
        XCTAssertFalse(controller.send("Ответ", replyTo: MessageQuote(id: 7, authorKind: "system", text: "Менеджер подключен")))
        do {
            try await controller.setReaction(messageId: 7, emoji: "👍")
            XCTFail("У системной строки не должно быть реакций")
        } catch MeerBotError.cancelled {}
        XCTAssertTrue(StubURLProtocol.requests(path: "/api/v1/mobile/messages/7/reaction").isEmpty)
        XCTAssertTrue(StubURLProtocol.requests(path: streamPath).isEmpty)
    }

    func testRoutingSSEIsDeduplicatedWithoutSkippingHistoryOrRestoringAnOlderMode() throws {
        let raw = #"{"id":9,"role":"system","authorKind":"system","routingEvent":"manager_joined","content":"Менеджер подключен","createdAt":"2026-01-01T00:00:00Z"}"#
        let event = try XCTUnwrap(ChatStreamEvent.routing(from: SSEEvent(name: "routing_event", data: raw)))
        XCTAssertEqual(event.routingEvent, .managerJoined)
        XCTAssertNil(ChatStreamEvent.routing(from: SSEEvent(name: "routing_event", data:
            raw.replacingOccurrences(of: "manager_joined", with: "pending_escalation"))))
        XCTAssertNil(ChatStreamEvent.routing(from: SSEEvent(name: "routing_event", data:
            raw.replacingOccurrences(of: "system", with: "user"))))
        let store = ChatStore()
        let staleRead = store.nextReactionSequence()
        let joined = ChatMessage(serverId: event.id, role: event.role, author: event.authorKind,
                                 content: event.content, routingEvent: event.routingEvent)
        store.appendRoutingEvent(joined)
        store.appendRoutingEvent(joined)
        store.setMode(.ai, fromHistory: staleRead)
        XCTAssertEqual(store.mode, .human)
        XCTAssertEqual(store.lastServerMessageId, 0)
        XCTAssertEqual(store.messages.count, 1)
        let prior = ChatMessage(serverId: 8, role: "user", content: "Вопрос")
        _ = store.mergeServerMessages([prior, joined])
        XCTAssertEqual(store.messages.map(\.serverId), [8, 9])
        XCTAssertEqual(store.lastServerMessageId, 9)
        let resumed = ChatMessage(serverId: 10, role: "system", author: "system",
                                  content: "Чат передан ИИ", routingEvent: .aiResumed)
        store.appendRoutingEvent(resumed)
        store.appendRoutingEvent(joined)
        XCTAssertEqual(store.mode, .ai)
        XCTAssertEqual(store.messages.count, 3)
        store.applyReaction(messageId: 9, emoji: "🙏")
        XCTAssertNil(store.messages.first { $0.serverId == 9 }?.reaction)
    }

    private var receiptPath: String { messagesPath + "/read" }

    private func unreadHistory(_ thread: Int) -> StubResponse {
        .json([
            "conversationId": thread, "unreadCount": 6, "firstUnreadMessageId": 1,
            "lastUnreadMessageId": 9, "mode": "human", "hasMore": false,
            "messages": [
                ["id": 7, "role": "user", "content": "Вопрос", "createdAt": now()],
                ["id": 8, "role": "assistant", "content": "Прочитано", "createdAt": now(),
                 "visitorFirstReadAt": "2026-01-01T00:00:00Z", "isUnread": false],
                ["id": 9, "role": "assistant", "authorKind": "manager", "content": "Ответ",
                 "createdAt": now(), "isUnread": true],
            ] as [[String: Any]],
        ])
    }

    private func acceptedRead(_ thread: Int, id: Int = 9) -> StubResponse {
        .json([
            "conversationId": thread, "unreadCount": 5, "firstUnreadMessageId": 1, "lastUnreadMessageId": 6,
            "receipts": [["messageId": id, "firstReadAt": "2026-01-01T00:00:01.100Z"]],
        ])
    }

    func testBroadcastReceiptsRequireExplicitFlagAndVisibleMessage() async throws {
        let thread = 8108
        stubRegister()
        let rows: [[String: Any]] = [
            ["id": 4, "role": "system", "authorKind": "system", "content": "Сервис"],
            ["id": 5, "role": "system", "authorKind": "system", "content": "Сервис", "isBroadcast": 1],
            ["id": 6, "role": "system", "authorKind": "system", "content": "Смена", "isBroadcast": true,
             "routingEvent": "manager_joined", "createdAt": now()],
            ["id": 7, "role": "system", "authorKind": "manager", "content": "Сервис", "isBroadcast": true],
            ["id": 8, "role": "user", "content": "Вопрос", "isBroadcast": true],
            ["id": 9, "role": "system", "authorKind": "system", "content": "Рассылка", "isBroadcast": true, "isUnread": true],
        ]
        StubURLProtocol.enqueue(path: messagesPath, .json([
            "conversationId": thread, "unreadCount": 6, "firstUnreadMessageId": 1,
            "lastUnreadMessageId": 9, "mode": "human", "hasMore": false, "messages": rows,
        ]))
        StubURLProtocol.enqueue(path: receiptPath, acceptedRead(thread))
        let controller = makeController()
        controller.start()
        defer { controller.stop() }
        try await waitUntil("загрузки рассылки") { controller.isReady }
        XCTAssertEqual(controller.unread?.unreadCount, 6)
        XCTAssertEqual(controller.store.messages.filter(\.canMarkRead).compactMap(\.serverId), [9])
        XCTAssertTrue(StubURLProtocol.requests(path: receiptPath).isEmpty)
        for id in 4...9 { controller.markRead(messageId: id) }
        try await waitUntil("квитанции рассылки") { controller.unread?.unreadCount == 5 }
        let posts = StubURLProtocol.requests(path: receiptPath)
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.body?["messageIds"] as? [Int], [9])
        XCTAssertNotNil(controller.store.messages.last?.visitorFirstReadAt)
        XCTAssertFalse(controller.store.messages.last?.canMarkRead ?? true)
    }

    func testStreamBroadcastRequiresSystemAuthorAndNoRouting() throws {
        for (marker, expected) in [("true", true), ("false", false), ("1", false)] {
            let json = "{\"role\":\"system\",\"author\":\"system\",\"text\":\"a\",\"isBroadcast\":\(marker)}"
            guard case .managerMessage(let message) = ChatStreamEvent.from(SSEEvent(name: "manager_message", data: json))
            else { return XCTFail("Ожидалась строка рассылки") }
            XCTAssertEqual(message.receiptBroadcast, expected)
        }
        XCTAssertFalse(APIClient.outboundFlag(["isBroadcast": true, "routingEvent": "ai_resumed"]))
    }

    func testHalfVisibilityForNormalAndLongMessages() {
        let viewport = CGSize(width: 200, height: 500)
        XCTAssertTrue(ReceiptVisibility.halfVisible(CGRect(x: 0, y: 450, width: 200, height: 100), in: viewport))
        XCTAssertFalse(ReceiptVisibility.halfVisible(CGRect(x: 0, y: 451, width: 200, height: 100), in: viewport))
        XCTAssertTrue(ReceiptVisibility.halfVisible(CGRect(x: 0, y: 250, width: 200, height: 900), in: viewport))
        XCTAssertFalse(ReceiptVisibility.halfVisible(CGRect(x: 0, y: 251, width: 200, height: 900), in: viewport))
        XCTAssertFalse(ReceiptVisibility.halfVisible(.zero, in: viewport))
    }

    func testOnlyDeliveredIncomingRepliesCanBeRead() {
        XCTAssertTrue(ChatMessage(serverId: 3, role: "assistant", content: "Ответ").canMarkRead)
        XCTAssertFalse(ChatMessage(role: "assistant", content: "Локальное").canMarkRead)
        XCTAssertFalse(ChatMessage(serverId: 2, role: "user", content: "Моё").canMarkRead)
        XCTAssertFalse(ChatMessage(serverId: 2, role: "system", author: "system", content: "Рассылка").canMarkRead)
        XCTAssertFalse(ChatMessage(serverId: 3, role: "assistant", content: "Поток", streaming: true).canMarkRead)
        XCTAssertFalse(ChatMessage(serverId: 4, role: "assistant", content: "Сбой", failed: true).canMarkRead)
        XCTAssertFalse(ChatMessage(serverId: 5, role: "assistant", content: "Ответ", visitorFirstReadAt: Date()).canMarkRead)
    }

    func testMarkReadRefusesDuplicateIdsWrongThreadAndUnexpectedReceipt() async throws {
        let client = makeClient()
        stubRegister()
        StubURLProtocol.enqueue(path: receiptPath, acceptedRead(12), acceptedRead(11, id: 8))
        for ids in [[], [0], [9, 9], Array(1...51), [9], [9]] {
            do {
                _ = try await client.markRead(conversationId: 11, messageIds: ids)
                XCTFail("Подтверждение должно принадлежать запрошенной строке и диалогу")
            } catch MeerBotError.invalidResponse {}
        }
        XCTAssertEqual(StubURLProtocol.requests(path: receiptPath).count, 2)
    }

    func testVisibleReadSurvivesStalePageAndDoesNotDoublePost() async throws {
        let thread = 8101
        let gate = StubGate()
        defer { gate.open() }
        var stale = unreadHistory(thread)
        stale.gate = gate
        stubRegister()
        StubURLProtocol.enqueue(path: messagesPath, unreadHistory(thread), unreadHistory(thread), stale)
        StubURLProtocol.enqueue(path: receiptPath, acceptedRead(thread))
        let controller = makeController()
        await controller.refreshUnread()
        XCTAssertEqual(controller.unread?.unreadCount, 6)
        XCTAssertTrue(controller.store.messages.isEmpty)
        controller.markRead(messageId: 9)
        controller.start()
        try await waitUntil("загрузки истории") { controller.isReady }
        XCTAssertEqual(controller.unread?.unreadCount, 6)
        XCTAssertTrue(StubURLProtocol.requests(path: receiptPath).isEmpty)
        let refresh = Task { await controller.refreshUnread() }
        try await waitUntil("запроса старой страницы") { StubURLProtocol.requests(path: self.messagesPath).count == 3 }
        for id in [7, 8, 9, 9, 10] { controller.markRead(messageId: id) }
        try await waitUntil("подтверждения") { controller.unread?.unreadCount == 5 }
        gate.open()
        await refresh.value
        XCTAssertEqual(controller.unread?.unreadCount, 5)
        XCTAssertFalse(try XCTUnwrap(controller.store.messages.last).canMarkRead)
        let requests = StubURLProtocol.requests(path: receiptPath)
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.body?["conversationId"] as? Int, thread)
        XCTAssertEqual(request.body?["messageIds"] as? [Int], [9])
        let history = try XCTUnwrap(StubURLProtocol.requests(path: messagesPath).first)
        XCTAssertTrue(history.url.query?.contains("receipts=2") == true)
        XCTAssertEqual(request.url.query, "receipts=2")
    }

    func testReadFailureKeepsBadgeAndRestoresQueuedIdsWhenReopening() async throws {
        let thread = 8102
        stubRegister()
        StubURLProtocol.enqueue(path: messagesPath, unreadHistory(thread))
        StubURLProtocol.enqueue(path: receiptPath, .json(["error": "unavailable"], status: 503), acceptedRead(thread))
        let first = makeController()
        first.start()
        try await waitUntil("старта") { first.isReady }
        first.markRead(messageId: 9)
        try await waitUntil("первой попытки") { StubURLProtocol.requests(path: self.receiptPath).count == 1 }
        first.stop()
        XCTAssertEqual(first.unread?.unreadCount, 6)
        XCTAssertTrue(try XCTUnwrap(first.store.messages.last).canMarkRead)
        let second = makeController()
        await second.refreshUnread()
        try await waitUntil("повтора после сверки") { second.unread?.unreadCount == 5 }
        XCTAssertEqual(StubURLProtocol.requests(path: receiptPath).map { $0.body?["messageIds"] as? [Int] }, [[9], [9]])
    }

    // MARK: Старт

    func testСтартРегистрируетУстройствоИПодтягиваетТред() async throws {
        stubRegister()
        stubHistory([
            ["id": 1, "role": "user", "content": "вчерашний вопрос", "createdAt": "2026-08-15T10:00:00.000Z"],
            ["id": 2, "role": "assistant", "content": "вчерашний ответ", "createdAt": "2026-08-15T10:00:01.000Z"],
        ])

        let controller = makeController()
        controller.start()

        try await waitUntil("готовности сессии") { controller.isReady }
        XCTAssertEqual(
            controller.store.messages.map(\.content),
            ["вчерашний вопрос", "вчерашний ответ"],
            "история треда — по устройству, id диалога для этого не нужен"
        )
        XCTAssertNil(controller.store.connectionError)
    }

    /// «Диалог у менеджера» — состояние ТРЕДА, а не свойство сообщений. Не примени мы режим
    /// при пустой ленте, экран предлагал бы писать боту, который в этом режиме молчит.
    private func row(_ id: Int) -> [String: Any] {
        ["id": id, "role": "assistant", "content": "m\(id)", "authorKind": "ai", "createdAt": "2026-08-15T10:00:00.000Z"]
    }

    /// Старт с хвостом [8, 9, 10] и `hasMore`. Ответ подгрузки ставится в очередь СРАЗУ: стенд
    /// повторяет последний ответ очереди, и добавленный позже встал бы за хвостом.
    private func startedWithTail(then next: StubResponse) async throws -> ChatController {
        stubRegister()
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": [row(8), row(9), row(10)], "hasMore": true, "mode": "ai"]),
            next
        )
        let controller = makeController()
        addTeardownBlock { @MainActor in controller.stop() }
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        return controller
    }

    private var olderQueries: [String] {
        StubURLProtocol.requests(path: messagesPath).map { $0.url.query ?? "" }.filter { $0.contains("before=") }
    }

    func testСтартГрузитТолькоПоследнююСтраницу() async throws {
        let controller = try await startedWithTail(then: .json(["messages": [], "hasMore": false, "mode": "ai"]))

        XCTAssertTrue(controller.store.hasOlder, "hasMore хвоста — «выше есть старее»")
        XCTAssertEqual(ChatController.initialHistoryLimit, 30)
        XCTAssertEqual(ChatController.olderPageLimit, 30)
        let query = StubURLProtocol.requests(path: messagesPath).first?.url.query ?? ""
        XCTAssertTrue(query.contains("limit=\(ChatController.initialHistoryLimit)"), query)
        XCTAssertFalse(query.contains("since=") || query.contains("before="), query)
    }

    func testПодгрузкаСтарыхСтавитСтраницуНадЛентойИНеДвигаетКурсор() async throws {
        let controller = try await startedWithTail(
            then: .json(["messages": [row(6), row(7)], "hasMore": false, "mode": "ai"])
        )

        controller.loadOlder()
        try await waitUntil("страницы старых") { controller.store.messages.count == 5 && !controller.store.loadingOlder }

        XCTAssertEqual(controller.store.messages.compactMap(\.serverId), [6, 7, 8, 9, 10])
        XCTAssertEqual(controller.store.lastServerMessageId, 10)
        XCTAssertFalse(controller.store.hasOlder)
        XCTAssertEqual(olderQueries.count, 1)
        XCTAssertTrue(olderQueries[0].contains("before=8"), olderQueries[0])
        XCTAssertTrue(olderQueries[0].contains("limit=\(ChatController.olderPageLimit)"), olderQueries[0])
    }

    /// Знак из хвоста применяется и к своим сообщениям старой страницы; страница без поля его не снимает.
    func testПодгрузкаСтарыхПолучаетФлагПрочтенияПоддержкой() async throws {
        stubRegister()
        func user(_ id: Int) -> [String: Any] {
            ["id": id, "role": "user", "content": "u\(id)", "createdAt": "2026-08-15T10:00:00.000Z"]
        }
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": [row(8), user(9), row(10)], "hasMore": true, "mode": "human",
                   "supportReadThroughId": 9]),
            .json(["messages": [user(6), row(7)], "hasMore": false, "mode": "human"])
        )
        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        XCTAssertEqual(controller.store.supportReadThroughId, 9)

        controller.loadOlder()
        try await waitUntil("страницы старых") { controller.store.messages.count == 5 && !controller.store.loadingOlder }

        let read = controller.store.messages.filter(\.readBySupport).compactMap(\.serverId)
        XCTAssertEqual(read, [6, 9])
        XCTAssertEqual(controller.store.supportReadThroughId, 9)
    }

    func testОшибкаПодгрузкиСтарыхВиднаЭкрануИНеТрогаетЛенту() async throws {
        let controller = try await startedWithTail(then: .json([:], status: 500))

        controller.loadOlder()
        try await waitUntil("ошибки подгрузки") { controller.store.olderFailed }

        XCTAssertFalse(controller.store.loadingOlder)
        XCTAssertTrue(controller.store.hasOlder)
        XCTAssertEqual(controller.store.messages.compactMap(\.serverId), [8, 9, 10])
    }

    func testБезСтарыхСообщенийПодгрузкаВСетьНеХодит() async throws {
        stubRegister()
        stubHistory([row(8)])
        let controller = makeController()
        addTeardownBlock { @MainActor in controller.stop() }
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }

        controller.loadOlder()

        XCTAssertFalse(controller.store.loadingOlder)
        XCTAssertTrue(olderQueries.isEmpty, "\(olderQueries)")
    }

    func testРежимТредаПрименяетсяДажеПриПустойЛенте() async throws {
        stubRegister()
        stubHistory([], mode: "human")

        let controller = makeController()
        controller.start()

        try await waitUntil("готовности сессии") { controller.isReady }
        XCTAssertEqual(controller.store.mode, .human)
    }

    func testОтказРегистрацииПоказываетсяПользователюИНеОставляетЭкранГотовым() async throws {
        StubURLProtocol.enqueue(
            path: registerPath,
            .json([
                "error": ["type": "authentication_error", "code": "identity_required", "message": "нужен вход"],
            ], status: 403)
        )

        let controller = makeController()
        controller.start()

        try await waitUntil("баннера ошибки") { controller.store.connectionError != nil }
        XCTAssertFalse(controller.isReady)
        XCTAssertEqual(controller.store.connectionError, "Приложение требует входа. Войдите и повторите.")
    }

    // MARK: Поток

    func testОтветСтримитсяВЛентуИЗавершается() async throws {
        stubRegister()
        StubURLProtocol.enqueue(
            path: streamPath,
            .sse(
                """
                event: meta
                data: {"conversationId":5,"mode":"ai"}

                data: {"choices":[{"delta":{"content":"Всё "}}]}

                data: {"choices":[{"delta":{"content":"работает"}}]}

                data: [DONE]


                """
            )
        )

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("завершения ответа") { !controller.store.sending }
        XCTAssertEqual(controller.store.messages.map(\.content), ["привет", "Всё работает"])
        XCTAssertEqual(controller.store.messages.last?.streaming, false)
        XCTAssertNil(controller.store.connectionError)
    }

    func testОбрывСетиПоказываетОшибкуИПредлагаетПовтор() async throws {
        stubRegister()
        var dropped = StubResponse.sse("data: {\"choices\":[{\"delta\":{\"content\":\"частичный\"}}]}\n\n")
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("появления баннера ошибки") { controller.store.connectionError != nil }
        XCTAssertFalse(controller.store.sending)
        XCTAssertEqual(controller.retryableText, "привет", "текст сохранён для повтора")
        XCTAssertEqual(
            controller.store.messages.first(where: { $0.role == "user" })?.failed,
            true,
            "сообщение помечено недоставленным"
        )
        XCTAssertTrue(
            controller.store.messages.contains { $0.content == "частичный" },
            "уже полученный кусок ответа не выбрасываем"
        )
    }

    func testПовторПослеОбрываДоводитОтветДоКонца() async throws {
        stubRegister()
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(
            path: streamPath,
            dropped,
            .sse("data: {\"choices\":[{\"delta\":{\"content\":\"Готово\"}}]}\n\ndata: [DONE]\n\n")
        )

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("первой ошибки") { controller.retryableText != nil }

        controller.retry()
        try await waitUntil("успешного повтора") {
            controller.store.messages.last?.content == "Готово" && !controller.store.sending
        }
        XCTAssertEqual(controller.store.messages.filter { $0.role == "user" }.count, 1, "дубль не создаётся")
        XCTAssertEqual(controller.store.messages.first?.failed, false, "пометка снята")
    }

    /// Если соединение оборвалось, но сервер успел дописать ответ — состояние берём с сервера.
    func testПослеОбрываЛентаПодтягиваетсяСервернойИсторией() async throws {
        stubRegister()
        var dropped = StubResponse.sse("event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n")
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)
        // Эхо записано в момент отправки: строка из прошлого эхом быть не может (см. тест про
        // вчерашний текст ниже).
        stubHistory([
            ["id": 1, "role": "user", "content": "привет", "createdAt": now()],
            ["id": 2, "role": "assistant", "content": "Ответ дописан", "createdAt": now()],
        ])

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("догона истории") {
            controller.store.messages.last?.content == "Ответ дописан"
        }
        XCTAssertNil(controller.retryableText, "повторять нечего — ответ уже есть")
    }

    func testЗакрытыйДиалогНеПринимаетСообщения() async throws {
        stubRegister()
        let controller = makeController()
        controller.store.setMode(.closed)
        controller.send("привет")

        XCTAssertTrue(controller.store.messages.isEmpty)
        XCTAssertTrue(StubURLProtocol.requests(path: streamPath).isEmpty)
    }

    func testПушПодтягиваетСвежуюЛенту() async throws {
        stubRegister()
        stubHistory([
            ["id": 7, "role": "assistant", "content": "Менеджер ответил", "createdAt": "2026-08-15T10:00:00.000Z"],
        ], mode: "human")

        let controller = makeController()
        controller.openConversation(id: 55)

        try await waitUntil("загрузки ленты после пуша") {
            controller.store.messages.last?.content == "Менеджер ответил"
        }
    }

    /// Тот же пуш, но проверяем ПОДПИСЬ: ответ менеджера, прочитанный из истории, обязан
    /// остаться ответом менеджера. Экран рисует автора по этому полю, и до 2026-08-23
    /// пользователь после возврата в приложение видел живого оператора как бота.
    func testОтветМенеджераИзИсторииНеВыглядитОтветомБота() async throws {
        stubRegister()
        stubHistory([
            ["id": 7, "role": "assistant", "content": "Я бот", "authorKind": "ai"],
            [
                "id": 8,
                "role": "assistant",
                "content": "Разберусь с подпиской",
                "authorKind": "manager",
                "authorName": "Роман",
            ],
        ], mode: "human")

        let controller = makeController()
        controller.openConversation(id: 55)

        try await waitUntil("загрузки ленты") { controller.store.messages.count == 2 }
        XCTAssertEqual(controller.store.messages.map(\.author), ["ai", "manager"])
        XCTAssertEqual(controller.store.messages.last?.authorName, "Роман")
    }

    /// `refresh()` перечитывает ТЕКУЩИЙ тред — в отличие от `openConversation(id:)`,
    /// которому нужен id из пуша. Пуш канала приходить без id имеет право: тред у мобильного
    /// пользователя один, и бэкенд интегратора адресует его своим `external_user_id`.
    func testRefreshПодтягиваетЛентуБезIdДиалога() async throws {
        stubRegister()
        stubHistory()

        // Оба ответа кладутся ЗАРАНЕЕ: очередь стаба отдаёт их по порядку, а последний
        // повторяет. Досыпать второй ответ после старта нельзя — стартовый (пустой) остался
        // бы первым в очереди и достался бы как раз `refresh()`.
        stubHistory([
            ["id": 12, "role": "assistant", "content": "Менеджер ответил", "authorKind": "manager"],
        ], mode: "human")

        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        XCTAssertTrue(controller.store.messages.isEmpty, "на старте лента ещё пуста")

        controller.refresh()

        try await waitUntil("обновления ленты") {
            controller.store.messages.last?.author == "manager"
        }
        XCTAssertNil(controller.conversationId, "refresh не выдумывает id диалога")
    }

    // MARK: - conversationId наружу

    // Приложение хоста получает пуш «менеджер ответил» СВОИМ бэкендом (платформа шлёт вебхук,
    // а не пуш) и должно уметь подавить баннер, когда этот же диалог открыт на экране.
    // Сравнивать было не с чем: id жил внутри APIClient и на контроллер не выходил.

    func testДоПервогоСообщенияДиалогаНетИИдентификаторПуст() async throws {
        stubRegister()
        stubHistory()

        let controller = makeController()
        controller.start()

        try await waitUntil("готовности сессии") { controller.isReady }
        XCTAssertNil(
            controller.conversationId,
            "регистрация про диалог ничего не сообщает — id приходит из meta или из пуша"
        )
    }

    func testНовыйДиалогПоднимаетсяИзСобытияMeta() async throws {
        stubRegister()
        StubURLProtocol.enqueue(
            path: streamPath,
            .sse(
                """
                event: meta
                data: {"conversationId":5,"mode":"ai"}

                data: [DONE]


                """
            )
        )

        let controller = makeController()
        XCTAssertNil(controller.conversationId)
        controller.send("привет")

        try await waitUntil("завершения ответа") { !controller.store.sending }
        XCTAssertEqual(controller.conversationId, 5)
    }

    func testОткрытиеДиалогаИзПушаОбновляетИдентификатор() async throws {
        stubRegister()
        stubHistory()

        let controller = makeController()
        controller.openConversation(id: 42)

        try await waitUntil("применения диалога") { controller.conversationId == 42 }
    }

    // MARK: - Смена identity

    // До 0.2.9 выход не трогал ленту: `loadHistory` пропускает пустую страницу, и следующий
    // человек на телефоне видел переписку прежнего до перезапуска приложения.

    private let previousUserThread: [[String: Any]] = [
        ["id": 1, "role": "user", "content": "мой номер договора 123", "createdAt": "2026-09-01T10:00:00.000Z"],
        ["id": 2, "role": "assistant", "content": "Нашёл договор", "createdAt": "2026-09-01T10:00:01.000Z"],
    ]

    func testСменаIdentityОчищаетЛентуИОткрытыйЭкранПереподключаетсяСВыходом() async throws {
        stubRegister()
        stubHistory(previousUserThread) // старт
        // Пуш прежнему пользователю: ответ долетает уже ПОСЛЕ сброса — ровно тот случай,
        // когда отмена не помогает, а переписка прежнего человека легла бы в новую ленту.
        var latePushPage = StubResponse.json(["messages": previousUserThread, "hasMore": false, "mode": "ai"])
        latePushPage.chunkDelay = 0.3
        StubURLProtocol.enqueue(path: messagesPath, latePushPage)
        stubHistory() // новый тред после выхода

        let client = makeClient()
        let controller = ChatController(client: client)
        controller.store.setGreeting("Здравствуйте! Мы на связи.")
        controller.start()
        try await waitUntil("ленты прежнего пользователя") {
            controller.isReady && controller.store.messages.count == 2
        }
        controller.openConversation(id: 55)
        try await waitUntil("запроса истории по пушу") {
            controller.conversationId == 55 && StubURLProtocol.requests(path: self.messagesPath).count == 2
        }

        await client.logout()
        controller.resetForIdentityChange()

        XCTAssertTrue(controller.store.messages.isEmpty, "лента прежнего пользователя стёрта сразу")
        XCTAssertFalse(controller.isReady)
        XCTAssertNil(controller.conversationId)
        XCTAssertEqual(controller.store.greeting, "Здравствуйте! Мы на связи.", "приветствие задаёт хост")

        try await waitUntil("переподключения") { controller.isReady }
        // Запоздалый ответ по пушу ждём по счётчику стенда, а не паузой.
        try await waitUntil("ответов на все запросы истории") {
            StubURLProtocol.completed(path: self.messagesPath)
                == StubURLProtocol.requests(path: self.messagesPath).count
        }
        // Тело отдано транспорту, но до ленты его ещё несут актор клиента и главный актор —
        // хука «ответ отброшен» у контроллера нет, поэтому переходы покрываются паузой.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(controller.store.messages.isEmpty, "пустой новый тред не возвращает старую ленту")
        let registers = StubURLProtocol.requests(path: registerPath)
        XCTAssertEqual(registers.count, 2, "открытый экран перерегистрировался")
        XCTAssertEqual(registers.last?.body?["logout"] as? Bool, true)
    }

    func testСменаIdentityНаЗакрытомЭкранеНеХодитВСеть() async throws {
        stubRegister()
        stubHistory(previousUserThread)

        let controller = makeController()
        controller.start()
        try await waitUntil("ленты прежнего пользователя") {
            controller.isReady && controller.store.messages.count == 2
        }
        controller.stop()
        let requestsBefore = StubURLProtocol.requests.count

        controller.resetForIdentityChange()
        // Ворот нет: проверяется отсутствие запросов. Окно с запасом на планировщик.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(controller.store.messages.isEmpty)
        XCTAssertFalse(controller.isReady)
        XCTAssertEqual(StubURLProtocol.requests.count, requestsBefore, "сессия поднимется при следующем показе")
    }

    /// По `sub` решается, сменился ли человек: токены живут минуты, и сравнение строк чистило
    /// бы ленту на каждом свежем токене того же пользователя.
    func testСубъектIdentityТокенаЧитаетсяИзPayload() {
        func jwt(_ payload: String) -> String {
            let encoded = Data(payload.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJIUzI1NiJ9.\(encoded).signature"
        }

        XCTAssertEqual(MeerBot.identitySubject(of: jwt(#"{"sub":"user-42","iat":1}"#)), "user-42")
        XCTAssertNil(MeerBot.identitySubject(of: jwt(#"{"iat":1}"#)), "без sub — сравнение по токену")
        XCTAssertNil(MeerBot.identitySubject(of: "not-a-jwt"))
        // Сервер обрезает `sub` (`identity-token.ts`): для него это один человек.
        XCTAssertEqual(MeerBot.identitySubject(of: jwt(#"{"sub":"  user-42 \n","iat":1}"#)), "user-42")
        XCTAssertNil(MeerBot.identitySubject(of: jwt(#"{"sub":"   ","iat":1}"#)))
    }

    // MARK: - Сообщение не теряется молча

    /// Регистрация не успела дважды: identity сменили во время обеих попыток, а эпоха
    /// контроллера та же (клиентом управляют напрямую). Раньше `.cancelled` глотался, и
    /// отправленное сообщение не было ни доставлено, ни помечено.
    func testИсчерпанныеПопыткиРегистрацииПомечаютСообщениеНедоставленным() async throws {
        var slowRegister = StubResponse.json([
            "deviceId": "42", "jwt": "jwt-1", "expiresIn": 900, "identity": ["status": "not_provided"],
        ])
        slowRegister.chunkDelay = 0.3
        StubURLProtocol.enqueue(path: registerPath, slowRegister)
        let client = makeClient()
        let controller = ChatController(client: client)

        controller.send("привет")
        try await waitUntil("первой регистрации") { StubURLProtocol.requests(path: self.registerPath).count == 1 }
        await client.setIdentityToken("token.of.a")
        try await waitUntil("второй регистрации") { StubURLProtocol.requests(path: self.registerPath).count == 2 }
        await client.setIdentityToken("token.of.b")

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(controller.retryableText, "привет")
        XCTAssertEqual(controller.store.messages.first(where: { $0.role == "user" })?.failed, true)
        XCTAssertEqual(controller.store.connectionError, "Запрос не выполнен. Попробуйте ещё раз.")
        XCTAssertFalse(controller.store.sending)
        XCTAssertTrue(StubURLProtocol.requests(path: streamPath).isEmpty)
    }

    /// Окно между очисткой ленты и применением identity к клиенту: сообщение из этого окна
    /// раньше уходило с прежней identity (или в новый тред) и стиралось сбросом, пришедшим следом.
    func testСообщениеВоВремяСменыIdentityЖдётЕёИНеСтирается() async throws {
        stubRegister()
        StubURLProtocol.enqueue(path: streamPath, .sse("data: {\"choices\":[{\"delta\":{\"content\":\"Ответ\"}}]}\n\ndata: [DONE]\n\n"))
        stubHistory()
        let controller = makeController()

        controller.beginIdentityChange()
        controller.send("привет")
        try await waitUntil("ждущего сообщения в ленте") {
            controller.store.messages.map(\.content) == ["привет"] && controller.store.sending
        }

        XCTAssertEqual(controller.store.messages.map(\.content), ["привет"])
        XCTAssertTrue(controller.store.sending, "второе сообщение поверх ждущего не отправить")
        XCTAssertTrue(StubURLProtocol.requests.isEmpty, "до применения identity в сеть не ходим")

        controller.finishIdentityChange()

        try await waitUntil("ответа на ждавшее сообщение") {
            controller.store.messages.last?.content == "Ответ" && !controller.store.sending
        }
        XCTAssertEqual(controller.store.messages.filter { $0.role == "user" }.map(\.content), ["привет"])
    }

    func testЗакрытиеЭкранаВоВремяСменыIdentityОставляетСообщениеКПовтору() async throws {
        let controller = makeController()

        controller.beginIdentityChange()
        controller.send("привет")
        controller.stop()
        controller.finishIdentityChange()
        try await waitUntil("предложения повторить") { controller.retryableText == "привет" }

        XCTAssertEqual(controller.retryableText, "привет")
        XCTAssertEqual(controller.store.messages.first?.failed, true)
        XCTAssertFalse(controller.store.sending)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    // MARK: - Отправка до прихода стартовой истории

    // Пользователь пишет сразу, как открылся экран, а стартовая история ещё летит. До правки
    // её ответ ЗАМЕНЯЛ ленту: отправленное сообщение и стримящийся ответ пропадали с экрана
    // (при том что сообщение могло уже дойти до сервера).

    private func now(offset: TimeInterval = 0) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date().addingTimeInterval(offset))
    }

    private func gatedHistory(_ messages: [[String: Any]], gate: StubGate) -> StubResponse {
        var page = StubResponse.json(["messages": messages, "hasMore": false, "mode": "ai"])
        page.gate = gate
        return page
    }

    private func contents(_ controller: ChatController) -> [String] {
        controller.store.messages.map(\.content)
    }

    func testСообщениеОтправленноеДоПриходаИсторииНеПропадает() async throws {
        stubRegister()
        let historyGate = StubGate()
        StubURLProtocol.enqueue(
            path: messagesPath,
            gatedHistory(previousUserThread, gate: historyGate),
            // Догон сразу после потока: сервер вернул эхо сообщения и ответ со своими id.
            .json([
                "messages": [
                    ["id": 3, "role": "user", "content": "привет", "createdAt": now()],
                    ["id": 4, "role": "assistant", "content": "Ответ", "createdAt": now()],
                ],
                "hasMore": false,
                "mode": "ai",
            ])
        )
        let streamGate = StubGate()
        var reply = StubResponse.sse("data: {\"choices\":[{\"delta\":{\"content\":\"Ответ\"}}]}\n\ndata: [DONE]\n\n")
        reply.gate = streamGate
        StubURLProtocol.enqueue(path: streamPath, reply)

        let controller = makeController()
        controller.start()
        try await waitUntil("запроса стартовой истории") {
            StubURLProtocol.requests(path: self.messagesPath).count == 1
        }
        controller.send("привет")
        try await waitUntil("запроса потока") { StubURLProtocol.requests(path: self.streamPath).count == 1 }

        historyGate.open()
        try await waitUntil("применения истории") { controller.isReady }

        XCTAssertEqual(
            contents(controller),
            ["мой номер договора 123", "Нашёл договор", "привет", ""],
            "история встаёт ПЕРЕД отправленным сообщением и стримящимся ответом, а не вместо них"
        )
        XCTAssertTrue(controller.store.sending)
        XCTAssertEqual(controller.store.messages.last?.streaming, true)

        streamGate.open()
        try await waitUntil("эха сообщения и ответа с сервера") {
            controller.store.messages.map(\.serverId) == [1, 2, 3, 4]
        }
        XCTAssertEqual(contents(controller), ["мой номер договора 123", "Нашёл договор", "привет", "Ответ"])
        XCTAssertFalse(controller.store.sending)
        XCTAssertEqual(controller.store.lastServerMessageId, 4)
    }

    /// Отправка дошла до сервера раньше, чем он собрал стартовую историю: эхо уже в ней.
    func testЭхоСообщенияВСтартовойИсторииНеДвоитЕго() async throws {
        stubRegister()
        let historyGate = StubGate()
        StubURLProtocol.enqueue(
            path: messagesPath,
            gatedHistory(
                previousUserThread + [
                    ["id": 3, "role": "user", "content": "привет", "createdAt": now()],
                    ["id": 4, "role": "assistant", "content": "Ответ", "createdAt": now()],
                ],
                gate: historyGate
            )
        )
        StubURLProtocol.enqueue(path: streamPath, .sse("data: {\"choices\":[{\"delta\":{\"content\":\"Ответ\"}}]}\n\ndata: [DONE]\n\n"))

        let controller = makeController()
        controller.start()
        try await waitUntil("запроса стартовой истории") {
            StubURLProtocol.requests(path: self.messagesPath).count == 1
        }
        controller.send("привет")
        let local = try XCTUnwrap(controller.store.messages.first)
        try await waitUntil("завершения ответа") {
            !controller.store.sending && controller.store.messages.last?.content == "Ответ"
        }

        historyGate.open()
        try await waitUntil("применения истории") { controller.isReady }

        XCTAssertEqual(contents(controller), ["мой номер договора 123", "Нашёл договор", "привет", "Ответ"])
        XCTAssertEqual(controller.store.messages.map(\.serverId), [1, 2, 3, 4])
        XCTAssertEqual(
            controller.store.messages.first { $0.serverId == 3 }?.id,
            local.id,
            "строка та же — SwiftUI не перерисует её как новую"
        )
    }

    func testНедоставленноеСообщениеПереживаетСтартовуюИсторию() async throws {
        stubRegister()
        let historyGate = StubGate()
        StubURLProtocol.enqueue(path: messagesPath, gatedHistory(previousUserThread, gate: historyGate))
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped)

        let controller = makeController()
        controller.start()
        try await waitUntil("запроса стартовой истории") {
            StubURLProtocol.requests(path: self.messagesPath).count == 1
        }
        controller.send("привет")
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }

        historyGate.open()
        try await waitUntil("применения истории") { controller.isReady }

        XCTAssertEqual(contents(controller), ["мой номер договора 123", "Нашёл договор", "привет"])
        XCTAssertEqual(controller.store.messages.last?.failed, true)
        XCTAssertEqual(controller.retryableText, "привет", "«Повторить» не осталось без сообщения")
    }

    /// Обрыв ДО того, как сервер записал сообщение, в уже заведённом диалоге: история
    /// кончается прошлым ответом бота. До правки это считалось «ответ дописан», лента
    /// заменялась, и сообщение пропадало без «Повторить».
    func testОбрывДоЗаписиСообщенияНеПринимаетсяЗаДоставку() async throws {
        stubRegister()
        var dropped = StubResponse.sse("event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n")
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)
        stubHistory(previousUserThread)

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(contents(controller), ["мой номер договора 123", "Нашёл договор", "привет"])
        XCTAssertEqual(controller.store.messages.last?.failed, true)
    }

    /// Плановый рестарт сервера посреди ответа: сервер ответ дописал. История теперь
    /// вливается, а не заменяет ленту, — недописанный пузырь не должен остаться рядом с
    /// серверной версией ответа.
    func testРестартСервераПосредиОтветаНеДвоитОтвет() async throws {
        stubRegister()
        StubURLProtocol.enqueue(
            path: streamPath,
            .sse(
                """
                data: {"choices":[{"delta":{"content":"Частичный"}}]}

                event: shutdown
                data: {"reason":"server_restart"}


                """
            )
        )
        stubHistory([
            ["id": 1, "role": "user", "content": "привет", "createdAt": now()],
            ["id": 2, "role": "assistant", "content": "Частичный ответ целиком", "createdAt": now()],
        ])

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("сверки с сервером после рестарта") {
            self.contents(controller) == ["привет", "Частичный ответ целиком"]
        }
        XCTAssertEqual(controller.store.messages.map(\.serverId), [1, 2])
        XCTAssertNil(controller.retryableText)
    }

    /// Смена identity по-прежнему стирает и ждущие отправки: они написаны прежним человеком.
    func testСменаIdentityСтираетСообщениеОтправленноеДоИстории() async throws {
        stubRegister()
        let historyGate = StubGate()
        StubURLProtocol.enqueue(path: messagesPath, gatedHistory(previousUserThread, gate: historyGate))
        stubHistory() // тред после смены
        let streamGate = StubGate()
        var reply = StubResponse.sse("data: {\"choices\":[{\"delta\":{\"content\":\"Ответ\"}}]}\n\ndata: [DONE]\n\n")
        reply.gate = streamGate
        StubURLProtocol.enqueue(path: streamPath, reply)

        let controller = makeController()
        controller.start()
        try await waitUntil("запроса стартовой истории") {
            StubURLProtocol.requests(path: self.messagesPath).count == 1
        }
        controller.send("привет")
        try await waitUntil("запроса потока") { StubURLProtocol.requests(path: self.streamPath).count == 1 }

        controller.resetForIdentityChange()

        XCTAssertTrue(controller.store.messages.isEmpty, "ждущее сообщение прежнего человека стёрто сразу")
        XCTAssertFalse(controller.store.sending)
        XCTAssertNil(controller.retryableText)

        try await waitUntil("переподключения") { controller.isReady }
        historyGate.open()
        streamGate.open()
        try await waitUntil("запоздалых ответов прежней identity") {
            StubURLProtocol.completed(path: self.messagesPath) == 2
                && StubURLProtocol.completed(path: self.streamPath) == 1
        }
        // Тело ответа уже отдано транспорту, но до ленты его ещё несут актор клиента и
        // главный актор — хука «ответ отброшен» у контроллера нет. Пауза покрывает эти
        // переходы с запасом на порядок.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(controller.store.messages.isEmpty, "запоздалые история и поток в новую ленту не легли")
    }

    /// Эпоха берётся при ВЫЗОВЕ: взятая внутри задачи, она была бы уже новой, и id диалога
    /// из пуша прежнему пользователю лёг бы в сессию следующего.
    func testПушДоСменыIdentityНеОставляетIdДиалогаПрежнего() async throws {
        stubRegister()
        stubHistory()
        let client = makeClient()
        let controller = ChatController(client: client)

        controller.openConversation(id: 55)
        controller.resetForIdentityChange()
        try await waitUntil("снятого id диалога") { controller.conversationId == nil }
        // Отсутствие запроса истории — отрицательный факт: окно с запасом на планировщик.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(controller.conversationId)
        let clientConversationId = await client.conversationId
        XCTAssertNil(clientConversationId)
        XCTAssertTrue(StubURLProtocol.requests(path: messagesPath).isEmpty)
    }

    // MARK: - Черновик прежнего пользователя

    /// Встроенный чат (вкладка хоста) не закрывается: A набрал текст, не отправил, вышел,
    /// вошёл B. Поле держало свой `@State`, и текст A оставался в поле B.
    func testСменаIdentityСтираетТекстВПолеВвода() {
        let controller = makeController()
        let field = draftBindingOfChatInput(controller.store)
        field.wrappedValue = "мой номер договора 123"
        XCTAssertEqual(controller.store.draft, "мой номер договора 123", "поле пишет в стор")

        controller.beginIdentityChange()

        XCTAssertEqual(field.wrappedValue, "", "поле читает стор — текст прежнего стёрт")
        controller.finishIdentityChange()
    }

    /// Вторая смена identity, пока сообщение ждёт первую: текст набран человеком, чья лента
    /// стирается. В ленте следующего он не остаётся ни отправленным, ни с «Повторить».
    func testВтораяСменаIdentityОтбрасываетЖдущееСообщениеПрежнего() {
        let controller = makeController()

        controller.beginIdentityChange()
        controller.send("привет")
        XCTAssertTrue(controller.store.sending)
        controller.beginIdentityChange()
        controller.finishIdentityChange()
        controller.finishIdentityChange()

        // Не отброшенное сообщение ушло бы здесь же синхронно: `run` ставит `sending` и пузырь.
        XCTAssertTrue(controller.store.messages.isEmpty)
        XCTAssertFalse(controller.store.sending)
        XCTAssertNil(controller.retryableText)
    }

    // MARK: - Повтор не дублирует доставленное

    /// Обрыв после того, как сервер записал сообщение, но до ответа: эхо в истории есть,
    /// ответа нет. Раньше сообщение помечалось недоставленным, и «Повторить» отправлял его
    /// второй раз — дубль в треде и второй платный ответ модели.
    func testЭхоБезОтветаПослеОбрываНеПредлагаетПовтор() async throws {
        stubRegister()
        var dropped = StubResponse.sse("event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n")
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)
        stubHistory([["id": 1, "role": "user", "content": "привет", "createdAt": now()]])

        let controller = makeController()
        controller.send("привет")

        // Эхо и решение о пометке — в одном ходе главного актора, без `await` между ними.
        try await waitUntil("эха сообщения") { controller.store.messages.first?.serverId == 1 }
        XCTAssertEqual(controller.store.messages.first?.failed, false)
        XCTAssertNil(controller.retryableText)
        XCTAssertFalse(controller.store.sending)
    }

    /// Сообщение пометили недоставленным, а догон потом узнал его на сервере. Пометку слияние
    /// снимало, «Повторить» — нет, и повтор уходил запасным `send(text)`.
    func testСлияниеСнявшееПометкуУбираетПовторИПовторНеШлётДубль() async throws {
        stubRegister()
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped)
        stubHistory([
            ["id": 1, "role": "user", "content": "привет", "createdAt": now()],
            ["id": 2, "role": "assistant", "content": "Ответ", "createdAt": now()],
        ])

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }

        controller.start()
        try await waitUntil("стартовой истории") { controller.isReady }

        XCTAssertEqual(controller.store.messages.first?.failed, false)
        XCTAssertNil(controller.retryableText, "«Повторить» ушёл вместе с пометкой")
        controller.retry()
        XCTAssertFalse(controller.store.sending, "повтор ничего не отправил")
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 1)
        XCTAssertEqual(contents(controller), ["привет", "Ответ"])
    }

    /// Пользователь повторил вчерашний текст, сообщение не дошло. В истории — вчерашнее «да»
    /// и ответ на него: раньше вчерашняя строка становилась эхом, ответ после неё — «доставкой»,
    /// и сообщение пропадало без «Повторить».
    func testВчерашнийТотЖеТекстНеСчитаетсяДоставкойПослеОбрыва() async throws {
        stubRegister()
        var dropped = StubResponse.sse("event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n")
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)
        stubHistory([
            ["id": 5, "role": "user", "content": "да", "createdAt": now(offset: -86_400)],
            ["id": 6, "role": "assistant", "content": "Записал", "createdAt": now(offset: -86_400)],
        ])

        let controller = makeController()
        controller.send("да")
        let local = try XCTUnwrap(controller.store.messages.first)

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(contents(controller), ["да", "Записал", "да"], "вчерашняя строка на месте")
        XCTAssertEqual(controller.store.messages.last?.id, local.id)
        XCTAssertNil(controller.store.messages.last?.serverId)
        XCTAssertEqual(controller.store.messages.last?.failed, true)
    }

    // MARK: - Экран закрыли посреди отправки

    /// Отмена потребителем заканчивает поток без ошибки. Раньше это шло веткой успеха:
    /// регистрация ещё не ответила, запрос не ушёл, а сообщение осталось без пометки.
    func testЗакрытиеЭкранаПокаИдётРегистрацияОставляетСообщениеНедоставленным() async throws {
        let gate = StubGate()
        var register = StubResponse.json([
            "deviceId": "42", "jwt": "jwt-1", "expiresIn": 900, "identity": ["status": "not_provided"],
        ])
        register.gate = gate
        StubURLProtocol.enqueue(path: registerPath, register)

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("регистрации в полёте") { StubURLProtocol.requests(path: self.registerPath).count == 1 }

        controller.stop()

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(controller.retryableText, "привет")
        XCTAssertEqual(contents(controller), ["привет"], "пузырь ответа убран")
        XCTAssertEqual(controller.store.messages.first?.failed, true)
        XCTAssertFalse(controller.store.sending)
        XCTAssertNil(controller.store.connectionError, "ошибки связи не было")

        gate.open()
        try await waitUntil("ответа регистрации") { StubURLProtocol.completed(path: self.registerPath) == 1 }
    }

    /// Ответ уже стримился: обрывок окончательной версией не станет (сервер на разрыв
    /// прерывает генерацию), и в ленте его не остаётся.
    func testЗакрытиеЭкранаПосредиОтветаУбираетНедописанныйПузырь() async throws {
        stubRegister()
        var slow = StubResponse(chunks: [
            Data("data: {\"choices\":[{\"delta\":{\"content\":\"частичный\"}}]}\n\n".utf8),
            Data("data: [DONE]\n\n".utf8),
        ])
        slow.chunkDelay = 0.5
        StubURLProtocol.enqueue(path: streamPath, slow)

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("начала ответа") { controller.store.messages.last?.content == "частичный" }

        controller.stop()

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(contents(controller), ["привет"])
        XCTAssertEqual(controller.store.messages.first?.failed, true)
        try await waitUntil("конца ответа транспорта") { StubURLProtocol.completed(path: self.streamPath) == 1 }
    }

    /// Отмена обязана рвать СОЕДИНЕНИЕ, а не только цикл чтения: пока запрос жив, сервер
    /// генерирует и тарифицирует ответ, которого никто не прочитает. Проверяется на висящем
    /// ответе — байты кончились, сокет открыт: выйти из такого стрима можно только отменой.
    func testЗакрытиеЭкранаРвётЗапросАНеЖдётТаймаутаСессии() async throws {
        stubRegister()
        var hanging = StubResponse.sse(
            "event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n"
                + "data: {\"choices\":[{\"delta\":{\"content\":\"частичный\"}}]}\n\n"
        )
        hanging.hangs = true
        StubURLProtocol.enqueue(path: streamPath, hanging)

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("начала ответа") { controller.store.messages.last?.content == "частичный" }
        XCTAssertEqual(StubURLProtocol.stopped(path: streamPath), 0, "до stop() рвать нечего")

        controller.stop()

        try await waitUntil("отмены запроса транспортом") {
            StubURLProtocol.stopped(path: self.streamPath) == 1
        }
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(contents(controller), ["привет"], "недописанный пузырь убран")
        XCTAssertEqual(controller.store.messages.first?.failed, true)
        XCTAssertNil(controller.store.connectionError, "ошибки связи не было — экран закрыли")
    }

    // MARK: - Идемпотентная отправка (`clientMessageId`)

    /// Идентификаторы отправок, дошедшие до сервера: повтор обязан нести ТОТ ЖЕ.
    private func sentClientIds() -> [String] {
        StubURLProtocol.requests(path: streamPath).compactMap { $0.body?["clientMessageId"] as? String }
    }

    /// Страница истории, где `$CLIENT_ID` заменяется идентификатором ушедшей отправки.
    private func echoingHistory(_ messages: [[String: Any]], mode: String = "ai") -> StubResponse {
        var page = StubResponse.json(["messages": messages, "hasMore": false, "mode": mode])
        page.echoesClientMessageId = true
        return page
    }

    private func acceptedMeta(userMessageId: Int, replayed: Bool = false) -> String {
        "event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\","
            + "\"clientMessageId\":\"$CLIENT_ID\",\"userMessageId\":\(userMessageId)"
            + (replayed ? ",\"replayed\":true" : "") + "}\n\n"
    }

    /// Сервер подтвердил приём, и связь оборвалась до ответа. «Повторить» остаётся доступным
    /// (ответа-то нет), но повтор идёт с тем же идентификатором: сервер узнаёт его, отдаёт
    /// сохранённое сообщение (`replayed`) и один ответ — ни второй строки в треде, ни второго
    /// платного ответа модели.
    func testПовторПослеПодтверждённогоПриёмаНесётТотЖеIdИНеДвоитОтвет() async throws {
        stubRegister()
        var dropped = StubResponse.sse(acceptedMeta(userMessageId: 501))
        dropped.echoesClientMessageId = true
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        var replay = StubResponse.sse(
            acceptedMeta(userMessageId: 501, replayed: true)
                + "data: {\"choices\":[{\"delta\":{\"content\":\"Готово\"}}]}\n\ndata: [DONE]\n\n"
        )
        replay.echoesClientMessageId = true
        StubURLProtocol.enqueue(path: streamPath, dropped, replay)
        StubURLProtocol.enqueue(
            path: messagesPath,
            // Стартовая лента: догон после потока работает только на готовой сессии.
            .json(["messages": [], "hasMore": false, "mode": "ai"]),
            // Сверка после обрыва: сообщение сервер записал, ответа ещё нет.
            echoingHistory([
                ["id": 501, "role": "user", "content": "привет", "clientMessageId": "$CLIENT_ID", "createdAt": now()],
            ]),
            // Догон после успешного повтора: ответ у сервера уже есть.
            echoingHistory([
                ["id": 501, "role": "user", "content": "привет", "clientMessageId": "$CLIENT_ID", "createdAt": now()],
                ["id": 502, "role": "assistant", "content": "Готово", "createdAt": now()],
            ])
        )

        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        controller.send("привет")
        let local = try XCTUnwrap(controller.store.messages.first)

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(controller.store.messages.first?.serverId, 501, "приём подтверждён — id уже серверный")
        XCTAssertEqual(controller.store.messages.first?.failed, true, "ответа нет — повтор предлагаем")

        controller.retry()

        try await waitUntil("ответа на повтор") {
            controller.store.messages.map(\.serverId) == [501, 502]
        }
        XCTAssertEqual(contents(controller), ["привет", "Готово"], "ответ нарисован один раз")
        XCTAssertEqual(controller.store.messages.filter { $0.role == "user" }.count, 1, "дубля нет")
        XCTAssertEqual(controller.store.messages.first?.failed, false)
        XCTAssertNil(controller.retryableText)
        XCTAssertEqual(
            sentClientIds(),
            [local.id.lowercased(), local.id.lowercased()],
            "оба запроса несут один идентификатор — повтор идемпотентен"
        )
    }

    /// Повтор тапом по пузырю — тот же путь и тот же идентификатор. Второй тап, пока отправка
    /// идёт, игнорируется: второй поток поверх первого сломал бы и `sending`, и плейсхолдер.
    func testПовторТапомПоПузырюНесётТотЖеIdАВторойТапИгнорируется() async throws {
        stubRegister()
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        let gate = StubGate()
        var reply = StubResponse.sse("data: {\"choices\":[{\"delta\":{\"content\":\"Готово\"}}]}\n\ndata: [DONE]\n\n")
        reply.gate = gate
        StubURLProtocol.enqueue(path: streamPath, dropped, reply)
        stubHistory() // догон после успешной отправки

        let controller = makeController()
        controller.send("привет")
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        let local = try XCTUnwrap(controller.store.messages.first)

        controller.retry(messageId: local.id)
        XCTAssertTrue(controller.store.sending)
        XCTAssertEqual(controller.store.messages.first?.failed, false, "пометка снята на время повтора")
        controller.retry(messageId: local.id)

        try await waitUntil("второго запроса") { StubURLProtocol.requests(path: self.streamPath).count == 2 }
        gate.open()
        try await waitUntil("конца ответа") {
            !controller.store.sending && controller.store.messages.last?.content == "Готово"
        }
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 2, "третьей отправки не было")
        XCTAssertEqual(sentClientIds(), [local.id.lowercased(), local.id.lowercased()])
    }

    /// 409 `generation_in_progress`: повтор пришёл, пока ответ на это сообщение ещё
    /// генерируется. Сообщение УЖЕ у сервера, поэтому «Повторить» — про ожидание, а не про
    /// потерю; догон, увидев ответ, снимает и пометку, и кнопку.
    func testОтветЕщёГотовитсяОставляетПовторАДогонЕгоСнимает() async throws {
        stubRegister()
        stubHistory() // стартовая лента пуста
        StubURLProtocol.enqueue(
            path: streamPath,
            .json([
                "error": [
                    "type": "conflict", "code": "generation_in_progress", "message": "busy",
                ],
            ], status: 409)
        )
        stubHistory([
            ["id": 1, "role": "user", "content": "привет", "createdAt": now()],
            ["id": 2, "role": "assistant", "content": "Ответ", "createdAt": now()],
        ])

        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }

        controller.send("привет")

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(controller.store.connectionError, "Ответ ещё готовится. Повторите чуть позже.")
        XCTAssertEqual(controller.store.messages.first?.failed, true)
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 1, "409 сам не повторяется")

        controller.refresh()

        try await waitUntil("догона с ответом") { self.contents(controller) == ["привет", "Ответ"] }
        XCTAssertEqual(controller.store.messages.first?.failed, false, "сообщение дошло — пометки нет")
        XCTAssertNil(controller.retryableText)
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 1, "догон ничего не отправляет")
    }

    /// Сервер записал сообщение и сорвался на генерации (`generation_failed`). Повтор
    /// идемпотентен, поэтому предлагаем его — ответа-то так и нет.
    func testОшибкаГенерацииПослеПодтверждённогоПриёмаПредлагаетПовтор() async throws {
        stubRegister()
        var failed = StubResponse.sse(
            acceptedMeta(userMessageId: 501)
                + "event: error\ndata: {\"code\":\"generation_failed\",\"message\":\"boom\"}\n\n"
        )
        failed.echoesClientMessageId = true
        StubURLProtocol.enqueue(path: streamPath, failed)
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": [], "hasMore": false, "mode": "ai"]), // старт
            // Догон сразу после потока: сообщение на сервере есть, ответа нет.
            echoingHistory([
                ["id": 501, "role": "user", "content": "привет", "clientMessageId": "$CLIENT_ID", "createdAt": now()],
            ]),
            echoingHistory([
                ["id": 502, "role": "assistant", "content": "Ответ", "createdAt": now()],
            ])
        )

        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        let banner = "Соединение прервано. Попробуйте ещё раз."
        let subscription = controller.$retryableText.sink { text in
            guard text != nil else { return }
            XCTAssertEqual(controller.store.connectionError, banner, "Повтор сразу доступен с причиной ошибки")
            XCTAssertEqual(controller.store.messages.first?.failed, true)
        }
        defer { subscription.cancel() }
        controller.send("привет")

        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        XCTAssertEqual(controller.retryableText, "привет")
        XCTAssertEqual(controller.store.messages.first?.serverId, 501, "приём подтверждён")
        XCTAssertEqual(contents(controller), ["привет"], "пустой пузырь ответа убран")
        XCTAssertFalse(controller.store.sending)
        XCTAssertEqual(controller.store.connectionError, banner)

        controller.refresh()
        try await waitUntil("запоздалого ответа") { controller.store.lastServerMessageId == 502 }
        XCTAssertNil(controller.store.connectionError)
        XCTAssertNil(controller.retryableText)
        XCTAssertEqual(controller.store.messages.first?.failed, false)
    }

    /// Диалог у менеджера: автоматического ответа не будет вовсе, и сообщение считается
    /// устроенным без него — «Повторить» здесь отправило бы дубль живому человеку.
    func testВHumanРежимеПодтверждённоеСообщениеПовторНеПредлагает() async throws {
        stubRegister()
        var dropped = StubResponse.sse(acceptedMeta(userMessageId: 501))
        dropped.echoesClientMessageId = true
        dropped.failure = URLError(.networkConnectionLost)
        dropped.chunkDelay = 0.05
        StubURLProtocol.enqueue(path: streamPath, dropped)
        StubURLProtocol.enqueue(
            path: messagesPath,
            echoingHistory([
                ["id": 501, "role": "user", "content": "привет", "clientMessageId": "$CLIENT_ID", "createdAt": now()],
            ], mode: "human")
        )

        let controller = makeController()
        controller.send("привет")

        try await waitUntil("сверки с сервером") { controller.store.mode == .human }
        try await waitUntil("конца отправки") { !controller.store.sending }
        XCTAssertEqual(controller.store.messages.first?.failed, false, "повторять нечего — отвечает человек")
        XCTAssertNil(controller.retryableText)
    }

    /// Сменился пользователь — повторять нечего: строка прежнего человека стёрта, и «Повторить»
    /// не имеет права отправить его текст в тред следующего.
    func testПослеСменыIdentityПовторНичегоНеОтправляет() async throws {
        stubRegister()
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped)

        let controller = makeController()
        controller.send("мой номер договора 123")
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }
        let streamsBefore = StubURLProtocol.requests(path: streamPath).count

        controller.resetForIdentityChange()
        controller.retry()

        // `run` ставит `sending` и пузырь синхронно: отправка была бы видна уже здесь.
        XCTAssertTrue(controller.store.messages.isEmpty)
        XCTAssertFalse(controller.store.sending)
        XCTAssertNil(controller.retryableText)
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, streamsBefore)
    }

    /// Старый сервер подтверждений не присылает и ключа в истории не отдаёт: экран остаётся на
    /// прежнем сопоставлении по тексту, а лишний `clientMessageId` в теле запроса ему не мешает.
    func testСтарыйСерверПоддержкуНеОбъявляетИПоведениеПрежнее() async throws {
        stubRegister()
        StubURLProtocol.enqueue(
            path: streamPath,
            .sse(
                "event: meta\ndata: {\"conversationId\":31,\"mode\":\"ai\"}\n\n"
                    + "data: {\"choices\":[{\"delta\":{\"content\":\"Ответ\"}}]}\n\ndata: [DONE]\n\n"
            )
        )
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": [], "hasMore": false, "mode": "ai"]), // старт
            .json([
                "messages": [
                    ["id": 1, "role": "user", "content": "привет", "createdAt": now()],
                    ["id": 2, "role": "assistant", "content": "Ответ", "createdAt": now()],
                ],
                "hasMore": false,
                "mode": "ai",
            ])
        )

        let controller = makeController()
        controller.start()
        try await waitUntil("готовности сессии") { controller.isReady }
        controller.send("привет")

        try await waitUntil("серверных id после догона") {
            controller.store.messages.map(\.serverId) == [1, 2]
        }
        XCTAssertFalse(controller.store.clientIdsSupported, "подтверждений не было — поддержки нет")
        XCTAssertEqual(contents(controller), ["привет", "Ответ"], "сопоставление по тексту, как прежде")
        XCTAssertNil(controller.retryableText)
        XCTAssertEqual(sentClientIds().count, 1, "id в теле уходит всегда — старый сервер его игнорирует")
    }

    // MARK: - Устройство сменило строку

    /// Сервер выдал устройству ДРУГУЮ строку (прежнюю увели в отставку): курсор, серверные id и
    /// id диалога прежней к новому треду не относятся. Лента сбрасывается, история читается
    /// ЦЕЛИКОМ (без `since`), а набранное и не дошедшее сообщение остаётся — терять его молча
    /// нельзя, человек тот же.
    func testСменаСтрокиУстройстваСбрасываетЛентуИЧитаетИсториюЦеликом() async throws {
        StubURLProtocol.enqueue(
            path: registerPath,
            .json([
                "deviceId": "42", "jwt": "jwt-1", "expiresIn": 900,
                "identity": ["status": "not_provided"],
            ]),
            .json([
                "deviceId": "77", "jwt": "jwt-2", "expiresIn": 900,
                "identity": ["status": "not_provided"],
            ])
        )
        let oldThread: [[String: Any]] = [
            ["id": 21, "role": "user", "content": "прежний вопрос", "createdAt": now(offset: -60)],
            ["id": 22, "role": "assistant", "content": "прежний ответ", "createdAt": now(offset: -59)],
        ]
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json(["messages": oldThread, "hasMore": false, "mode": "ai"]), // старт
            .json(["messages": oldThread, "hasMore": false, "mode": "ai"]), // пуш с id диалога
            // Устройство снято: клиент перерегистрируется и повторяет запрос сам.
            .json([
                "error": ["type": "authentication_error", "code": "device_not_found", "message": "gone"],
            ], status: 401),
            .json(["messages": [], "hasMore": false, "mode": "ai"]), // страница по прежнему курсору
            .json([
                "messages": [
                    ["id": 5, "role": "assistant", "content": "новый тред", "createdAt": now()],
                ],
                "hasMore": false,
                "mode": "ai",
            ])
        )

        let controller = makeController()
        controller.start()
        try await waitUntil("ленты прежней строки устройства") {
            controller.isReady && controller.store.lastServerMessageId == 22
        }
        controller.openConversation(id: 55)
        try await waitUntil("id диалога") { controller.conversationId == 55 }

        controller.refresh()

        try await waitUntil("истории новой строки устройства") {
            self.contents(controller) == ["новый тред"]
        }
        XCTAssertEqual(controller.store.messages.map(\.serverId), [5])
        XCTAssertEqual(controller.store.lastServerMessageId, 5, "курсор прежней строки сброшен")
        XCTAssertNil(controller.conversationId, "диалог прежней строки к новой не относится")
        XCTAssertEqual(StubURLProtocol.requests(path: registerPath).count, 2)
        let lastHistory = try XCTUnwrap(StubURLProtocol.requests(path: messagesPath).last)
        XCTAssertFalse(
            (lastHistory.url.query ?? "").contains("since="),
            "историю новой строки читаем целиком: \(lastHistory.url.query ?? "")"
        )
    }

    /// Та же смена строки, но у пользователя есть не дошедшее сообщение: оно принадлежит ему,
    /// а не строке устройства, и обязано остаться в ленте с «Повторить».
    func testСменаСтрокиУстройстваСохраняетНедоставленноеСообщение() async throws {
        StubURLProtocol.enqueue(
            path: registerPath,
            .json([
                "deviceId": "42", "jwt": "jwt-1", "expiresIn": 900,
                "identity": ["status": "not_provided"],
            ]),
            .json([
                "deviceId": "77", "jwt": "jwt-2", "expiresIn": 900,
                "identity": ["status": "not_provided"],
            ])
        )
        // Вся очередь истории раскладывается ЗАРАНЕЕ: последний ответ стаба повторяется, и
        // досыпанный после старта оказался бы не первым в очереди, а вторым.
        StubURLProtocol.enqueue(
            path: messagesPath,
            .json([
                "messages": [
                    ["id": 21, "role": "user", "content": "прежний вопрос", "createdAt": now(offset: -60)],
                ],
                "hasMore": false,
                "mode": "ai",
            ]),
            // Устройство снято: клиент перерегистрируется и повторяет запрос сам.
            .json([
                "error": ["type": "authentication_error", "code": "device_not_found", "message": "gone"],
            ], status: 401),
            .json(["messages": [], "hasMore": false, "mode": "ai"])
        )
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped)

        let controller = makeController()
        controller.start()
        try await waitUntil("стартовой ленты") { controller.isReady }
        controller.send("новое сообщение")
        try await waitUntil("пометки недоставленным") { controller.retryableText != nil }

        controller.refresh()

        // После сброса по смене устройства выполняется четвёртый запрос без курсора.
        // Иначе он мог попасть в очередь следующего теста уже после reset().
        try await waitUntil("сброса ленты прежней строки и перечитывания нового треда") {
            self.contents(controller) == ["новое сообщение"]
                && StubURLProtocol.completed(path: self.messagesPath) == 4
        }
        XCTAssertEqual(controller.store.messages.first?.failed, true, "сообщение осталось с «Повторить»")
        XCTAssertNil(controller.store.messages.first?.serverId, "серверный id прежней строки снят")
        XCTAssertEqual(controller.retryableText, "новое сообщение")
    }
}

extension ChatControllerTests {
    func testPollingDoesNotKeepReleasedControllerAlive() async throws {
        stubRegister()
        stubHistory()
        var controller: ChatController? = makeController()
        let released = { [weak controller] in controller == nil }
        controller?.start()
        try await waitUntil("регистрации") { controller?.isReady == true }
        controller = nil
        try await waitUntil("освобождения контроллера") { released() }
    }

    func testTailCachePreservesFailedRowsAndLoadsLatestAfterLongPause() async throws {
        stubRegister()
        StubURLProtocol.enqueue(path: messagesPath,
            .json(["messages": (31...60).map(row), "hasMore": true]),
            .json(["messages": (1...30).map(row), "hasMore": false]),
            .json(["messages": (301...330).map(row), "hasMore": true]))
        let controller = makeController()
        defer { controller.stop() }
        controller.start()
        try await waitUntil("истории") { controller.isReady }
        controller.loadOlder()
        try await waitUntil("старых") { controller.store.messages.count == 60 }
        let failed = controller.store.appendUserMessage("жду подтверждения")
        controller.store.setFailed(id: failed.id, true)
        controller.stop()
        XCTAssertEqual(controller.store.messages.compactMap(\.serverId), Array(31...60))
        XCTAssertEqual(controller.store.lastServerMessageId, 60)
        XCTAssertTrue(controller.store.hasOlder)
        controller.start()
        XCTAssertEqual(controller.store.messages.count, 31)
        try await waitUntil("нового хвоста") { controller.store.lastServerMessageId == 330 }
        XCTAssertEqual(controller.store.messages.compactMap(\.serverId), Array(301...330))
        XCTAssertTrue(controller.store.messages.contains { $0.id == failed.id && $0.failed })
        controller.beginIdentityChange()
        XCTAssertTrue(controller.store.messages.isEmpty)
    }

    func testQuickRepliesRemainAfterFailedSendAndHideOnRetrySuccess() async throws {
        StubURLProtocol.enqueue(path: registerPath, .json([
            "deviceId": "42", "jwt": "jwt-1", "expiresIn": 900,
            "chat": ["quickReplies": [["id": "faq", "text": "Вопрос"]]]
        ]))
        stubHistory([row(10)])
        stubHistory([row(42)])
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped, .sse("data: [DONE]\n\n"))
        let controller = makeController()
        defer { controller.stop() }
        controller.start()
        try await waitUntil("истории и кнопок") { controller.isReady }
        let reply = try XCTUnwrap(controller.quickReplies.first)
        controller.send(quickReply: reply)
        try await waitUntil("ошибки до приёма") { controller.retryableText == reply.text }
        XCTAssertFalse(controller.sentSinceOpening)
        XCTAssertEqual(controller.quickReplies, [reply])
        XCTAssertTrue(controller.isReady)
        XCTAssertFalse(controller.store.sending)
        controller.retry()
        try await waitUntil("сверки после повтора") { controller.store.lastServerMessageId == 42 }
        XCTAssertTrue(controller.sentSinceOpening)
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).map { $0.body?["quickReplyId"] as? String }, ["faq", "faq"])
    }

    func testHistoryConfirmsThisOpeningsSendAfterConnectionLoss() async throws {
        stubRegister()
        stubHistory()
        StubURLProtocol.enqueue(path: messagesPath, echoingHistory([
            ["id": 501, "role": "user", "content": "Вопрос", "clientMessageId": "$CLIENT_ID", "createdAt": now()],
            ["id": 502, "role": "assistant", "content": "Ответ", "createdAt": now()]
        ]))
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped)
        let controller = makeController()
        defer { controller.stop() }
        controller.start()
        try await waitUntil("истории") { controller.isReady }
        controller.send("Вопрос")
        try await waitUntil("ошибки до приёма") { controller.retryableText != nil }
        XCTAssertFalse(controller.sentSinceOpening)
        controller.refresh()
        try await waitUntil("подтверждения из истории") { controller.store.lastServerMessageId == 502 }
        XCTAssertNil(controller.retryableText)
        XCTAssertTrue(controller.sentSinceOpening)
    }

    func testQuickRepliesHiddenUntilReopenAfterSend() async throws {
        stubRegister()
        stubHistory()
        // После DONE идёт обязательная сверка с сервером. Дожидаемся именно её,
        // иначе проверка немедленного закрытия посчитала бы запрос сверки за открытие.
        stubHistory([row(42)])
        StubURLProtocol.enqueue(path: streamPath, .sse("data: [DONE]\n\n"))
        let controller = makeController()
        defer { controller.stop() }
        controller.start()
        try await waitUntil("открытия") { controller.isReady }
        XCTAssertFalse(controller.sentSinceOpening)
        controller.send("Да")
        try await waitUntil("отправки") { !controller.store.sending }
        XCTAssertTrue(controller.sentSinceOpening)
        try await waitUntil("сверки отправки") { controller.store.lastServerMessageId == 42 }
        controller.stop()
        let requests = StubURLProtocol.requests(path: messagesPath).count
        controller.start()
        XCTAssertFalse(controller.sentSinceOpening)
        controller.stop()
        // Закрыли до старта задачи. Она не должна даже начать новый запрос.
        await Task.yield()
        XCTAssertEqual(StubURLProtocol.requests(path: messagesPath).count, requests)
    }
}

extension ChatControllerTests {
    func testInteractionHistoryPreservesReplyAndFiltersInvalidValues() async throws {
        stubRegister()
        var valid = row(3)
        valid["replyTo"] = ["id": 2, "authorKind": "manager", "text": "Уточните модель"]
        valid["reaction"] = "❤️"
        var malformed = row(4)
        malformed["replyTo"] = ["id": 0, "authorKind": "service", "text": "скрыто"]
        malformed["reaction"] = "не реакция"
        stubHistory([valid, malformed, row(5)])
        let controller = makeController()
        controller.start()
        try await waitUntil("истории") { controller.isReady }
        let messages = controller.store.messages
        XCTAssertEqual(messages.map(\.reaction), ["❤️", nil, nil])
        XCTAssertEqual(messages.map(\.replyTo), [MessageQuote(id: 2, authorKind: "manager", text: "Уточните модель"), nil, nil])
    }

    func testInteractionBroadcastKeepsMetadataOnRepeatedEvent() throws {
        let store = ChatStore()
        let reply = MessageQuote(id: 1, authorKind: "user", text: "Добрый день")
        store.appendBroadcastMessage(content: "Обновление", serverId: 2, replyTo: reply, reaction: "🙏")
        store.appendBroadcastMessage(content: "Обновление", serverId: 2)
        let message = try XCTUnwrap(store.messages.first)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(message.replyTo, reply)
        XCTAssertEqual(message.reaction, "🙏")
        XCTAssertEqual(message.quote, MessageQuote(id: 2, authorKind: "system", text: "Обновление"))
    }

    func testInteractionQuoteRequiresStableMessageAndLimitsUnicodeScalars() {
        let content = "\t 👋  \n " + String(repeating: "я", count: 201)
        let message = ChatMessage(serverId: 7, role: "assistant", author: "manager", content: content)
        XCTAssertEqual(message.quote, MessageQuote(id: 7, authorKind: "manager", text: "👋 " + String(repeating: "я", count: 198)))
        XCTAssertNil(ChatMessage(role: "user", content: "локально").quote)
        XCTAssertNil(ChatMessage(serverId: 1, role: "assistant", content: "часть", streaming: true).quote)
        XCTAssertNil(ChatMessage(serverId: 2, role: "user", content: "сбой", failed: true).quote)
        XCTAssertNil(ChatMessage(serverId: 3, role: "system", content: "событие").quote)
    }

    func testInteractionReplyIsRetriedWithOriginalIdAndWithoutClientPreview() async throws {
        stubRegister()
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped,
            .sse("data: {\"choices\":[{\"delta\":{\"content\":\"Готово\"}}]}\n\ndata: [DONE]\n\n"))
        let controller = makeController()
        let original = ChatMessage(serverId: 8, role: "assistant", content: "Исходный текст")
        controller.store.replaceAll([original])
        let reply = try XCTUnwrap(original.quote)
        XCTAssertFalse(controller.send(" ", replyTo: reply))
        XCTAssertFalse(controller.send("Ответ", replyTo: MessageQuote(id: 8, authorKind: "ai", text: "Подмена")))
        XCTAssertTrue(controller.send(" Ответ ", replyTo: reply))
        XCTAssertFalse(controller.send("Дубль", replyTo: reply))
        try await waitUntil("обрыва") { controller.retryableText != nil }
        let failed = try XCTUnwrap(controller.store.messages.first { $0.failed })
        XCTAssertEqual(failed.replyTo, reply)
        controller.retry(messageId: failed.id)
        try await waitUntil("повтора") { !controller.store.sending && controller.store.messages.last?.content == "Готово" }
        let requests = StubURLProtocol.requests(path: streamPath)
        XCTAssertEqual(requests.count, 2)
        let clientId = try XCTUnwrap(requests.first?.body?["clientMessageId"] as? String)
        for request in requests {
            XCTAssertEqual(request.body?["clientMessageId"] as? String, clientId)
            XCTAssertEqual(request.body?["replyToMessageId"] as? Int, 8)
            XCTAssertEqual(request.body?["message"] as? String, "Ответ")
            XCTAssertNil(request.body?["replyTo"])
        }
        XCTAssertEqual(controller.store.messages.filter { $0.role == "user" }.map(\.replyTo), [reply])
    }

    func testInteractionReactionPutReplaceRemoveAndIgnoreLateHistory() async throws {
        stubRegister()
        let path = "/api/v1/mobile/messages/9/reaction"
        StubURLProtocol.enqueue(path: path,
            .json(["messageId": 9, "reaction": "👍"]),
            .json(["messageId": 9, "reaction": "😂"]),
            .json(["messageId": 9, "reaction": NSNull()]))
        let controller = makeController()
        controller.store.replaceAll([ChatMessage(serverId: 9, role: "user", content: "Вопрос")])
        for value in ["👍", "😂", nil] {
            try await controller.setReaction(messageId: 9, emoji: value)
            XCTAssertEqual(controller.store.messages.first?.reaction, value)
            XCTAssertTrue(controller.pendingReactions.isEmpty)
        }
        let requests = StubURLProtocol.requests(path: path)
        XCTAssertEqual(requests.map(\.method), ["PUT", "PUT", "PUT"])
        XCTAssertEqual(requests.compactMap { $0.body?["emoji"] as? String }, ["👍", "😂"])
        XCTAssertTrue(requests.last?.body?["emoji"] is NSNull)
        controller.store.mergeServerMessages([ChatMessage(serverId: 9, role: "user", content: "Вопрос", reaction: "👍")], clientIds: [:])
        XCTAssertNil(controller.store.messages.first?.reaction)
        XCTAssertTrue(StubURLProtocol.requests(path: streamPath).isEmpty)
    }

    func testInteractionRejectedOrMismatchedReactionLeavesPreviousValue() async throws {
        stubRegister()
        let path = "/api/v1/mobile/messages/6/reaction"
        StubURLProtocol.enqueue(path: path, .json(["messageId": 7, "reaction": "👎"]), .json(["messageId": 6]))
        let controller = makeController()
        controller.store.replaceAll([ChatMessage(serverId: 6, role: "assistant", content: "Ответ", reaction: "👍")])
        for emoji in ["не эмодзи", "👎", nil] {
            do {
                try await controller.setReaction(messageId: 6, emoji: emoji)
                XCTFail("Недопустимое подтверждение реакции")
            } catch MeerBotError.invalidResponse {}
            XCTAssertEqual(controller.store.messages.first?.reaction, "👍")
            XCTAssertTrue(controller.pendingReactions.isEmpty)
        }
        XCTAssertEqual(StubURLProtocol.requests(path: path).count, 2)
    }
}

extension ChatControllerTests {
    func testInteractionReplyWithFileSurvivesDisconnectAfterUploadBeforeAcceptance() async throws {
        stubRegister()
        let uploadPath = "/api/v1/mobile/upload"
        StubURLProtocol.enqueue(path: uploadPath, .json([
            "uploadId": "file-1", "status": "ready", "kind": "document",
            "mime": "text/plain", "fileName": "error.txt", "size": 4,
        ]))
        var dropped = StubResponse.sse("")
        dropped.failure = URLError(.networkConnectionLost)
        StubURLProtocol.enqueue(path: streamPath, dropped,
            .sse("data: {\"choices\":[{\"delta\":{\"content\":\"Готово\"}}]}\n\ndata: [DONE]\n\n"))
        let controller = makeController()
        let original = ChatMessage(serverId: 8, role: "assistant", content: "Пришлите отчёт")
        controller.store.replaceAll([original])
        let reply = try XCTUnwrap(original.quote)
        let file = OutgoingAttachment(data: Data("test".utf8), fileName: "error.txt", mime: "text/plain")
        XCTAssertTrue(controller.send("", attachments: [file], replyTo: reply))
        try await waitUntil("обрыва после загрузки") { controller.store.messages.contains { $0.failed } }
        let failed = try XCTUnwrap(controller.store.messages.first { $0.failed })
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 1)
        let local = try XCTUnwrap(failed.attachments.first)
        controller.store.mediaCache.removeAllObjects()
        let afterFailure = try await controller.attachmentData(messageId: nil, attachment: local)
        XCTAssertEqual(afterFailure, file.data)
        controller.retry(messageId: failed.id)
        try await waitUntil("повтора вложения") { !controller.store.sending && controller.store.messages.last?.content == "Готово" }
        let requests = StubURLProtocol.requests(path: streamPath)
        XCTAssertEqual(requests.count, 2)
        let clientId = try XCTUnwrap(requests.first?.body?["clientMessageId"] as? String)
        for request in requests {
            XCTAssertEqual(request.body?["clientMessageId"] as? String, clientId)
            XCTAssertEqual(request.body?["replyToMessageId"] as? Int, 8)
            XCTAssertEqual(request.body?["uploadIds"] as? [String], ["file-1"])
        }
        XCTAssertEqual(StubURLProtocol.requests(path: uploadPath).count, 1)
        controller.store.confirmUserMessage(localId: failed.id, serverId: 9)
        controller.store.mediaCache.removeAllObjects()
        let beforeHistory = try await controller.attachmentData(messageId: 9, attachment: local)
        XCTAssertEqual(beforeHistory, file.data)
        let remote = Attachment(mediaId: "remote", kind: "document", mime: file.mime,
                                fileName: file.fileName, size: file.data.count)
        controller.store.mergeServerMessages([ChatMessage(serverId: 9, role: "user", content: "", attachments: [remote])])
        XCTAssertNil(controller.store.outgoingFiles[failed.id])
        do {
            _ = try await controller.attachmentData(messageId: 9, attachment: local)
            XCTFail("Локальный файл остался доступен после получения mediaId")
        } catch MeerBotError.invalidResponse {}
    }
}

extension ChatControllerTests {
    func testInteractionExcessFilesRejectsTheWholeMessageInsteadOfTruncating() {
        let controller = makeController()
        let file = OutgoingAttachment(data: Data("test".utf8), fileName: "error.txt", mime: "text/plain")
        let files = Array(repeating: file, count: APIClient.maxAttachments + 1)
        XCTAssertFalse(controller.send("Отчёт", attachments: files, replyTo: nil))
        XCTAssertTrue(controller.store.messages.isEmpty)
        XCTAssertFalse(controller.store.sending)
        XCTAssertNotNil(controller.store.connectionError)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }
}

extension ChatControllerTests {
    func testInteractionExpiredUploadRequiresReattachingAndCannotRetryStaleId() async throws {
        stubRegister()
        StubURLProtocol.enqueue(path: "/api/v1/mobile/upload", .json([
            "uploadId": "expired", "status": "ready", "kind": "document",
            "mime": "text/plain", "fileName": "error.txt", "size": 4,
        ]))
        StubURLProtocol.enqueue(path: streamPath, .json([
            "error": ["code": "attachment_not_found", "message": "Загрузите вложение заново"]
        ], status: 400))
        let controller = makeController()
        stubHistory()
        controller.start()
        try await waitUntil("готовности") { controller.isReady }
        let file = OutgoingAttachment(data: Data("test".utf8), fileName: "error.txt", mime: "text/plain")
        XCTAssertTrue(controller.send("Отчёт", attachments: [file], replyTo: nil))
        try await waitUntil("отказа сервера") { !controller.store.sending && controller.store.messages.first?.failed == true }
        let failed = try XCTUnwrap(controller.store.messages.first)
        XCTAssertEqual(failed.content, "Отчёт")
        XCTAssertTrue(failed.requiresReattachment)
        XCTAssertNil(controller.store.outgoingFiles[failed.id])
        XCTAssertNil(controller.retryableText)
        XCTAssertNil(controller.store.connectionError)
        controller.retry(messageId: failed.id)
        controller.retry()
        XCTAssertFalse(controller.store.sending)
        XCTAssertEqual(StubURLProtocol.requests(path: streamPath).count, 1)
    }
}

extension ChatControllerTests {
    func testPreviewBeforeUploadUsesLocalBytesAndForgetsThemOnIdentityChange() async throws {
        let controller = makeController()
        // Загрузка ждёт смены identity: проверяем локальный путь, ещё до сетевого запроса.
        controller.beginIdentityChange()
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let photo = OutgoingAttachment(data: png, fileName: "photo.png", mime: "image/png")
        let log = OutgoingAttachment(data: Data("abc".utf8), fileName: "chat.txt", mime: "text/plain")
        XCTAssertTrue(controller.send("", attachments: [photo, log], replyTo: nil))
        let row = try XCTUnwrap(controller.store.messages.first)
        XCTAssertEqual(row.attachments.count, 2)
        for (item, expected) in zip(row.attachments, [photo, log]) {
            XCTAssertTrue(item.mediaId.isEmpty)
            let bytes = try await controller.attachmentData(messageId: nil, attachment: item)
            XCTAssertEqual(bytes, expected.data)
            controller.store.mediaCache.removeAllObjects()
            let evicted = try await controller.attachmentData(messageId: nil, attachment: item)
            XCTAssertEqual(evicted, expected.data)
        }
        controller.resetForIdentityChange()
        controller.finishIdentityChange()
        XCTAssertTrue(controller.store.messages.isEmpty)
        for item in row.attachments {
            do {
                _ = try await controller.attachmentData(messageId: nil, attachment: item)
                XCTFail("Данные прежнего диалога остались доступны")
            } catch MeerBotError.invalidResponse {}
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testPreviewInvalidatesImageCacheAfterDeviceChange() async throws {
        let controller = makeController()
        let item = Attachment(mediaId: "A", kind: "image", mime: "image/png", fileName: nil, size: 1)
        let path = "/api/v1/mobile/media/17/A"
        stubRegister()
        StubURLProtocol.enqueue(path: path, StubResponse(chunks: [Data([1])]), StubResponse(chunks: [Data([2])]))
        for _ in 0..<2 {
            let data = try await controller.attachmentData(messageId: 17, attachment: item)
            XCTAssertEqual(data, Data([1]))
        }
        XCTAssertEqual(StubURLProtocol.requests(path: path).count, 1)
        controller.store.resetForDeviceChange()
        let other = try await controller.attachmentData(messageId: 17, attachment: item)
        XCTAssertEqual(other, Data([2]))
        XCTAssertEqual(StubURLProtocol.requests(path: path).count, 2)
    }

    func testPreviewDropsInFlightResponseOnIdentityChange() async throws {
        let controller = makeController()
        let item = Attachment(mediaId: "B", kind: "document", mime: "text/plain", fileName: nil, size: 1)
        let path = "/api/v1/mobile/media/18/B"
        let gate = StubGate()
        defer { gate.open() }
        stubRegister()
        StubURLProtocol.enqueue(path: path, StubResponse(chunks: [Data([1])], gate: gate))
        let first = Task { try await controller.attachmentData(messageId: 18, attachment: item) }
        try await waitUntil("запроса вложения") { StubURLProtocol.requests(path: path).count == 1 }
        controller.resetForIdentityChange()
        gate.open()
        do {
            _ = try await first.value
            XCTFail("Ответ старого запроса дошёл в новый диалог")
        } catch is CancellationError {}
    }

    func testPreviewRejectsMissingMessageAndEmptyResponseAndRetriesAfterFailure() async throws {
        let controller = makeController()
        let item = Attachment(mediaId: "C", kind: "image", mime: "image/png", fileName: nil, size: 1)
        do {
            _ = try await controller.attachmentData(messageId: nil, attachment: item)
            XCTFail("Без ID серверного сообщения запрос недопустим")
        } catch MeerBotError.invalidResponse {}
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        let path = "/api/v1/mobile/media/19/C"
        stubRegister()
        StubURLProtocol.enqueue(path: path, StubResponse(), StubResponse(chunks: [Data([3])]))
        do {
            _ = try await controller.attachmentData(messageId: 19, attachment: item)
            XCTFail("Пустой ответ не является превью")
        } catch MeerBotError.invalidResponse {}
        let data = try await controller.attachmentData(messageId: 19, attachment: item)
        XCTAssertEqual(data, Data([3]))
        XCTAssertEqual(StubURLProtocol.requests(path: path).count, 2)
    }
}
