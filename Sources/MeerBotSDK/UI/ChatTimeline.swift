// MeerBot iOS SDK — чистая логика ленты штатного экрана: плашки смены собеседника и
// отметка доставки своего сообщения. Без SwiftUI, чтобы покрываться `swift test` на хосте.

import Foundation

/// Кто сейчас отвечает в ленте — по нему рисуется плашка смены собеседника.
enum ChatHandler: Equatable {
    case assistant, manager
}

/// Отметка своего сообщения. `nil` — не своё сообщение или отправка не удалась: под пузырём
/// там своя строка повтора, отметка доставки была бы неправдой.
enum OwnMessageStatus: Equatable {
    /// Ещё в пути: сервер не вернул id.
    case sending
    /// Сервер принял (`serverId != nil`).
    case delivered
    /// Прочитано поддержкой (`readBySupport`).
    case read

    static func of(_ message: ChatMessage) -> OwnMessageStatus? {
        guard message.role == "user", message.routingEvent == nil, !message.failed else { return nil }
        guard message.serverId != nil else { return .sending }
        return message.readBySupport ? .read : .delivered
    }
}

/// Лента штатного экрана: сообщения + плашки «Менеджер подключён» / «Снова на связи бот».
///
/// Источники плашки по убыванию надёжности:
/// 1. серверный маркер `routingEvent` (история и SSE `routing_event`) — рисуется всегда;
/// 2. смена автора ответа (`author` ai ↔ manager) — только если маркер эту смену не показал;
/// 3. живая смена `mode` без ответа: переход в `human` — плашка в конце ленты, возврат в `ai`
///    после менеджера — плашка «снова ассистент» в конце. Маркер, пришедший позже опросом,
///    её заменяет: после него текущий собеседник уже совпадает, и вычисленная плашка уходит.
///
/// Режим чата относится только к концу ленты; для истории учитываются маркеры и авторы.
struct ChatTimeline: Equatable {
    /// Место живого подключения менеджера, замеченного, пока экран открыт. Нужно, если
    /// менеджер вернул чат ассистенту, не написав ни слова, а серверного маркера нет.
    /// `after == nil` — подключение до первой строки ленты.
    struct Join: Equatable {
        let after: String?
    }

    enum Row: Identifiable, Equatable {
        case message(ChatMessage)
        case notice(id: String, kind: ChatHandler)

        var id: String {
            switch self {
            case let .message(message): return message.id
            case let .notice(id, _): return id
            }
        }
    }

    static let liveManagerId = "meerbot-live-manager"
    static let liveAssistantId = "meerbot-live-assistant"
    static func beforeId(_ messageId: String) -> String { "meerbot-before-\(messageId)" }

    let rows: [Row]
    /// Скрытые служебные ответы (`isBotReturnNotice`), прочтение которых засчитывает строка
    /// с этим id: пузыря нет, но счётчик непрочитанного должен сойтись.
    let hiddenReceipts: [String: [ChatMessage]]
    /// Живое подключение менеджера, вычисленное в этой ленте (`mode == .human` без маркера и
    /// без ответа менеджера в хвосте). Экран запоминает его, пока открыт (`observedJoin`).
    let liveJoin: Join?
    var lastId: String? { rows.last?.id }

    init(messages: [ChatMessage], mode: ChatMode, hasOlder: Bool, observedJoin: Join? = nil) {
        // Неполная страница может начаться посреди разговора с менеджером: первому ответу
        // плашку не ставим — неизвестно, кто отвечал до границы.
        var previous: ChatHandler? = hasOlder ? nil : .assistant
        var rows: [Row] = []
        var hiddenReceipts: [String: [ChatMessage]] = [:]
        var unattached: [ChatMessage] = []
        func append(_ row: Row) {
            rows.append(row)
            if !unattached.isEmpty {
                hiddenReceipts[row.id, default: []] += unattached
                unattached = []
            }
        }
        /// Одна смена — одна плашка: соседняя строка уже показала тот же переход.
        func lastNotice(is kind: ChatHandler) -> Bool {
            if case let .notice(_, last)? = rows.last { return last == kind }
            return false
        }

        // Запомненное подключение не восстанавливаем, если после него есть серверный маркер:
        // сервер сам показал эту смену, вторая плашка была бы дублем.
        let restorable: Join? = observedJoin.flatMap { join in
            let start: Int
            if let after = join.after {
                guard let index = messages.firstIndex(where: { $0.id == after }) else { return nil }
                start = index + 1
            } else {
                start = 0
            }
            return messages[start...].contains(where: { $0.routingEvent != nil }) ? nil : join
        }
        func restoreJoin(after id: String?) {
            guard mode == .ai, let restorable, restorable.after == id, previous != .manager else { return }
            append(.notice(id: Self.liveManagerId, kind: .manager))
            previous = .manager
        }

        restoreJoin(after: nil)
        for message in messages {
            // Заготовка ответа ассистента (ещё ни слова) вне режима ИИ не показывается: ответит
            // человек, точки «ассистент печатает» были бы неправдой. На смену не влияет.
            if message.isEmptyAssistantDraft && mode != .ai { continue }
            if let event = message.routingEvent {
                let kind: ChatHandler = event == .managerJoined ? .manager : .assistant
                if !lastNotice(is: kind) { append(.notice(id: message.id, kind: kind)) }
                previous = kind
            } else if message.isBotReturnNotice {
                // Старый служебный ответ «…снова на связи AI-ассистент…»: пузырь не показываем.
                // Плашка — только если перед ним был менеджер (или неизвестно, кто был, — граница
                // страницы) и соседний маркер `ai_resumed` её ещё не показал.
                if previous != .assistant && !lastNotice(is: .assistant) {
                    append(.notice(id: message.id, kind: .assistant))
                    if message.acceptsReceipt { hiddenReceipts[message.id, default: []].append(message) }
                } else if message.acceptsReceipt {
                    if let last = rows.last { hiddenReceipts[last.id, default: []].append(message) }
                    else { unattached.append(message) }
                }
                previous = .assistant
            } else {
                if message.role == "assistant" {
                    let current: ChatHandler = message.author == "manager" ? .manager : .assistant
                    if let previous, previous != current {
                        append(.notice(id: Self.beforeId(message.id), kind: current))
                    }
                    previous = current
                }
                append(.message(message))
            }
            restoreJoin(after: message.id)
        }

        let live = mode == .human && previous != .manager ? Join(after: rows.last?.id) : nil
        if live != nil {
            append(.notice(id: Self.liveManagerId, kind: .manager))
        } else if mode == .ai && previous == .manager {
            append(.notice(id: Self.liveAssistantId, kind: .assistant))
        }
        self.liveJoin = live
        self.rows = rows
        self.hiddenReceipts = hiddenReceipts
    }
}

extension ChatMessage {
    /// Старые тексты, полностью заменяющие ответ плашкой возврата бота (порт `isBotReturnNotice`
    /// эталонного приложения). Мобильный API писал /close и тайм-аут менеджера обычными ответами,
    /// поток мог подписать их безымянным менеджером. Второй текст сервер пишет и сейчас
    /// (`client-no-reply.ts`). Только точный текст без вложений, кнопок и действий.
    static let botReturnNotices: Set<String> = [
        "Разговор с менеджером завершён — снова на связи AI-ассистент. Если появятся вопросы, пишите.",
        "Менеджер давно не отвечал — снова на связи AI-ассистент. Если нужен человек, напишите «позови человека».",
    ]

    var isBotReturnNotice: Bool {
        role == "assistant" && routingEvent == nil && authorName == nil && !streaming && !failed
            && attachments.isEmpty && buttons.isEmpty && actions.isEmpty
            && Self.botReturnNotices.contains(content.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Пустая заготовка потокового ответа: ни текста, ни вложений, ни действий.
    var isEmptyAssistantDraft: Bool {
        role == "assistant" && streaming && content.isEmpty && attachments.isEmpty && actions.isEmpty
    }
}
