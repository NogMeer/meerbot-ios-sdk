import XCTest
@testable import MeerBotSDK

@MainActor
final class ChatTimelineTests: XCTestCase {
    private let bot = ChatMessage(id: "a", role: "assistant", author: "ai", content: "A")
    private let human = ChatMessage(id: "b", role: "assistant", author: "manager", authorName: "Анна", content: "B")
    private let user = ChatMessage(id: "c", role: "user", content: "C")
    private let broadcast = ChatMessage(id: "d", role: "system", author: "system", content: "D")
    private let draft = ChatMessage(id: "typing", role: "assistant", author: "ai", content: "", streaming: true)

    private func marker(_ id: String, _ event: ChatRoutingEvent, serverId: Int = 100) -> ChatMessage {
        ChatMessage(id: id, serverId: serverId, role: "system", author: "system", content: "server label", routingEvent: event)
    }

    /// Строки ленты в читаемом виде: id сообщения или «manager»/«bot» для плашки.
    private func rows(_ messages: [ChatMessage], _ mode: ChatMode, hasOlder: Bool = false,
                      observedJoin: ChatTimeline.Join? = nil) -> [String] {
        let rows = ChatTimeline(messages: messages, mode: mode, hasOlder: hasOlder, observedJoin: observedJoin).rows
        XCTAssertEqual(rows.count, Set(rows.map(\.id)).count, "id строк ленты должны быть уникальны")
        return rows.map { row in
            switch row {
            case let .message(message): return message.id
            case .notice(_, .manager): return "manager"
            case .notice(_, .assistant): return "bot"
            }
        }
    }

    func testBothDirectionsAndPageBoundary() {
        let messages = [
            bot, human, user, broadcast,
            ChatMessage(id: "e", role: "assistant", author: "manager", content: "E"),
            ChatMessage(id: "f", role: "assistant", author: "ai", content: "F"),
            ChatMessage(id: "g", role: "assistant", author: "manager", content: "G"),
        ]
        XCTAssertEqual(rows(messages, .human), ["a", "manager", "b", "c", "d", "e", "bot", "f", "manager", "g"])
        // Страница начинается с ответа менеджера, выше есть ещё — неизвестно, кто был до него.
        XCTAssertEqual(rows(Array(messages.dropFirst()), .closed, hasOlder: true),
                       ["b", "c", "d", "e", "bot", "f", "manager", "g"])
        // Полная история с самого начала: до первого ответа менеджера отвечал ассистент.
        XCTAssertEqual(rows([human], .closed), ["manager", "b"])
        XCTAssertEqual(rows([bot], .ai), ["a"])
        XCTAssertEqual(rows([], .ai), [])
        XCTAssertEqual(rows([user], .ai), ["c"])
    }

    func testLiveSwitchBeforeAndAfterReply() {
        XCTAssertEqual(rows([user, draft], .ai), ["c", "typing"])
        // Ждём человека: заготовка ассистента скрыта, плашки ещё нет — подключения не было.
        XCTAssertEqual(rows([user, draft], .pendingEscalation), ["c"])
        XCTAssertEqual(rows([user, draft], .human), ["c", "manager"])
        XCTAssertEqual(rows([user, draft, human], .human), ["c", "manager", "b"])
        XCTAssertEqual(rows([human], .ai), ["manager", "b", "bot"])
        XCTAssertEqual(rows([human, draft], .ai), ["manager", "b", "bot", "typing"])
        XCTAssertEqual(rows([human, bot], .ai), ["manager", "b", "bot", "a"])
        XCTAssertEqual(rows([human], .closed), ["manager", "b"])
        XCTAssertEqual(rows([human], .pendingEscalation), ["manager", "b"])
    }

    /// Плашка перед заготовкой не меняет id, когда заготовка становится ответом: лента не
    /// перерисовывает её и не прыгает.
    func testNoticeIdStableWhileStreaming() {
        let streaming = ChatMessage(id: "typing", role: "assistant", author: "ai", content: "Отв", streaming: true)
        var done = streaming
        done.streaming = false
        let before = ChatTimeline(messages: [human, streaming], mode: .ai, hasOlder: false).rows.map(\.id)
        let after = ChatTimeline(messages: [human, done], mode: .ai, hasOlder: false).rows.map(\.id)
        XCTAssertEqual(before, after)
        XCTAssertEqual(before[2], ChatTimeline.beforeId("typing"))
    }

    /// Серверные маркеры рисуются всегда и гасят вычисленную плашку той же смены.
    func testServerMarkersAreNotDuplicated() {
        let joined = marker("m1", .managerJoined, serverId: 10)
        let resumed = marker("m2", .aiResumed, serverId: 20)
        XCTAssertEqual(rows([bot, user, joined, human], .human), ["a", "c", "manager", "b"])
        XCTAssertEqual(rows([bot, user, joined], .human), ["a", "c", "manager"])
        XCTAssertEqual(rows([bot, joined, human, resumed], .ai), ["a", "manager", "b", "bot"])
        XCTAssertEqual(rows([bot, joined, human, resumed, bot2], .ai), ["a", "manager", "b", "bot", "a2"])
        // Менеджер ушёл молча: маркеры без ответа между ними.
        XCTAssertEqual(rows([bot, joined, resumed], .ai), ["a", "manager", "bot"])
        // Маркер на границе неполной страницы задаёт собеседника для следующих ответов.
        XCTAssertEqual(rows([joined, human], .human, hasOlder: true), ["manager", "b"])
        // Маркер id — id самой строки: его узнаёт прокрутка и дедупликация по serverId.
        let timeline = ChatTimeline(messages: [bot, joined], mode: .human, hasOlder: false)
        XCTAssertEqual(timeline.rows.last?.id, "m1")
        XCTAssertNil(timeline.liveJoin)
    }

    private var bot2: ChatMessage { ChatMessage(id: "a2", role: "assistant", author: "ai", content: "A2") }

    func testObservedManagerCanHandBackWithoutWriting() {
        let messages = [bot, user]
        let joined = ChatTimeline(messages: messages, mode: .human, hasOlder: false)
        XCTAssertEqual(joined.liveJoin, ChatTimeline.Join(after: "c"))
        let reply = ChatMessage(id: "e", role: "assistant", author: "ai", content: "E")
        XCTAssertEqual(rows(messages, .ai, observedJoin: joined.liveJoin), ["a", "c", "manager", "bot"])
        XCTAssertEqual(rows(messages + [reply], .ai, observedJoin: joined.liveJoin), ["a", "c", "manager", "bot", "e"])
        XCTAssertEqual(rows(messages + [human, reply], .ai, observedJoin: joined.liveJoin),
                       ["a", "c", "manager", "b", "bot", "e"])
        // Строки подключения нет в ленте (сменился пользователь) — восстанавливать некуда.
        XCTAssertEqual(rows([bot], .ai, observedJoin: joined.liveJoin), ["a"])
        // Подключение до первой строки.
        XCTAssertEqual(rows([], .ai, observedJoin: ChatTimeline.Join(after: nil)), ["manager", "bot"])
    }

    /// Запомненное подключение не дублирует серверный маркер, пришедший опросом позже.
    func testObservedJoinYieldsToLaterMarker() {
        let observed = ChatTimeline.Join(after: "c")
        let joined = marker("m1", .managerJoined, serverId: 10)
        let resumed = marker("m2", .aiResumed, serverId: 20)
        XCTAssertEqual(rows([bot, user, joined, resumed], .ai, observedJoin: observed), ["a", "c", "manager", "bot"])
        XCTAssertEqual(rows([bot, user, resumed], .ai, observedJoin: observed), ["a", "c", "bot"])
    }

    private static let closedNotice =
        "Разговор с менеджером завершён — снова на связи AI-ассистент. Если появятся вопросы, пишите."
    private static let timeoutNotice =
        "Менеджер давно не отвечал — снова на связи AI-ассистент. Если нужен человек, напишите «позови человека»."

    /// Оба старых служебных текста после менеджера — плашка возврата бота вместо пузыря,
    /// в том числе безымянный «менеджер» из потока и текст с пробелами по краям.
    func testBotReturnNoticeBecomesPill() {
        for text in [Self.closedNotice, Self.timeoutNotice] {
            let notice = ChatMessage(id: "n", serverId: 30, role: "assistant", author: "ai", content: "  \(text)\n")
            XCTAssertEqual(rows([human, notice, user, bot], .ai), ["manager", "b", "bot", "c", "a"])
            let timeline = ChatTimeline(messages: [human, notice], mode: .ai, hasOlder: false)
            XCTAssertEqual(timeline.rows.last?.id, "n", "плашка берёт id скрытого ответа")
            let unnamed = ChatMessage(id: "n", role: "assistant", author: "manager", content: text)
            XCTAssertEqual(rows([human, unnamed], .ai), ["manager", "b", "bot"])
            // Граница неполной страницы: кто был до — неизвестно, сам текст говорит о менеджере.
            XCTAssertEqual(rows([unnamed], .ai, hasOlder: true), ["bot"])
        }
    }

    /// Менеджера перед служебным текстом не было — ни пузыря, ни плашки.
    func testBotReturnNoticeWithoutManagerIsHidden() {
        let notice = ChatMessage(id: "n", serverId: 30, role: "assistant", author: "ai", content: Self.timeoutNotice)
        XCTAssertEqual(rows([notice], .ai), [])
        XCTAssertEqual(rows([bot, user, notice], .ai), ["a", "c"])
        // Прочтение скрытого ответа засчитывает соседняя строка — счётчик непрочитанного сходится.
        let timeline = ChatTimeline(messages: [bot, user, notice], mode: .ai, hasOlder: false)
        XCTAssertEqual(timeline.hiddenReceipts["c"]?.map(\.id), ["n"])
    }

    /// Одна смена — одна плашка: маркер `ai_resumed` рядом со служебным текстом в любом порядке.
    func testBotReturnNoticeDedupsWithMarker() {
        let joined = marker("m1", .managerJoined, serverId: 10)
        let resumed = marker("m2", .aiResumed, serverId: 40)
        let notice = ChatMessage(id: "n", serverId: 30, role: "assistant", author: "ai", content: Self.closedNotice)
        XCTAssertEqual(rows([joined, human, resumed, notice, bot], .ai), ["manager", "b", "bot", "a"])
        XCTAssertEqual(rows([joined, human, notice, resumed, bot], .ai), ["manager", "b", "bot", "a"])
        let timeline = ChatTimeline(messages: [joined, human, resumed, notice], mode: .ai, hasOlder: false)
        XCTAssertEqual(timeline.rows.last?.id, "m2")
        XCTAssertEqual(timeline.hiddenReceipts["m2"]?.map(\.id), ["n"])
    }

    /// Только точный текст без вложений, кнопок, подписи и не в процессе генерации.
    func testOnlyExactNoticeIsReplaced() {
        let file = Attachment(mediaId: "f", kind: "document", mime: "text/plain", fileName: "logs.txt", size: 10)
        let variants = [
            ChatMessage(id: "x", role: "assistant", author: "ai", content: Self.closedNotice, attachments: [file]),
            ChatMessage(id: "x", role: "assistant", author: "manager", authorName: "Анна", content: Self.closedNotice),
            ChatMessage(id: "x", role: "assistant", author: "ai", content: Self.closedNotice, streaming: true),
            ChatMessage(id: "x", role: "assistant", author: "ai", content: Self.closedNotice + " Ещё вопрос?"),
            ChatMessage(id: "x", role: "user", content: Self.closedNotice),
            ChatMessage(id: "x", role: "system", author: "system", content: Self.closedNotice),
        ]
        for message in variants {
            XCTAssertFalse(message.isBotReturnNotice, message.content)
            XCTAssertTrue(rows([message], .ai).contains("x"))
        }
    }

    func testOwnMessageStatus() {
        XCTAssertEqual(OwnMessageStatus.of(ChatMessage(role: "user", content: "C")), .sending)
        XCTAssertEqual(OwnMessageStatus.of(ChatMessage(serverId: 7, role: "user", content: "C")), .delivered)
        XCTAssertEqual(OwnMessageStatus.of(ChatMessage(serverId: 7, role: "user", content: "C", readBySupport: true)), .read)
        // Вложение без текста — та же отметка.
        let photo = Attachment(mediaId: "", kind: "image", mime: "image/jpeg", fileName: "p.jpg", size: 10)
        XCTAssertEqual(OwnMessageStatus.of(ChatMessage(role: "user", content: "", attachments: [photo])), .sending)
        XCTAssertNil(OwnMessageStatus.of(ChatMessage(role: "user", content: "C", failed: true)))
        XCTAssertNil(OwnMessageStatus.of(ChatMessage(serverId: 7, role: "user", content: "C", failed: true, readBySupport: true)))
        XCTAssertNil(OwnMessageStatus.of(human))
        XCTAssertNil(OwnMessageStatus.of(bot))
        XCTAssertNil(OwnMessageStatus.of(broadcast))
    }

    func testStringsFollowLocale() {
        let ru = Locale(identifier: "ru_RU")
        let en = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        XCTAssertEqual(ChatStrings.handoff(.manager, locale: ru), "Менеджер подключён")
        XCTAssertEqual(ChatStrings.handoff(.assistant, locale: ru), "Снова на связи бот")
        XCTAssertEqual(ChatStrings.handoff(.manager, locale: en), "A manager has joined")
        XCTAssertEqual(ChatStrings.handoff(.assistant, locale: de), "The bot is back")
        XCTAssertEqual(ChatStrings.status(.sending, locale: ru), "Отправляется")
        XCTAssertEqual(ChatStrings.status(.delivered, locale: ru), "Доставлено")
        XCTAssertEqual(ChatStrings.status(.read, locale: ru), "Прочитано")
        XCTAssertEqual(ChatStrings.status(.read, locale: en), "Read")
    }
}
