// MeerBot iOS SDK — типизированные события чат-стрима.
//
// Соответствие событий бэкенду — `src/app/api/v1/mobile/chat/stream/route.ts`. Форма кадров
// намеренно совпадает с виджетной (`/api/v1/widget/chat/stream`), поэтому парсер один:
//   event: meta                 → {conversationId, mode}; если запрос нёс `clientMessageId`, ещё
//                                 {clientMessageId, userMessageId, replayed} — сервер записал
//                                 сообщение (или узнал повтор) ДО ответа. Публичный `.meta`
//                                 этих полей не несёт: их читает `acceptance(from:)`
//   (без event)                 → OpenAI-совместимый чанк {choices:[{delta:{content}}]}; чанк
//                                 с пустой `delta` и `finish_reason` (так кончается повтор
//                                 ответа) полезной нагрузки не несёт и пропускается
//   data: [DONE]                → генерация AI завершена
//   event: manager_message      → {messageId, role, text, authorName, createdAt, attachments?,
//                                 buttons?}; `role: "system"` — рассылка бэкенда приложения
//                                 (`POST /api/v1/mobile/outbound`), а не реплика оператора
//   event: routing_event        → строка истории с routingEvent: manager_joined или ai_resumed
//   event: escalation           → {triggered, reason} — позвали человека (модель, просьба
//                                 пользователя или обещание в ответе). Шлётся, если у
//                                 приложения включена эскалация в инбокс или в Telegram;
//                                 SDK переключает `mode` в `pendingEscalation`
//   event: forwarded_to_manager → {mode} — диалог ведёт менеджер, модель не звалась
//   event: heartbeat            → {} каждые 15 с
//   event: error                → {code, message}
//   event: timeout              → достигнут max lifetime (30 мин)
//   event: shutdown             → плановый рестарт сервера, НЕ сетевой сбой
//
// Разбирается, но мобильным каналом СЕГОДНЯ не шлётся — оставлено, потому что стоит дешевле
// молчаливого пропуска, если появится:
//   event: usage                → квота кабинетного хелп-виджета, мобильному не адресована.

import Foundation

/// Ответ менеджера, пришедший в открытый стрим.
public struct ManagerMessage: Equatable, Sendable {
    public let messageId: Int
    public let text: String
    public let authorName: String?
    /// Вложения ответа менеджера. Раздаются по `messageId` (см. `Attachment`). Пусто —
    /// вложений нет либо сервер старый (поля не шлёт).
    public var attachments: [Attachment] = []
    /// `assistant` — реплика оператора; `system` — рассылка бэкенда приложения. Сервер до
    /// рассылок поле слал всегда `assistant`, поэтому отсутствие читается так же.
    public var role: String = "assistant"
    /// Кнопки-ссылки (только у рассылки).
    public var buttons: [MessageButton] = []
    public var actions: [MessageAction] = []
    public var replyTo: MessageQuote?
    public var reaction: String?
    public var managerReaction: String?

    /// Рассылка бэкенда приложения — рисуется служебным сообщением, а не репликой оператора.
    public var isBroadcast: Bool { role == "system" }
    var receiptBroadcast = false
}

public enum ChatStreamEvent: Equatable, Sendable {
    case meta(conversationId: Int, mode: ChatMode)
    case contentDelta(String)
    case done
    case managerMessage(ManagerMessage)
    case escalation(triggered: Bool, reason: String)
    case forwardedToManager(mode: ChatMode)
    case heartbeat
    case serverError(code: String, message: String)
    case timeout
    case shutdown(reason: String)
    /// Событие, которого этот SDK ещё не знает. Не ошибка — сервер расширяем без ломки клиентов.
    case unknown(name: String)
}

/// Сервер принял сообщение, отправленное с `clientMessageId` (см. `ChatStreamEvent.acceptance`).
///
/// Внутреннее: публичный `ChatStreamEvent` не меняется, чтобы не ломать `switch` у хостов,
/// которые разбирают поток сами.
struct StreamAcceptance: Equatable, Sendable {
    let clientMessageId: String
    let userMessageId: Int
    let replayed: Bool
}

/// Событие внутреннего потока (`APIClient.sendMessage(_:clientMessageId:)`): публичные события
/// плюс подтверждение приёма, которое идёт СРАЗУ за своим `meta`.
enum StreamEvent: Equatable, Sendable {
    case event(ChatStreamEvent)
    case accepted(StreamAcceptance)
    case reaction(MessageReactions)
    case routing(HistoryMessage)
}

extension ChatStreamEvent {

    /// Чистое отображение сырого SSE-события в типизированное. `nil` — событие без полезной
    /// нагрузки (пустой чанк, keep-alive), его нужно молча пропустить.
    static func from(_ sse: SSEEvent) -> ChatStreamEvent? {
        if sse.data == "[DONE]" { return .done }

        let json = Self.decodeObject(sse.data)

        switch sse.name {
        case "message":
            // Чанк генерации: {choices:[{delta:{content:"…"}}]}
            guard
                let choices = json?["choices"] as? [[String: Any]],
                let delta = choices.first?["delta"] as? [String: Any],
                let text = delta["content"] as? String,
                !text.isEmpty
            else { return nil }
            return .contentDelta(text)

        case "meta":
            let conversationId = (json?["conversationId"] as? Int) ?? -1
            let mode = ChatMode(rawValue: (json?["mode"] as? String) ?? "") ?? .ai
            return .meta(conversationId: conversationId, mode: mode)

        case "manager_message":
            guard let text = json?["text"] as? String else { return nil }
            let attachments = (json?["attachments"] as? [[String: Any]]).map(Attachment.parse) ?? []
            let buttons = (json?["buttons"] as? [[String: Any]]).map(MessageButton.parse) ?? []
            let reactions = json.flatMap { MessageReactions.parse($0) }
            return .managerMessage(
                ManagerMessage(
                    messageId: (json?["messageId"] as? Int) ?? 0,
                    text: text,
                    authorName: json?["authorName"] as? String,
                    attachments: attachments,
                    role: (json?["role"] as? String) == "system" ? "system" : "assistant",
                    buttons: buttons,
                    actions: MessageAction.parse(json?["buttons"] as? [[String: Any]] ?? []),
                    replyTo: MessageQuote.parse(json?["replyTo"] as? [String: Any]),
                    reaction: reactions?.reaction,
                    managerReaction: reactions?.managerReaction,
                    receiptBroadcast: json?["role"] as? String == "system" &&
                        json?["author"] as? String == "system" && APIClient.outboundFlag(json ?? [:])
                )
            )

        case "escalation":
            return .escalation(
                triggered: (json?["triggered"] as? Bool) ?? true,
                reason: (json?["reason"] as? String) ?? "unknown"
            )

        case "forwarded_to_manager":
            let mode = ChatMode(rawValue: (json?["mode"] as? String) ?? "") ?? .pendingEscalation
            return .forwardedToManager(mode: mode)

        case "heartbeat":
            return .heartbeat

        case "usage":
            // Квота кабинетного хелп-виджета: мобильному клиенту не адресована.
            return .unknown(name: "usage")

        case "error":
            return .serverError(
                code: (json?["code"] as? String) ?? "server_error",
                message: (json?["message"] as? String) ?? "Server error"
            )

        case "timeout":
            return .timeout

        case "shutdown":
            return .shutdown(reason: (json?["reason"] as? String) ?? "server_restart")

        default:
            return .unknown(name: sse.name)
        }
    }

    /// Подтверждение из `meta`: сервер записал сообщение с этим `clientMessageId` под
    /// `userMessageId` (`replayed` — это повтор уже записанного). `nil` — кадр не `meta` или
    /// сервер полей не прислал (старый сервер, запрос без id).
    static func acceptance(from sse: SSEEvent) -> StreamAcceptance? {
        guard
            sse.name == "meta",
            let json = Self.decodeObject(sse.data),
            let clientMessageId = json["clientMessageId"] as? String,
            !clientMessageId.isEmpty,
            let userMessageId = json["userMessageId"] as? Int
        else { return nil }
        return StreamAcceptance(
            clientMessageId: clientMessageId,
            userMessageId: userMessageId,
            replayed: (json["replayed"] as? Bool) ?? false
        )
    }

    static func routing(from sse: SSEEvent) -> HistoryMessage? {
        guard sse.name == "routing_event", let json = decodeObject(sse.data) else { return nil }
        return HistoryMessage.parseRouting(json)
    }

    static func reaction(from sse: SSEEvent) -> MessageReactions? {
        guard sse.name == "reaction", let json = decodeObject(sse.data) else { return nil }
        return MessageReactions.parse(json)
    }

    private static func decodeObject(_ raw: String) -> [String: Any]? {
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
