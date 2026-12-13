// Разбор SSE: границы событий, склейка многострочных data, устойчивость к произвольной
// нарезке сетевых чанков (включая разрыв UTF-8 посреди символа).

import XCTest
@testable import MeerBotSDK

final class SSEParserTests: XCTestCase {

    private func feed(_ parser: SSEParser, _ text: String) -> [SSEEvent] {
        parser.feed(Data(text.utf8))
    }

    func testРазбираетСобытиеСИменемИТелом() {
        let parser = SSEParser()
        let events = feed(parser, "event: meta\ndata: {\"conversationId\":42,\"mode\":\"ai\"}\n\n")
        XCTAssertEqual(events, [SSEEvent(name: "meta", data: "{\"conversationId\":42,\"mode\":\"ai\"}")])
    }

    func testСобытиеБезИмениПолучаетИмяMessage() {
        let parser = SSEParser()
        let events = feed(parser, "data: {\"choices\":[]}\n\n")
        XCTAssertEqual(events.first?.name, "message")
    }

    func testНесколькоСобытийВОдномЧанке() {
        let parser = SSEParser()
        let events = feed(parser, "event: heartbeat\ndata: {}\n\ndata: [DONE]\n\n")
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].name, "heartbeat")
        XCTAssertEqual(events[1].data, "[DONE]")
    }

    func testСобытиеРазрезанноеМеждуЧанкамиСобираетсяЦеликом() {
        let parser = SSEParser()
        XCTAssertTrue(feed(parser, "event: me").isEmpty)
        XCTAssertTrue(feed(parser, "ta\ndata: {\"conversa").isEmpty)
        XCTAssertTrue(feed(parser, "tionId\":7}\n").isEmpty, "одиночный \\n — ещё не граница события")
        let events = feed(parser, "\n")
        XCTAssertEqual(events, [SSEEvent(name: "meta", data: "{\"conversationId\":7}")])
    }

    /// Регрессия: посимвольное декодирование чанков теряло кириллицу, если TCP-граница
    /// проходила посреди двухбайтового символа.
    func testРазрывUTF8ПосредиСимволаНеТеряетТекст() {
        let parser = SSEParser()
        let payload = Data("data: {\"text\":\"Привет, как дела?\"}\n\n".utf8)
        var collected: [SSEEvent] = []
        // Режем по одному байту — худший случай для любой построчной сборки.
        for index in payload.indices {
            collected += parser.feed(payload.subdata(in: index ..< payload.index(after: index)))
        }
        XCTAssertEqual(collected.first?.data, "{\"text\":\"Привет, как дела?\"}")
    }

    func testМногострочныйDataСклеиваетсяЧерезПереводСтроки() {
        let parser = SSEParser()
        let events = feed(parser, "data: первая\ndata: вторая\n\n")
        XCTAssertEqual(events.first?.data, "первая\nвторая")
    }

    func testКомментарииИПустыеСтрокиИгнорируются() {
        let parser = SSEParser()
        let events = feed(parser, ": keep-alive\nevent: heartbeat\ndata: {}\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.name, "heartbeat")
    }

    func testПоддерживаетсяРазделительCRLF() {
        let parser = SSEParser()
        let events = feed(parser, "event: done\r\ndata: [DONE]\r\n\r\n")
        XCTAssertEqual(events, [SSEEvent(name: "done", data: "[DONE]")])
    }

    func testFlushОтдаётПоследнийБлокБезЗавершающейПустойСтроки() {
        let parser = SSEParser()
        XCTAssertTrue(feed(parser, "event: error\ndata: {\"code\":\"ai_unavailable\"}").isEmpty)
        XCTAssertEqual(parser.flush().first?.name, "error")
        XCTAssertTrue(parser.flush().isEmpty, "повторный flush пуст")
    }

    func testБуферНеРастётБесконечноНаПотокеБезРазделителей() {
        let parser = SSEParser(maxBufferBytes: 64)
        XCTAssertTrue(parser.feed(Data(repeating: 0x41, count: 4096)).isEmpty)
        // Мусор отброшен — следующее корректное событие разбирается как обычно.
        XCTAssertEqual(feed(parser, "event: heartbeat\ndata: {}\n\n").first?.name, "heartbeat")
    }

    // MARK: Отображение в типизированные события

    func testЧанкГенерацииПревращаетсяВДельтуТекста() {
        let sse = SSEEvent(name: "message", data: "{\"choices\":[{\"delta\":{\"content\":\"Здрав\"}}]}")
        XCTAssertEqual(ChatStreamEvent.from(sse), .contentDelta("Здрав"))
    }

    func testПустойЧанкПропускается() {
        let sse = SSEEvent(name: "message", data: "{\"choices\":[{\"delta\":{}}]}")
        XCTAssertNil(ChatStreamEvent.from(sse))
    }

    func testDoneРаспознаётсяДоРазбораJSON() {
        XCTAssertEqual(ChatStreamEvent.from(SSEEvent(name: "message", data: "[DONE]")), .done)
    }

    func testMetaНесётIdДиалогаИРежим() {
        let sse = SSEEvent(name: "meta", data: "{\"conversationId\":15,\"mode\":\"pending_escalation\"}")
        XCTAssertEqual(ChatStreamEvent.from(sse), .meta(conversationId: 15, mode: .pendingEscalation))
    }

    func testОтветМенеджера() {
        let sse = SSEEvent(
            name: "manager_message",
            data: "{\"messageId\":88,\"text\":\"Уже смотрю\",\"authorName\":\"Марат\"}"
        )
        XCTAssertEqual(
            ChatStreamEvent.from(sse),
            .managerMessage(ManagerMessage(messageId: 88, text: "Уже смотрю", authorName: "Марат"))
        )
    }

    /// Рассылка бэкенда приложения: `role: "system"` и кнопки-ссылки (https и своя схема).
    func testРассылкаСКнопками() throws {
        let sse = SSEEvent(
            name: "manager_message",
            data: "{\"messageId\":90,\"role\":\"system\",\"text\":\"Подписка продлена\",\"authorName\":null,"
                + "\"buttons\":[{\"text\":\"Открыть\",\"url\":\"myapp://subscription\"},"
                + "{\"text\":\"Сайт\",\"url\":\"https://example.com/plan\"}]}"
        )
        guard case let .managerMessage(message)? = ChatStreamEvent.from(sse) else {
            return XCTFail("ожидался manager_message")
        }
        XCTAssertTrue(message.isBroadcast)
        XCTAssertEqual(message.role, "system")
        XCTAssertNil(message.authorName)
        XCTAssertEqual(message.buttons.map(\.text), ["Открыть", "Сайт"])
        XCTAssertEqual(message.buttons.map(\.url.absoluteString), ["myapp://subscription", "https://example.com/plan"])
        XCTAssertEqual(message.buttons.map(\.id), [0, 1])
    }

    /// Без поля `role` (старый сервер) — реплика оператора, кнопок нет.
    func testОтветМенеджераБезRoleНеРассылка() throws {
        let sse = SSEEvent(name: "manager_message", data: "{\"messageId\":1,\"text\":\"да\"}")
        guard case let .managerMessage(message)? = ChatStreamEvent.from(sse) else {
            return XCTFail("ожидался manager_message")
        }
        XCTAssertFalse(message.isBroadcast)
        XCTAssertTrue(message.buttons.isEmpty)
    }

    /// Кнопка без текста или без схемы в ссылке пропускается; больше шести — обрезается.
    func testНевалидныеКнопкиПропускаютсяИЛишниеОбрезаются() {
        let buttons = MessageButton.parse([
            ["text": "", "url": "https://a.example"],
            ["text": "Без схемы", "url": "example.com"],
            ["text": "Без ссылки"],
            ["text": "1", "url": "https://a.example/1"],
            ["text": "2", "url": "https://a.example/2"],
            ["text": "3", "url": "myapp://3"],
            ["text": "4", "url": "https://a.example/4"],
            ["text": "5", "url": "https://a.example/5"],
            ["text": "6", "url": "https://a.example/6"],
            ["text": "7", "url": "https://a.example/7"],
        ])
        XCTAssertEqual(buttons.map(\.text), ["1", "2", "3", "4", "5", "6"])
        XCTAssertEqual(buttons.map(\.id), [0, 1, 2, 3, 4, 5])
    }

    func testОшибкаСервера() {
        let sse = SSEEvent(name: "error", data: "{\"code\":\"ai_unavailable\",\"message\":\"AI down\"}")
        XCTAssertEqual(ChatStreamEvent.from(sse), .serverError(code: "ai_unavailable", message: "AI down"))
    }

    func testНеизвестноеСобытиеНеЛомаетКлиента() {
        let sse = SSEEvent(name: "quantum_flux", data: "{}")
        XCTAssertEqual(ChatStreamEvent.from(sse), .unknown(name: "quantum_flux"))
    }

    // MARK: - Подтверждение приёма (`clientMessageId`)

    func testMetaСIdДаётПодтверждениеПриёма() {
        let sse = SSEEvent(
            name: "meta",
            data: """
            {"conversationId":15,"mode":"ai","clientMessageId":"f7c1f0c2-0000-4000-8000-000000000001",\
            "userMessageId":501,"replayed":true}
            """
        )

        XCTAssertEqual(
            ChatStreamEvent.acceptance(from: sse),
            StreamAcceptance(
                clientMessageId: "f7c1f0c2-0000-4000-8000-000000000001",
                userMessageId: 501,
                replayed: true
            )
        )
        // Публичное событие из того же кадра не меняется: хосты, разбирающие поток сами,
        // продолжают видеть прежний `meta`.
        XCTAssertEqual(ChatStreamEvent.from(sse), .meta(conversationId: 15, mode: .ai))
    }

    func testReplayedПоУмолчаниюFalse() {
        let sse = SSEEvent(
            name: "meta",
            data: "{\"conversationId\":1,\"mode\":\"ai\",\"clientMessageId\":\"abc\",\"userMessageId\":7}"
        )
        XCTAssertEqual(ChatStreamEvent.acceptance(from: sse)?.replayed, false)
    }

    /// Старый сервер (или запрос без id) полей не присылает: подтверждения нет, и экран
    /// остаётся на сопоставлении по тексту.
    func testMetaБезПолейПодтверждениемНеСтановится() {
        let sse = SSEEvent(name: "meta", data: "{\"conversationId\":15,\"mode\":\"ai\"}")
        XCTAssertNil(ChatStreamEvent.acceptance(from: sse))
    }

    func testПустойИлиНечисловойIdПодтверждениемНеСтановится() {
        let empty = SSEEvent(
            name: "meta",
            data: "{\"clientMessageId\":\"\",\"userMessageId\":7}"
        )
        XCTAssertNil(ChatStreamEvent.acceptance(from: empty))

        let notANumber = SSEEvent(
            name: "meta",
            data: "{\"clientMessageId\":\"abc\",\"userMessageId\":\"7\"}"
        )
        XCTAssertNil(ChatStreamEvent.acceptance(from: notANumber), "id сообщения — число, а не строка")
    }

    /// Те же поля в другом кадре подтверждением не считаются: приём подтверждает только `meta`.
    func testПодтверждениеЧитаетсяТолькоИзMeta() {
        let sse = SSEEvent(
            name: "manager_message",
            data: "{\"clientMessageId\":\"abc\",\"userMessageId\":7,\"text\":\"я тут\"}"
        )
        XCTAssertNil(ChatStreamEvent.acceptance(from: sse))
    }
}
