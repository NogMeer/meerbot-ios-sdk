// MeerBot iOS SDK — HTTP-клиент платформы.
//
// ── Контракт канала `mobile_app` (сверено по коду agentbot-platform на 2026-08-15) ──────
//
// ОДИН ключ `pk_live_*` мобильного приложения и эндпоинты СВОЕГО канала:
//   POST /api/v1/mobile/register     — регистрация устройства → JWT (claim `ch=mobile_app`)
//   POST /api/v1/mobile/chat/stream  — SSE-поток ответа (тело: {message, clientMessageId?,
//                                      uploadIds?}); `message` может быть пустым при uploadIds
//   GET  /api/v1/mobile/messages     — догон истории (?since&limit), несёт attachments
//   POST /api/v1/mobile/upload       — загрузка вложения (multipart `file`) → uploadId
//   GET  /api/v1/mobile/media/<messageId>/<mediaId> — раздача вложения (Bearer, Range)
//
// ── Что изменилось против 0.1.x и почему ────────────────────────────────────────────────
//
//   • Ушли ДВА ключа. 0.1.x возил чат по ключу headless-виджета (`/api/v1/widget/*`), потому
//     что чата в мобильном канале не существовало. Теперь он есть, и JWT из `/mobile/register`
//     принимается им напрямую: канал заявлен claim'ом `ch`, а не подразумевается совпадением
//     чисел в `aud`.
//   • Ушёл `Origin`. Виджетный handshake пинует ключ по домену, и приложению приходилось
//     вписывать `https://<bundleId>` в разрешённые домены кабинета. Мобильные роуты Origin не
//     проверяют вовсе (`verifyWidgetJwt` зовётся без `expect.origin`) — заголовок больше не
//     шлётся и в конфигурации его нет.
//   • Ушёл `conversationId` из тела запроса. Диалог резолвит СЕРВЕР по паре (приложение,
//     устройство) — тот же ключ, что строит `mobileExternalRef`. Клиент его больше не
//     выбирает; наружу id приходит событием `meta` и нужен только чтобы подавить свой же пуш.
//
// ── `deviceToken` — это идентификатор устройства, а не адрес пуша ───────────────────────
//
// Поле обязательное и служит ключом уникальности `(приложение, deviceToken)`, то есть от него
// зависит `MobileDevice.id`, а от него — ТРЕД диалога. Пуши платформа не отправляет вовсе
// (решение владельца; единственный читатель поля — мёртвый `server/lib/mobile/push-service.ts`,
// адресация наружу идёт по `external_user_id` в вебхуке интегратору). Поэтому SDK шлёт сюда
// СТАБИЛЬНЫЙ идентификатор установки, а не APNs-токен:
//   • APNs-токен появляется только после разрешения на уведомления — иначе чат был бы
//     недоступен всем, кто его не дал, включая первый запуск до запроса разрешения;
//   • APNs-токен меняется (переустановка, восстановление из бэкапа, ротация Apple) — смена
//     значения завела бы НОВУЮ строку устройства, то есть новый тред с пустой историей.
// Реальный APNs-токен остаётся у хост-приложения (`MeerBot.shared.pushToken`) и уходит на
// бэкенд интегратора, который и шлёт пуш.

import CryptoKit
import Foundation

// MARK: - Конфигурация

public struct MeerBotConfiguration {
    /// `pk_live_*` мобильного приложения (кабинет → Бот → Каналы → Мобильные приложения).
    /// Ключ публичен по замыслу — он зашит в бинарник; всё, что стоит между ним и платным
    /// вызовом модели, — серверные лимиты и допуск.
    public let apiKey: String
    public let baseURL: URL
    public let sdkVersion: String
    /// Версия хост-приложения для `device.appVersion` в `register`. `nil` — SDK берёт
    /// `CFBundleShortVersionString` из `Bundle.main` сам (см. `DeviceContext`).
    public let appVersion: String?
    /// Сборка хост-приложения для `device.appBuild` в `register`. `nil` — SDK берёт
    /// `CFBundleVersion` из `Bundle.main` сам (см. `DeviceContext`).
    public let appBuild: String?

    public init(
        apiKey: String,
        baseURL: URL = URL(string: MeerBotPlatform.apiBaseUrl)!,
        sdkVersion: String = MeerBotPlatform.version,
        appVersion: String? = nil,
        appBuild: String? = nil
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.sdkVersion = sdkVersion
        self.appVersion = appVersion
        self.appBuild = appBuild
    }
}

// MARK: - Ошибки

public enum MeerBotError: Error, LocalizedError {
    /// `configure(...)` не вызван (или вызван с пустым ключом).
    case notConfigured
    /// Сервер ответил кодом ≥400. `code` — машинный код платформы (`key_invalid`,
    /// `rate_limited`, `identity_required`, `jwt_expired`, …).
    case http(status: Int, code: String, message: String)
    /// Транспортная ошибка: нет сети, обрыв соединения, таймаут.
    case network(code: URLError.Code, message: String)
    /// Ошибка внутри уже открытого потока (`event: error`).
    case stream(code: String, message: String)
    case invalidResponse
    case cancelled

    /// Машинный код — для аналитики и тестов.
    public var code: String {
        switch self {
        case .notConfigured: return "not_configured"
        case let .http(_, code, _): return code
        case let .network(code, _): return "network_\(code.rawValue)"
        case let .stream(code, _): return code
        case .invalidResponse: return "invalid_response"
        case .cancelled: return "cancelled"
        }
    }

    /// Текст для пользователя (русский) — то, что показывает ChatView.
    ///
    /// Коды перечислены по РЕАЛЬНЫМ отказам мобильных роутов (`_lib/context.ts`,
    /// `mobile/admission.ts`, `chat/stream/route.ts`), а не по виджетным: они разошлись, и
    /// незнакомый код давал бы бесполезное «Сервер недоступен» на понятной причине.
    public var userMessage: String {
        switch self {
        case .notConfigured:
            return "Чат не настроен. Вызовите MeerBot.shared.configure(apiKey:)."
        case let .http(status, code, _):
            switch code {
            case "key_invalid", "key_revoked":
                return "Неверный или отозванный ключ приложения."
            case "mobile_app_inactive", "instance_disabled", "instance_not_found":
                return "Канал отключён в кабинете."
            case "assistant_disabled":
                return "Ассистент отключён в кабинете."
            case "platform_mismatch":
                return "Ключ выдан для другой платформы."
            case "identity_required":
                return "Приложение требует входа. Войдите и повторите."
            case "daily_budget_exceeded", "insufficient_balance", "wallet_unavailable":
                return "Чат временно недоступен: исчерпан лимит расходов."
            case "conversation_cap_reached":
                return "Достигнут месячный лимит новых обращений."
            case "rate_limited":
                return "Слишком много сообщений. Попробуйте через минуту."
            case "generation_in_progress":
                // Повтор с тем же `clientMessageId` пришёл, пока ответ на это сообщение ещё
                // генерируется другим запросом. Сообщение УЖЕ у сервера — «Повторить» здесь
                // не про потерю, а про ожидание: ответ приедет догоном сам.
                return "Ответ ещё готовится. Повторите чуть позже."
            case "message_too_long":
                return "Сообщение слишком длинное."
            case "channel_mismatch", "device_claim_missing", "device_not_found":
                // Токен от другого канала/устройства либо устройство снято с регистрации
                // (например, выходом пользователя). `device_*` клиент переживает сам —
                // перерегистрацией и одним повтором; до экрана они доходят, только если
                // не помог и повтор. Поэтому «Переподключаемся…» здесь было бы неправдой:
                // переподключение уже было, а фоновый догон после такого отказа замирает.
                return "Сессия недействительна. Откройте чат заново."
            case _ where status == 401:
                return "Сессия истекла. Откройте чат заново."
            default:
                return "Сервер недоступен (\(status)). Попробуйте ещё раз."
            }
        case .network:
            return "Нет связи с сервером. Проверьте интернет и повторите."
        case let .stream(code, _):
            return code == "ai_unavailable"
                ? "ИИ временно недоступен. Попробуйте ещё раз."
                : "Соединение прервано. Попробуйте ещё раз."
        case .invalidResponse:
            return "Неожиданный ответ сервера."
        case .cancelled:
            return "Отменено."
        }
    }

    public var errorDescription: String? { userMessage }
}

// MARK: - Модели ответов

/// Что сервер сделал с `identityToken`. Приходит В ОТВЕТЕ регистрации: провал проверки
/// SOFT — сессия живёт, но пользователь анонимен, и без этого поля интегратор узнать об
/// этом не может (единственным следом был бы серверный лог).
public enum IdentityStatus: String, Equatable {
    /// Токен не передавали — анонимная сессия.
    case notProvided = "not_provided"
    /// Идентичность подтверждена.
    case verified
    /// У приложения не настроен секрет подписи — токен проверить нечем.
    case notConfigured = "not_configured"
    /// Подпись верна, но токен выпущен давно (сервер принимает только свежие).
    case stale
    /// Подпись, срок или привязка к устройству не сошлись.
    case rejected
}

public struct MobileSession: Equatable {
    public let jwt: String
    public let expiresIn: Int
    /// Серверный id устройства. Тред диалога ключуется на нём.
    public let deviceId: String
    /// Приложение зарегистрировано, но аттестацию ещё не проходило.
    public let attestationRequired: Bool
    public let identityStatus: IdentityStatus
}

/// Указанное поле с nil снимает реакцию. Пропущенное или неизвестное значение ничего не меняет.
public struct MessageReactions: Equatable, Sendable {
    public let messageId: Int
    public let hasReaction: Bool
    public let reaction: String?
    public let hasManagerReaction: Bool
    public let managerReaction: String?

    static let limit = 50

    static func parse(_ json: [String: Any], idKey: String = "messageId") -> Self? {
        guard let number = json[idKey] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(exactly: number), id > 0, id <= Int32.max else { return nil }
        func emoji(_ key: String) -> String? {
            guard let value = json[key] as? String, ChatMessage.reactions.contains(value) else { return nil }
            return value
        }
        let user = emoji("reaction")
        let manager = emoji("managerReaction")
        let hasUser = user != nil || json["reaction"] is NSNull
        let hasManager = manager != nil || json["managerReaction"] is NSNull
        guard hasUser || hasManager else { return nil }
        return Self(messageId: id, hasReaction: hasUser, reaction: user,
                    hasManagerReaction: hasManager, managerReaction: manager)
    }
}

/// Факт смены обработчика в ленте. Ожидание оператора событием не считается.
public enum ChatRoutingEvent: String, Sendable {
    case managerJoined = "manager_joined"
    case aiResumed = "ai_resumed"
}

/// Согласованный снимок всего треда, включая строки вне запрошенной страницы.
public struct ChatUnread: Equatable, Sendable {
    public let conversationId: Int?
    public let unreadCount: Int
    public let firstUnreadMessageId: Int?
    public let lastUnreadMessageId: Int?

    static func number(_ value: Any?, minimum: Int = 1) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(exactly: number), id >= minimum, id <= Int32.max else { return nil }
        return id
    }

    static func parse(_ json: [String: Any]) -> Self? {
        let thread = number(json["conversationId"])
        let first = number(json["firstUnreadMessageId"])
        let last = number(json["lastUnreadMessageId"])
        guard let count = number(json["unreadCount"], minimum: 0),
              thread != nil || json["conversationId"] is NSNull else { return nil }
        if count == 0 {
            guard json["firstUnreadMessageId"] is NSNull, json["lastUnreadMessageId"] is NSNull else { return nil }
        } else {
            guard thread != nil, let first, let last, first <= last, (count == 1) == (first == last) else { return nil }
        }
        return Self(conversationId: thread, unreadCount: count, firstUnreadMessageId: first, lastUnreadMessageId: last)
    }
}

public struct ChatReadResult: Equatable, Sendable {
    public let unread: ChatUnread
    public let receipts: [Int: Date]
}

public struct HistoryMessage: Equatable, Sendable {
    public let id: Int
    public let role: String
    public let content: String
    public let createdAt: Date?
    /// `ai` | `manager` у ответов ассистентской роли, `nil` у остальных. Сервер отдаёт поле
    /// с 2026-08-23; у старых сборок платформы его нет — тогда автор считается ботом, как и
    /// считался раньше.
    public let authorKind: String?
    /// Подпись менеджера для UI. Может быть `nil` даже при `authorKind == "manager"`.
    public let authorName: String?
    /// `clientMessageId`, с которым это сообщение отправило устройство — у строк `role: "user"`
    /// на сервере 0.2.9+. `nil` — строка записана до этой версии, ответ ассистента (у них поля
    /// нет вовсе) или сервер старый. Ключ узнавания своего сообщения в ленте: он точный, в
    /// отличие от сравнения текста.
    public let clientMessageId: String?
    /// Вложения сообщения (`WidgetAttachmentDTO` бэкенда, без `r2Key`). Пусто у старого
    /// сервера или сообщений без файлов. Раздача — по паре `id` (messageId) + `mediaId`.
    public let attachments: [Attachment]
    /// Кнопки-ссылки (рассылка бэкенда приложения, `authorKind == "system"`). Пусто у
    /// остальных сообщений и у старого сервера.
    public let buttons: [MessageButton]
    public let actions: [MessageAction]
    public let replyTo: MessageQuote?
    public let reaction: String?
    public let managerReaction: String?
    public let routingEvent: ChatRoutingEvent?
    public let visitorFirstReadAt: Date?
    public let isUnread: Bool
    // Право на квитанцию подтверждает сервер. Старые системные строки без метки пропускаем.
    var receiptBroadcast = false

    public init(
        id: Int,
        role: String,
        content: String,
        createdAt: Date?,
        authorKind: String? = nil,
        authorName: String? = nil,
        clientMessageId: String? = nil,
        attachments: [Attachment] = [],
        buttons: [MessageButton] = [],
        actions: [MessageAction]? = nil,
        replyTo: MessageQuote? = nil,
        reaction: String? = nil,
        managerReaction: String? = nil,
        routingEvent: ChatRoutingEvent? = nil,
        visitorFirstReadAt: Date? = nil,
        isUnread: Bool = false
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.authorKind = authorKind
        self.authorName = authorName
        self.clientMessageId = clientMessageId
        self.attachments = attachments
        self.buttons = buttons
        self.actions = actions ?? MessageAction.legacy(buttons)
        self.replyTo = replyTo
        self.reaction = reaction
        self.managerReaction = managerReaction
        self.routingEvent = routingEvent
        self.visitorFirstReadAt = visitorFirstReadAt
        self.isUnread = isUnread && visitorFirstReadAt == nil
    }

    static func timestamp(_ value: Any?) -> Date? {
        guard let raw = value as? String else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    /// И история, и поток принимают только явно размеченные служебные строки.
    /// Никогда не переносим в них управляющие кнопки, цитаты или вложения.
    static func parseRouting(_ item: [String: Any]) -> HistoryMessage? {
        guard let number = item["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(exactly: number), id > 0, id <= Int32.max,
              item["role"] as? String == "system", item["authorKind"] as? String == "system",
              let value = item["routingEvent"] as? String, let kind = ChatRoutingEvent(rawValue: value),
              let content = item["content"] as? String,
              let date = timestamp(item["createdAt"]) else { return nil }
        return HistoryMessage(id: id, role: "system", content: content, createdAt: date,
                              authorKind: "system", routingEvent: kind)
    }
}

/// Страница истории. `mode` отдаёт тот же роут: два эндпоинта одного канала не имеют права
/// разойтись в том, кто сейчас отвечает пользователю.
public struct HistoryPage: Equatable {
    public let conversationId: Int?
    public let messages: [HistoryMessage]
    public let unread: ChatUnread?
    let receiptScope: String?
    public let reactions: [MessageReactions]
    let messageReactions: [MessageReactions]
    public let hasMore: Bool
    public let mode: ChatMode
    /// Сообщения пользователя с серверным id не больше этого прочитаны поддержкой. `nil` —
    /// поля нет (старый сервер), сервер прислал `null` (поддержка ещё ничего не читала) или
    /// значение не является корректным id: прочтение неизвестно, остаётся только «доставлено».
    public let supportReadThroughId: Int?
    /// Сервер умеет `clientMessageId` в истории: хотя бы у одной строки `role: "user"` ключ
    /// ЕСТЬ — пусть даже со значением `null` (строка записана до 0.2.9).
    ///
    /// Внутреннее: признак нужен слиянию (на таком сервере сопоставлять сообщения
    /// пользователя по тексту больше нельзя), а хосту — нет. Пустая страница поддержки не
    /// доказывает, поэтому флаг только поднимается и никогда не сбрасывается.
    let clientMessageIdsSupported: Bool

    init(
        messages: [HistoryMessage],
        hasMore: Bool,
        mode: ChatMode,
        conversationId: Int? = nil,
        clientMessageIdsSupported: Bool = false,
        reactions: [MessageReactions] = [],
        messageReactions: [MessageReactions] = [],
        unread: ChatUnread? = nil,
        receiptScope: String? = nil,
        supportReadThroughId: Int? = nil
    ) {
        self.conversationId = conversationId
        self.supportReadThroughId = supportReadThroughId
        self.messages = messages
        self.hasMore = hasMore
        self.mode = mode
        self.clientMessageIdsSupported = clientMessageIdsSupported
        self.reactions = reactions
        self.messageReactions = messageReactions
        self.unread = unread
        self.receiptScope = receiptScope
    }
}

/// Результат загрузки вложения (`POST /api/v1/mobile/upload`). `uploadId` уходит в тело
/// отправки сообщения (`uploadIds`), где сервер резолвит его в постоянное вложение.
public struct UploadResult: Equatable, Sendable {
    public let uploadId: String
    /// `image | video | audio | document` — вид, определённый СЕРВЕРОМ по содержимому.
    public let kind: String
    public let mime: String
    public let fileName: String?
    public let size: Int
}

// MARK: - Отложенный выход

/// Флаг «пользователь вышел, сервер об этом ещё не знает».
///
/// Живёт в `UserDefaults`, а не в памяти: регистрация ленивая (первый показ экрана), и
/// между `identify(token: nil)` и ней приложение успевают убить. Потеряй мы сигнал —
/// устройство осталось бы связанным с прежним человеком, и следующий, кто откроет чат на
/// этом телефоне, увидел бы его переписку.
///
/// Снимается ТОЛЬКО подтверждением сервера (`identity.unlinked` в ответе регистрации).
/// Сервер старше 0.2.9 поле `logout` молча игнорирует и `unlinked` не присылает — тогда
/// флаг шлётся снова при каждой регистрации, пока сервер не обновится.
///
/// Значение — `<installationId>|<метка выхода>`, а не `true`:
///   • идентификатор установки: выход относится к строке устройства ЭТОЙ установки. Флаг,
///     оставшийся от прежней (`reset()`, гонка записи с ним), новой не касается — чужой
///     флаг отвязал бы уже новую связь;
///   • метка: снимать флаг можно только тем ответом, который его и вёз. Новый выход, записанный,
///     пока регистрация летела, получает новую метку и переживает её ответ.
///
/// К ключу приложения флаг не привязан сознательно: выход бывает до `configure(...)`, когда
/// ключа ещё нет, а строка устройства на сервере ключуется идентификатором установки.
struct IdentityFlagStore {
    static let pendingLogoutKey = "meerbot.pendingLogout"
    /// Счётчик смен identity: `"<installationId>|<n>"`.
    static let identitySeqKey = "meerbot.identitySeq"
    /// Потолок счётчика — `int4` на сервере. Дойти до него за срок жизни установки нельзя,
    /// но обрезать надёжнее, чем прислать значение, которое сервер отвергнет как `invalid_input`.
    static let maxIdentitySeq = 2_147_483_647

    /// Чтение-инкремент-запись одного счётчика в `UserDefaults` не атомарны, а зовут их и
    /// главный актор (`MeerBot.identify`), и актор клиента (`applyIdentity`) — без замка два
    /// параллельных выхода записали бы одно и то же значение, и порядок на сервере разъехался бы.
    private static let seqLock = NSLock()

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Флаг этой установки — ровно в том виде, в каком он лежит (его и надо сверять при снятии).
    /// Флаг другой установки стирается: применять его некуда, а хранить — значит однажды
    /// применить не к той связи.
    func pendingLogout(installationId: String) -> String? {
        guard let raw = defaults.string(forKey: Self.pendingLogoutKey) else { return nil }
        guard raw.hasPrefix(installationId + "|") else {
            defaults.removeObject(forKey: Self.pendingLogoutKey)
            return nil
        }
        return raw
    }

    /// Пометить выход. Счётчик смен растёт ЗДЕСЬ же: сервер сравнивает по нему порядок
    /// событий identity вместо часов устройства, и каждый выход и каждая смена человека
    /// обязаны получить номер больше предыдущего. Все места, которые ставят флаг, — это
    /// ровно все смены; свежий токен того же человека сюда не заходит и номер не двигает.
    func markLogout(installationId: String) {
        defaults.set("\(installationId)|\(UUID().uuidString)", forKey: Self.pendingLogoutKey)
        bumpIdentitySeq(installationId: installationId)
    }

    /// Текущий номер смены этой установки. Чужой префикс (флаг остался от прежней установки
    /// после `reset()`) — это 0: номера прежней установки к новой строке устройства не
    /// относятся, а сервер там ничего не хранит.
    func identitySeq(installationId: String) -> Int {
        Self.seqLock.lock(); defer { Self.seqLock.unlock() }
        return readIdentitySeq(installationId: installationId)
    }

    /// Сервер хранит номер больше нашего (`identity.seq` в ответе регистрации): счётчик на
    /// устройстве отстал — например, `UserDefaults` восстановили из бэкапа. Поднимаем до
    /// серверного, иначе следующая смена ушла бы с номером, который сервер отбросит как старый.
    func raiseIdentitySeq(to seq: Int, installationId: String) {
        Self.seqLock.lock(); defer { Self.seqLock.unlock() }
        guard seq > readIdentitySeq(installationId: installationId) else { return }
        writeIdentitySeq(min(seq, Self.maxIdentitySeq), installationId: installationId)
    }

    private func bumpIdentitySeq(installationId: String) {
        Self.seqLock.lock(); defer { Self.seqLock.unlock() }
        let next = readIdentitySeq(installationId: installationId) + 1
        writeIdentitySeq(min(next, Self.maxIdentitySeq), installationId: installationId)
    }

    /// Звать под `seqLock`.
    private func readIdentitySeq(installationId: String) -> Int {
        guard
            let raw = defaults.string(forKey: Self.identitySeqKey),
            raw.hasPrefix(installationId + "|"),
            let value = Int(raw.dropFirst(installationId.count + 1))
        else { return 0 }
        return max(0, value)
    }

    private func writeIdentitySeq(_ value: Int, installationId: String) {
        defaults.set("\(installationId)|\(value)", forKey: Self.identitySeqKey)
    }

    /// Снять флаг, только если он всё ещё тот, что ушёл на сервер.
    func clearLogout(ifStill sent: String) {
        guard defaults.string(forKey: Self.pendingLogoutKey) == sent else { return }
        defaults.removeObject(forKey: Self.pendingLogoutKey)
    }

    func clearAll() {
        defaults.removeObject(forKey: Self.pendingLogoutKey)
        // Номер смены относится к строке устройства ПРЕЖНЕЙ установки: `reset()` заводит новый
        // идентификатор установки, и на сервере эта строка начинается с чистого листа.
        defaults.removeObject(forKey: Self.identitySeqKey)
    }
}

/// Кто применён последним — чтобы после перезапуска приложения первый `identify` того же
/// человека не считался сменой (иначе он чистил бы ленту и обрывал ответ на каждом холодном
/// старте).
///
/// Хранится SHA-256 от пары «установка + `sub`», а не сам `sub`: это id пользователя в
/// системе интегратора, и лежать открытым текстом в `UserDefaults` (он попадает в бэкапы)
/// ему незачем. Для сравнения хэша достаточно. Установка в хэше — по той же причине, что и у
/// флага выхода: после `reset()` прежний человек к новой установке не относится.
struct AppliedIdentityStore {
    static let key = "meerbot.appliedIdentity"

    let defaults: UserDefaults

    func digest(subject: String, installationId: String) -> String {
        let bytes = SHA256.hash(data: Data("\(installationId)\n\(subject)".utf8))
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    var current: String? {
        get { defaults.string(forKey: Self.key) }
        nonmutating set {
            if let newValue {
                defaults.set(newValue, forKey: Self.key)
            } else {
                defaults.removeObject(forKey: Self.key)
            }
        }
    }
}

/// Как новый identity-токен соотносится с прежним.
enum IdentityChange: Equatable {
    /// Свежий токен того же человека: связь та же, лента та же.
    case refresh
    /// Другой человек, первый вход или токена больше нет. `unlinkPrevious` — связь, которая
    /// могла остаться у устройства, надо разорвать, даже если токен нового сервер не примет:
    /// клиент пишет флаг выхода. `false` — токена нет (это не выход) либо флаг уже записал
    /// вызывающий (`MeerBot` для токена, пришедшего до `configure`).
    case subject(unlinkPrevious: Bool)
    /// Выход.
    case logout
}

// MARK: - Клиент

/// Потокобезопасный клиент платформы: хранит JWT, обновляет его по истечении и стримит ответы.
public actor APIClient {

    private let config: MeerBotConfiguration
    /// Стабильный идентификатор установки — уходит в `deviceToken` (см. шапку файла).
    private let installationId: String
    private let visitorUuid: String
    private let session: URLSession
    private let flagStore: IdentityFlagStore

    private var jwt: String?
    private var jwtExpiresAt: Date?
    /// Единственная выполняющаяся операция регистрации — чтобы параллельные отправки
    /// не выписывали по своему JWT (сервер держит jti-allowlist, лишние токены — мусор).
    private var refreshTask: Task<String, Error>?

    /// Поколение identity: растёт при смене ЧЕЛОВЕКА (другой `sub`, первый вход) и при выходе.
    ///
    /// Регистрация, отправленная ДО смены, возвращает JWT прежнего устройства — например,
    /// ещё связанного с вышедшим пользователем. Сохрани мы его, чат ходил бы под чужой
    /// связью до истечения токена. Ответ с устаревшим поколением отбрасывается целиком.
    ///
    /// Свежий токен ТОГО ЖЕ человека поколение не двигает. Хост выпускает токен на каждый
    /// вход в чат, и два таких вызова во время отправки исчерпывали попытки регистрации —
    /// сообщение не уходило. А отбрасывать там нечего: ответ описывает связь того же
    /// человека. Для него есть `tokenRevision`.
    private var generation = 0
    /// Ревизия токена: растёт на каждый `applyIdentity`, включая свежий токен того же `sub`.
    /// Ответ регистрации, отправленной со старым токеном того же человека, запросу, который
    /// её ждал, отдаётся, но НЕ кэшируется: иначе свежий токен (например, вместо устаревшего,
    /// давшего `stale`) не дошёл бы до сервера, пока не истечёт выданный JWT.
    private var tokenRevision = 0
    /// Сколько раз регистрация повторяется, если identity менялась, пока запрос летел.
    private static let maxRegisterAttempts = 2

    /// Подписанный бэкендом интегратора identity-токен. Уходит в СЛЕДУЮЩУЮ регистрацию:
    /// связь устанавливается только там, чат читает уже подтверждённый claim.
    private var identityToken: String?
    /// Результат последней проверки identity — для диагностики на стороне хоста.
    public private(set) var identityStatus: IdentityStatus = .notProvided

    /// Диалог текущей сессии. Приходит событием `meta`; в запросы НЕ уходит — сервер резолвит
    /// тред по паре (приложение, устройство).
    public private(set) var quickReplies: [QuickReply] = []
    public private(set) var conversationId: Int?
    /// id последнего известного сообщения — точка догона после обрыва.
    public private(set) var lastMessageId: Int?

    /// Серверный id устройства из последней принятой регистрации.
    private var knownDeviceId: String?
    /// Сколько раз регистрация вернула ДРУГОЙ id устройства, чем прежняя.
    ///
    /// Тред диалога ключуется на строке устройства, поэтому другой id — это другая переписка:
    /// лента, курсор и `conversationId` прежней к ней не относятся. Считаем смены, а не ставим
    /// флаг: контроллер сверяет значение со своим и не пропустит две смены подряд.
    /// Смена identity счётчик не двигает — там ленту чистит сама смена (`knownDeviceId` ниже
    /// обнуляется, и первая регистрация после неё сменой устройства не считается).
    private(set) var deviceChanges = 0

    public init(
        config: MeerBotConfiguration,
        visitorUuid: String,
        installationId: String,
        sessionConfiguration: URLSessionConfiguration = APIClient.defaultSessionConfiguration()
    ) {
        self.init(
            config: config,
            visitorUuid: visitorUuid,
            installationId: installationId,
            sessionConfiguration: sessionConfiguration,
            flagStore: IdentityFlagStore()
        )
    }

    /// `flagStore` — отдельно ради тестов: им нужен свой `UserDefaults(suiteName:)`, а не
    /// общий `.standard`, который переживает прогон.
    init(
        config: MeerBotConfiguration,
        visitorUuid: String,
        installationId: String,
        sessionConfiguration: URLSessionConfiguration,
        flagStore: IdentityFlagStore
    ) {
        self.config = config
        self.visitorUuid = visitorUuid
        self.installationId = installationId
        self.session = URLSession(configuration: sessionConfiguration)
        self.flagStore = flagStore
    }

    public static func defaultSessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        // SSE-поток живёт до 30 минут (max lifetime на сервере) — ресурсный таймаут не должен
        // резать его раньше.
        cfg.timeoutIntervalForResource = 1_860
        cfg.waitsForConnectivity = false
        cfg.httpAdditionalHeaders = ["Accept-Language": Locale.preferredLanguages.first ?? "ru"]
        return cfg
    }

    public func setConversationId(_ id: Int?) { conversationId = id }

    /// Задать identity-токен. Действующий JWT сбрасывается сразу: связь устанавливается
    /// только регистрацией, и следующий запрос её выполнит.
    ///
    /// `nil` здесь — «токена нет», а НЕ выход: связь на сервере остаётся. Выход — `logout()`.
    ///
    /// Смена человека определяется по `sub` против токена, заданного в ЭТОМ экземпляре.
    /// Сменой считается любой токен, кроме свежего токена того же `sub`: другой `sub`, `sub`,
    /// который не читается, и первый токен экземпляра (кто был связан с устройством до него,
    /// экземпляр не знает). Смена пишет флаг выхода: связь прежнего будет разорвана следующей
    /// регистрацией, даже если токен нового сервер не примет. Лишней отставки флаг не даёт:
    /// тот же `sub` с подписанным токеном и анонимная строка сервер оставляет как есть.
    /// `MeerBot.identify` сравнивает с сохранённым между запусками.
    public func setIdentityToken(_ token: String?) {
        let change: IdentityChange
        if let token, let current = identityToken,
           Self.subjectKey(of: token) == Self.subjectKey(of: current) {
            change = .refresh
        } else {
            change = .subject(unlinkPrevious: token != nil)
        }
        applyIdentity(token, change: change)
    }

    /// Пользователь вышел: следующая регистрация отвяжет устройство на сервере.
    ///
    /// Флаг пишется на диск (см. `IdentityFlagStore`) и шлётся, пока сервер не подтвердит.
    /// Прежний тред остаётся за прежним пользователем, новая сессия начинается с пустой ленты.
    public func logout() {
        applyIdentity(nil, change: .logout)
    }

    /// Применить identity. Решение, КАКАЯ это смена, принимает вызывающий: только
    /// `MeerBot` знает, кто был применён до перезапуска приложения.
    func applyIdentity(_ token: String?, change: IdentityChange) {
        identityToken = token
        tokenRevision += 1
        invalidateToken()
        switch change {
        case .refresh:
            return
        case .subject(unlinkPrevious: true), .logout:
            // Переключение без выхода тоже рвёт связь прежнего: иначе при токене нового,
            // который сервер не принял (`stale`, `rejected`), устройство осталось бы за
            // прежним человеком, и новый увидел бы его тред.
            //
            // `MeerBot.identify` флаг уже записал, и здесь он пишется ЕЩЁ РАЗ — намеренно.
            // Снятие флага (`clearLogout(ifStill:)`) — чтение, сравнение и удаление без
            // атомарности, а `UserDefaults` пишет главный актор, не этот. Ответ регистрации,
            // снимающий ПРЕЖНИЙ флаг, мог попасть между записью нового и его удалением и
            // стереть его. Запись здесь идёт на акторе клиента, то есть строго после любого
            // снятия, начатого до смены, а `generation` ниже отбросит ответы, начатые до неё:
            // после этой строки флаг нового выхода уже никто не снимет, кроме его же ответа.
            flagStore.markLogout(installationId: installationId)
        case .subject(unlinkPrevious: false):
            break
        }
        generation += 1
        quickReplies = []
        // Диалог, курсор и статус описывают прежнего человека.
        conversationId = nil
        lastMessageId = nil
        identityStatus = .notProvided
        // Новая identity — новая строка устройства на сервере, и это ОЖИДАЕМО: ленту чистит
        // сама смена. Без обнуления первая регистрация после неё выглядела бы сменой
        // устройства, и контроллер сбросил бы уже новую ленту второй раз.
        knownDeviceId = nil
    }

    /// Ключ сравнения «тот же человек»: `sub`, а без него — сам токен.
    static func subjectKey(of token: String) -> String {
        MeerBot.identitySubject(of: token) ?? token
    }

    // MARK: Регистрация устройства (она же — открытие сессии)

    /// Зарегистрировать устройство и получить JWT. Идемпотентно: повторный вызов обновляет
    /// строку устройства (`upsert` по паре «приложение + идентификатор установки») и выдаёт
    /// новый токен — тред при этом ТОТ ЖЕ. Исключение — отложенный выход: регистрация с
    /// `logout: true` уводит связанную строку в отставку, и тред начинается новый.
    ///
    /// Если сменился человек, пока запрос летел, ответ отбрасывается и регистрация
    /// повторяется; не успела и вторая — `MeerBotError.cancelled`. Свежий токен того же
    /// человека попыток не тратит (см. `generation`).
    @discardableResult
    public func openSession() async throws -> MobileSession {
        guard !config.apiKey.isEmpty else { throw MeerBotError.notConfigured }

        for _ in 0 ..< Self.maxRegisterAttempts {
            if let session = try await register() { return session }
        }
        throw MeerBotError.cancelled
    }

    /// Одна попытка регистрации. `nil` — ответ относится к прежней identity и отброшен.
    private func register() async throws -> MobileSession? {
        // Поколение и флаг фиксируются на момент сборки тела: именно они описывают, ЧТО
        // сервер получил, а к ответу состояние актора может уже быть другим.
        let startedGeneration = generation
        let startedRevision = tokenRevision
        let logoutSent = flagStore.pendingLogout(installationId: installationId)
        // Номер смены identity — из того же снимка состояния, что и флаг выхода: сервер
        // сравнивает порядок событий по нему, и он обязан описывать ИМЕННО это тело.
        let seqSent = flagStore.identitySeq(installationId: installationId)

        var request = makeRequest(path: "/api/v1/mobile/register", method: "POST")
        var body: [String: Any] = [
            "key": config.apiKey,
            // Идентификатор установки, а не APNs-токен — см. шапку файла.
            "deviceToken": installationId,
            "platform": "ios",
            "visitorUuid": visitorUuid,
            "sdkVersion": config.sdkVersion,
            // Порядок смен identity БЕЗ часов: устройство могло отправить выход и новый вход из
            // разных сетей, и приехать они могут в обратном порядке. Сервер применяет только
            // номер не меньше сохранённого. Старый сервер поле игнорирует.
            "identitySeq": seqSent,
        ]
        if let identityToken { body["identityToken"] = identityToken }
        // Отдельное поле, а не `identityToken: null`: у сервера поле токена — строка, и
        // `null` вернул бы 400. Старый сервер незнакомое поле игнорирует.
        if logoutSent != nil { body["logout"] = true }
        // Диагностический контекст — необязательный вложенный объект. Пустой (ничего не
        // удалось собрать) в тело не кладём: сервер не должен отличать «device: {}» от
        // отсутствия поля. Старый сервер незнакомый ключ игнорирует.
        let device = DeviceContext.collect(config: config)
        if !device.isEmpty { body["device"] = device }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await perform(request, retryingUnavailable: true)
        guard generation == startedGeneration else { return nil }
        guard
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let token = json["jwt"] as? String,
            let deviceId = json["deviceId"] as? String
        else {
            throw MeerBotError.invalidResponse
        }

        // `expiresIn` обязателен по контракту, но его отсутствие не повод падать: без него
        // токен считаем живым минуту — следующий запрос просто перевыпустит его.
        let expiresIn = (json["expiresIn"] as? Int) ?? 60
        let identity = json["identity"] as? [String: Any]
        let status = (identity?["status"] as? String)
            .flatMap(IdentityStatus.init(rawValue:)) ?? .notProvided

        // Сервер знает номер смены БОЛЬШЕ отправленного: наш счётчик отстал (например,
        // `UserDefaults` восстановили из бэкапа), и сервер этот запрос для identity не применил
        // вовсе. Поднимаем счётчик и считаем попытку несостоявшейся: `openSession` повторит её,
        // и второе тело уйдёт уже с номером, который сервер примет. Флаг выхода не снимаем —
        // его тоже не применили.
        if let serverSeq = identity?["seq"] as? Int, serverSeq > seqSent {
            flagStore.raiseIdentitySeq(to: serverSeq, installationId: installationId)
            return nil
        }

        // Другая строка устройства — другой тред: лента и курсор прежней к ней не относятся.
        if let knownDeviceId, knownDeviceId != deviceId {
            deviceChanges += 1
            conversationId = nil
            lastMessageId = nil
        }
        knownDeviceId = deviceId
        // Токен того же человека обновился в полёте: этот JWT отдаём ждущему запросу (связь
        // та же), но не кэшируем — следующий запрос зарегистрируется уже со свежим токеном.
        // Статус тоже не публикуем: он о СТАРОМ токене, и `stale` устаревшего токена,
        // пришедший после замены его свежим, хост принял бы за провал свежего.
        if tokenRevision == startedRevision {
            jwt = token
            jwtExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
            identityStatus = status
            let chat = json["chat"] as? [String: Any]
            let replies = chat?["quickReplies"] as? [[String: Any]] ?? []
            quickReplies = replies.compactMap { item in
                guard let id = item["id"] as? String, !id.isEmpty,
                      let text = item["text"] as? String, !text.isEmpty else { return nil }
                return QuickReply(id: id, text: text)
            }
        }

        // Сервер 0.2.9+ присылает `unlinked` всегда — само его наличие значит «выход принят»
        // (значение `false` — отвязывать было нечего). Нет поля — сервер старый: флаг остаётся.
        // Снимается только тот флаг, что ушёл в запросе: выход, записанный в полёте, остаётся.
        if let logoutSent, identity?["unlinked"] is Bool {
            flagStore.clearLogout(ifStill: logoutSent)
        }

        return MobileSession(
            jwt: token,
            expiresIn: expiresIn,
            deviceId: deviceId,
            attestationRequired: (json["attestationRequired"] as? Bool) ?? false,
            identityStatus: status
        )
    }

    /// Действующий JWT: переиспользуем, пока до истечения больше минуты, иначе — новая
    /// регистрация. Параллельные вызовы разделяют одну операцию обновления.
    public func validToken() async throws -> String {
        if let jwt, let expiresAt = jwtExpiresAt, expiresAt.timeIntervalSinceNow > 60 {
            return jwt
        }
        if let refreshTask { return try await refreshTask.value }

        let task = Task<String, Error> { [self] in
            try await openSession().jwt
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    /// Пометить текущий токен недействительным (сервер ответил 401 `jwt_*`/`device_*`).
    public func invalidateToken() {
        jwt = nil
        jwtExpiresAt = nil
    }

    // MARK: История (догон после обрыва)

    /// История диалога. Без курсоров возвращает последние `limit` сообщений треда — именно
    /// это нужно для замены ленты после обрыва. `since` — инкрементальный догон, `before` —
    /// страница старее курсора (подгрузка при прокрутке вверх). Курсоры взаимоисключающие.
    ///
    /// `conversationId` не передаётся: тред резолвится по устройству из токена. До первого
    /// сообщения пользователя диалога ещё нет — сервер отвечает пустой лентой, а не ошибкой.
    @discardableResult
    public func history(since: Int? = nil, before: Int? = nil, limit: Int = 50, reactionIds: [Int] = []) async throws -> HistoryPage {
        precondition(since == nil || before == nil, "since и before взаимоисключающие")
        var components = URLComponents(
            url: config.baseURL.appendingPathComponent("/api/v1/mobile/messages"),
            resolvingAgainstBaseURL: false
        )
        var query = [URLQueryItem(name: "limit", value: String(limit)),
                     URLQueryItem(name: "receipts", value: "2")]
        if let since {
            query.append(URLQueryItem(name: "since", value: String(since)))
        }
        if let before {
            query.append(URLQueryItem(name: "before", value: String(before)))
        }
        var requested = Set<Int>()
        var ids: [String] = []
        for id in reactionIds where id > 0 && id <= Int32.max && requested.insert(id).inserted {
            ids.append(String(id))
            if ids.count == MessageReactions.limit { break }
        }
        if !ids.isEmpty {
            query.append(URLQueryItem(name: "reactionIds", value: ids.joined(separator: ",")))
        }
        components?.queryItems = query
        guard let url = components?.url else { throw MeerBotError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyCommonHeaders(&request)
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")

        let data = try await performAuthorized(request)
        guard
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let raw = json["messages"] as? [[String: Any]]
        else {
            throw MeerBotError.invalidResponse
        }

        let reactions = (json["reactions"] as? [Any] ?? []).compactMap { item -> MessageReactions? in
            guard let raw = item as? [String: Any], let change = MessageReactions.parse(raw),
                  requested.contains(change.messageId) else { return nil }
            return change
        }
        var messageReactions: [MessageReactions] = []
        // Поддержка `clientMessageId` — это НАЛИЧИЕ ключа у строки пользователя, а не его
        // значение: у строк, записанных до 0.2.9, сервер отдаёт `null`, и по значению старый
        // сервер (ключа нет вовсе) от нового было бы не отличить.
        var clientIdsSupported = false
        let messages = raw.compactMap { item -> HistoryMessage? in
            if let event = item["routingEvent"], !(event is NSNull) {
                return HistoryMessage.parseRouting(item)
            }
            guard
                let id = item["id"] as? Int,
                let role = item["role"] as? String,
                let content = item["content"] as? String
            else { return nil }
            if role == "user", item.keys.contains("clientMessageId") { clientIdsSupported = true }
            let state = MessageReactions.parse(item, idKey: "id")
            if let state { messageReactions.append(state) }
            var row = HistoryMessage(
                id: id,
                role: role,
                content: content,
                createdAt: HistoryMessage.timestamp(item["createdAt"]),
                authorKind: item["authorKind"] as? String,
                authorName: item["authorName"] as? String,
                clientMessageId: item["clientMessageId"] as? String,
                attachments: (item["attachments"] as? [[String: Any]]).map(Attachment.parse) ?? [],
                buttons: (item["buttons"] as? [[String: Any]]).map(MessageButton.parse) ?? [],
                actions: MessageAction.parse(item["buttons"] as? [[String: Any]] ?? []),
                replyTo: MessageQuote.parse(item["replyTo"] as? [String: Any]),
                reaction: state?.reaction,
                managerReaction: state?.managerReaction,
                visitorFirstReadAt: HistoryMessage.timestamp(item["visitorFirstReadAt"]),
                isUnread: item["isUnread"] as? Bool == true
            )
            row.receiptBroadcast = row.role == "system" && row.authorKind == "system" && Self.outboundFlag(item)
            return row
        }
        // Страница старых (`before`) курсор догона не двигает: он — самое новое сообщение.
        if before == nil, let last = messages.last?.id { lastMessageId = last }

        return HistoryPage(
            messages: messages,
            hasMore: (json["hasMore"] as? Bool) ?? false,
            mode: ChatMode(rawValue: (json["mode"] as? String) ?? "") ?? .ai,
            conversationId: json["conversationId"] as? Int,
            clientMessageIdsSupported: clientIdsSupported,
            reactions: reactions,
            messageReactions: messageReactions,
            unread: ChatUnread.parse(json),
            receiptScope: receiptScope,
            // Мусор (строка, bool, 0, отрицательное, за Int32) не роняет ленту — читается как «неизвестно».
            supportReadThroughId: ChatUnread.number(json["supportReadThroughId"])
        )
    }

    /// На диске только id строк. Область не раскрывает ключ, пользователя или устройство.
    private var receiptScope: String? {
        guard let device = knownDeviceId else { return nil }
        let parts = [config.baseURL.absoluteString, config.apiKey, device, identityToken.map { Self.subjectKey(of: $0) } ?? ""]
        return AppliedIdentityStore(defaults: flagStore.defaults).digest(
            subject: parts.joined(separator: "\n"), installationId: installationId
        )
    }

    static func outboundFlag(_ item: [String: Any]) -> Bool {
        guard let flag = item["isBroadcast"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue && (item["routingEvent"] == nil || item["routingEvent"] is NSNull)
    }

    public func markRead(conversationId: Int, messageIds: [Int]) async throws -> ChatReadResult {
        try await markRead(conversationId: conversationId, messageIds: messageIds, scope: nil)
    }

    func markRead(conversationId: Int, messageIds: [Int], scope: String?) async throws -> ChatReadResult {
        let requested = Set(messageIds)
        guard conversationId > 0, conversationId <= Int32.max, (1...50).contains(messageIds.count),
              requested.count == messageIds.count, requested.allSatisfy({ $0 > 0 && $0 <= Int32.max })
        else { throw MeerBotError.invalidResponse }
        let epoch = generation
        var request = makeRequest(path: "/api/v1/mobile/messages/read", method: "POST")
        guard let endpoint = request.url, var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        else { throw MeerBotError.invalidResponse }
        components.queryItems = [URLQueryItem(name: "receipts", value: "2")]
        guard let url = components.url else { throw MeerBotError.invalidResponse }
        request.url = url
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        guard generation == epoch, scope == nil || scope == receiptScope else { throw MeerBotError.cancelled }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "conversationId": conversationId, "messageIds": messageIds
        ])
        // Сменившуюся сессию перепроверит следующая история. Повтор с JWT
        // другого устройства здесь недопустим.
        let data = try await performAuthorized(request, allowRetry: false)
        guard generation == epoch, scope == nil || scope == receiptScope else { throw MeerBotError.cancelled }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let unread = ChatUnread.parse(json), unread.conversationId == conversationId,
              let rows = json["receipts"] as? [[String: Any]] else { throw MeerBotError.invalidResponse }
        var receipts: [Int: Date] = [:]
        for row in rows {
            guard let id = ChatUnread.number(row["messageId"]), requested.contains(id), receipts[id] == nil,
                  let date = HistoryMessage.timestamp(row["firstReadAt"]) else { throw MeerBotError.invalidResponse }
            receipts[id] = date
        }
        return ChatReadResult(unread: unread, receipts: receipts)
    }

    func setReaction(messageId: Int, emoji: String?) async throws {
        guard messageId > 0, emoji.map(ChatMessage.reactions.contains) ?? true else {
            throw MeerBotError.invalidResponse
        }
        var request = makeRequest(path: "/api/v1/mobile/messages/\(messageId)/reaction", method: "PUT")
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["emoji": emoji])
        let data = try await performAuthorized(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["messageId"] as? Int == messageId,
              let reaction = json["reaction"],
              emoji.map({ reaction as? String == $0 }) ?? (reaction is NSNull)
        else { throw MeerBotError.invalidResponse }
    }

    func action(messageId: Int, buttonId: String? = nil, attachmentId: String? = nil, value: Int? = nil) async throws -> Int? {
        var request = makeRequest(path: "/api/v1/mobile/actions", method: "POST")
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = ["type": value == nil ? "click" : "rating", "messageId": messageId]
        body["buttonId"] = buttonId
        body["attachmentId"] = attachmentId
        body["value"] = value
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await performAuthorized(request, acceptRatingConflict: value != nil)
        guard value != nil else { return nil }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rating = json["value"] as? Int, (1...5).contains(rating) else { throw MeerBotError.invalidResponse }
        return rating
    }

    // MARK: Вложения

    /// Максимум вложений на сообщение — совпадает с `MAX_WIDGET_ATTACHMENTS` бэкенда.
    public static let maxAttachments = 10

    /// Загрузить файл в staging (`POST /api/v1/mobile/upload`, multipart, поле `file`).
    /// Возвращает `uploadId`, который затем уходит в `sendMessage(_:uploadIds:)`.
    ///
    /// Авторизованный запрос: 401 по протухшему токену лечится перерегистрацией и повтором
    /// (`performAuthorized`). `mime`/`kind` в итоге определяет СЕРВЕР по содержимому — ответ
    /// несёт серверно-валидированные значения, а не то, что заявил клиент.
    public func uploadAttachment(data: Data, fileName: String, mime: String) async throws -> UploadResult {
        var request = makeRequest(path: "/api/v1/mobile/upload", method: "POST")
        let boundary = "meerbot.\(UUID().uuidString)"
        // Перебивает `application/json`, выставленный `makeRequest`.
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        request.httpBody = Self.multipartBody(boundary: boundary, fileName: fileName, mime: mime, data: data)

        let respData = try await performAuthorized(request)
        guard
            let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any],
            let uploadId = json["uploadId"] as? String
        else {
            throw MeerBotError.invalidResponse
        }
        return UploadResult(
            uploadId: uploadId,
            kind: (json["kind"] as? String) ?? AttachmentKind.classify(mime),
            mime: (json["mime"] as? String) ?? mime,
            fileName: json["fileName"] as? String,
            size: (json["size"] as? Int) ?? data.count
        )
    }

    /// Тело multipart с единственным полем `file`. Имя файла экранируется — перевод строки и
    /// кавычка в нём иначе сломали бы заголовок части.
    static func multipartBody(boundary: String, fileName: String, mime: String, data: Data) -> Data {
        let safeName = fileName
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n")
        append("Content-Type: \(mime)\r\n\r\n")
        body.append(data)
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    /// Скачать вложение (`GET /api/v1/mobile/media/<messageId>/<mediaId>`, Bearer). Возвращает
    /// сырые байты — вызывающий сам превращает их в картинку. Авторизация лечится повтором.
    public func mediaData(messageId: Int, mediaId: String) async throws -> Data {
        let url = config.baseURL
            .appendingPathComponent("/api/v1/mobile/media")
            .appendingPathComponent(String(messageId))
            .appendingPathComponent(mediaId)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyCommonHeaders(&request)
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        return try await performAuthorized(request)
    }

    // MARK: Стрим ответа

    /// Отправить сообщение и получить поток событий.
    ///
    /// Поведение при обрыве: итерация выбрасывает `MeerBotError.network` — уже полученные
    /// события остаются доставленными, вызывающая сторона решает, догонять ли историю.
    /// Истёкший JWT (401 `jwt_*`) или снятое с регистрации устройство (401 `device_*`)
    /// обновляются прозрачно, запрос повторяется РОВНО один раз.
    public func sendMessage(_ text: String) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        // Публичный поток отдаёт только публичные события: подтверждение приёма — внутреннее
        // (см. `StreamAcceptance`), и хост, разбирающий поток сам, о нём знать не должен.
        stream(text: text, clientMessageId: nil, uploadIds: []) { event in
            guard case let .event(published) = event else { return nil }
            return published
        }
    }

    /// Отправить сообщение с идемпотентным `clientMessageId` (UUID в нижнем регистре).
    ///
    /// Повтор с тем же id сервер не запишет вторым сообщением: он отдаст `meta` с
    /// `replayed: true` и уже сохранённый ответ. Поток несёт ещё и `.accepted` — момент, когда
    /// сервер подтвердил приём; с этого момента «Повторить» безопасно, а сообщение не потеряно,
    /// даже если соединение оборвётся сразу после.
    func sendMessage(
        _ text: String,
        clientMessageId: String?,
        uploadIds: [String] = [],
        tap: ChatTap? = nil,
        replyToMessageId: Int? = nil
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        stream(text: text, clientMessageId: clientMessageId, uploadIds: uploadIds, tap: tap, replyToMessageId: replyToMessageId) { $0 }
    }

    private func stream<Element: Sendable>(
        text: String,
        clientMessageId: String?,
        uploadIds: [String],
        tap: ChatTap? = nil,
        replyToMessageId: Int? = nil,
        map: @escaping @Sendable (StreamEvent) -> Element?
    ) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await runStream(
                        text: text,
                        clientMessageId: clientMessageId,
                        uploadIds: uploadIds,
                        tap: tap,
                        replyToMessageId: replyToMessageId,
                        allowRetry: true
                    ) { event in
                        if let element = map(event) { continuation.yield(element) }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: MeerBotError.cancelled)
                } catch {
                    continuation.finish(throwing: Self.normalize(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStream(
        text: String,
        clientMessageId: String?,
        uploadIds: [String],
        tap: ChatTap?,
        replyToMessageId: Int?,
        allowRetry: Bool,
        allowUnavailableRetry: Bool = true,
        yield: (StreamEvent) -> Void
    ) async throws {
        var request = makeRequest(path: "/api/v1/mobile/chat/stream", method: "POST")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        // Тело — текст, идентификатор отправки и id загруженных вложений: диалог выбирает сервер
        // по устройству из токена. `message` может быть пустым, если есть `uploadIds`.
        var body: [String: Any] = [:]
        switch tap {
        case let .reply(messageId, buttonId): body["button"] = ["messageId": messageId, "buttonId": buttonId]
        case let .quickReply(id): body["quickReplyId"] = id
        case nil: body["message"] = text
        }
        if let replyToMessageId { body["replyToMessageId"] = replyToMessageId }
        if let clientMessageId { body["clientMessageId"] = clientMessageId }
        if !uploadIds.isEmpty { body["uploadIds"] = uploadIds }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let urlError as URLError {
            throw MeerBotError.network(code: urlError.code, message: urlError.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else { throw MeerBotError.invalidResponse }

        if http.statusCode >= 400 {
            var payload = Data()
            for try await byte in bytes { payload.append(byte) }
            let error = Self.decodeError(status: http.statusCode, data: payload)
            // Единственный автоматический повтор — на токен, который лечится перерегистрацией.
            // `channel_mismatch` сюда НЕ попадает (403 и другой код): токен не протух, он от
            // другого канала, и перевыпуск его не исправит.
            if Self.isRecoverableBySession(status: http.statusCode, code: error.code), allowRetry {
                invalidateToken()
                // Повтор несёт ТОТ ЖЕ `clientMessageId` и те же `uploadIds`: иначе
                // перерегистрация превратила бы одну отправку в два сообщения в треде и два
                // платных ответа модели.
                try await runStream(
                    text: text,
                    clientMessageId: clientMessageId,
                    uploadIds: uploadIds,
                    tap: tap,
                    replyToMessageId: replyToMessageId,
                    allowRetry: false,
                    allowUnavailableRetry: allowUnavailableRetry,
                    yield: yield
                )
                return
            }
            // Сервер занят (перезапуск, конфликт регистрации) и сам назвал паузу. Повтор
            // безопасен ровно здесь — до первого байта потока ответ ещё не начался.
            if http.statusCode == 503, allowUnavailableRetry {
                try await Self.waitBeforeUnavailableRetry(http)
                try await runStream(
                    text: text,
                    clientMessageId: clientMessageId,
                    uploadIds: uploadIds,
                    tap: tap,
                    replyToMessageId: replyToMessageId,
                    allowRetry: allowRetry,
                    allowUnavailableRetry: false,
                    yield: yield
                )
                return
            }
            throw error
        }

        // Отмена обязана рвать СОЕДИНЕНИЕ, а не только цикл чтения: пока запрос жив, сервер
        // генерирует (и тарифицирует) ответ, которого никто не прочитает, а `URLSession`
        // держит соединение. `stop()` и закрытие экрана происходят посреди генерации регулярно.
        let dataTask = bytes.task
        try await withTaskCancellationHandler {
            try await consume(bytes, yield: yield)
        } onCancel: {
            dataTask.cancel()
        }
    }

    private func consume(_ bytes: URLSession.AsyncBytes, yield: (StreamEvent) -> Void) async throws {
        let parser = SSEParser()
        var buffer = Data()
        buffer.reserveCapacity(4096)

        do {
            for try await byte in bytes {
                buffer.append(byte)
                guard byte == 0x0A else { continue } // граница события возможна только после \n
                for event in parser.feed(buffer) {
                    emit(event, yield: yield)
                }
                buffer.removeAll(keepingCapacity: true)
            }
        } catch let urlError as URLError {
            throw MeerBotError.network(code: urlError.code, message: urlError.localizedDescription)
        }

        if !buffer.isEmpty {
            for event in parser.feed(buffer) {
                emit(event, yield: yield)
            }
        }
        // Поток закрылся без завершающей пустой строки — добираем последний блок.
        for event in parser.flush() {
            emit(event, yield: yield)
        }
    }

    private func emit(_ raw: SSEEvent, yield: (StreamEvent) -> Void) {
        if raw.name == "routing_event" {
            if let row = ChatStreamEvent.routing(from: raw) { yield(.routing(row)) }
            return
        }
        if raw.name == "reaction" {
            if let change = ChatStreamEvent.reaction(from: raw) { yield(.reaction(change)) }
            return
        }
        guard let event = ChatStreamEvent.from(raw) else { return }
        if case let .meta(id, _) = event, id > 0 { conversationId = id }
        if case let .managerMessage(message) = event, message.messageId > 0 {
            lastMessageId = message.messageId
        }
        yield(.event(event))
        // Подтверждение приёма идёт СРАЗУ за своим `meta`: контроллер к этому моменту уже
        // применил режим и id диалога, и строка ленты ждёт только серверного id.
        if let acceptance = ChatStreamEvent.acceptance(from: raw) {
            yield(.accepted(acceptance))
        }
    }

    // MARK: Транспорт

    private func makeRequest(path: String, method: String) -> URLRequest {
        var request = URLRequest(url: config.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyCommonHeaders(&request)
        return request
    }

    private func applyCommonHeaders(_ request: inout URLRequest) {
        // Origin не шлём: мобильные роуты его не проверяют, а требование вписать
        // `https://<bundleId>` в разрешённые домены ключа было платой за чужой (виджетный)
        // контракт.
        request.setValue(config.sdkVersion, forHTTPHeaderField: "X-SDK-Version")
    }

    /// Запрос без Authorization (регистрация устройства).
    ///
    /// `retryingUnavailable` — один повтор на 503 (`Retry-After`). Включается там, где повтор
    /// не может продублировать запись: регистрация идемпотентна по `installationId`.
    private func perform(_ request: URLRequest, retryingUnavailable: Bool = false, acceptRatingConflict: Bool = false) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw MeerBotError.network(code: urlError.code, message: urlError.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw MeerBotError.invalidResponse }
        if http.statusCode >= 400 {
            // 503 сервер отдаёт, когда занят и сам называет паузу (перезапуск, конкурентная
            // регистрация того же устройства). Второй отказ отдаём наверх: дальше ждать —
            // это держать пользователя на пустом экране.
            if http.statusCode == 503, retryingUnavailable {
                try await Self.waitBeforeUnavailableRetry(http)
                return try await perform(request, retryingUnavailable: false)
            }
            if acceptRatingConflict, http.statusCode == 409,
               Self.decodeError(status: 409, data: data).code == "already_rated" { return data }
            throw Self.decodeError(status: http.statusCode, data: data)
        }
        return data
    }

    /// Потолок паузы перед повтором: дольше ждать молча нельзя — экран уже пустой.
    static let unavailableRetryCap: TimeInterval = 5

    /// Пауза перед единственным повтором после 503. Чистая функция: `jitter` (0…1) передаётся
    /// снаружи, чтобы тест считал ту же величину, что и рантайм.
    static func unavailableRetryDelay(retryAfter: String?, jitter: Double) -> TimeInterval {
        // Заголовка нет или он в форме HTTP-даты (её мобильный роут не шлёт) — секунда:
        // заметно меньше потолка и достаточно, чтобы не попасть в тот же миг перезапуска.
        let requested = retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 1
        let base = min(max(requested, 0), unavailableRetryCap)
        // Джиттер пропорционален паузе: он разводит разбуженные разом устройства, но при
        // `Retry-After: 0` (сервер готов сразу) не выдумывает ожидание из ничего.
        return base + base * 0.1 * min(max(jitter, 0), 1)
    }

    private static func waitBeforeUnavailableRetry(_ http: HTTPURLResponse) async throws {
        let delay = unavailableRetryDelay(
            retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
            jitter: Double.random(in: 0...1)
        )
        guard delay > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    /// Запрос с Authorization: 401 по протухшему JWT или снятому устройству обновляет сессию
    /// и повторяется один раз.
    private func performAuthorized(_ request: URLRequest, allowRetry: Bool = true, acceptRatingConflict: Bool = false) async throws -> Data {
        do {
            return try await perform(request, acceptRatingConflict: acceptRatingConflict)
        } catch let error as MeerBotError {
            guard
                allowRetry,
                case let .http(status, code, _) = error,
                Self.isRecoverableBySession(status: status, code: code)
            else { throw error }

            invalidateToken()
            var retry = request
            retry.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
            return try await performAuthorized(retry, allowRetry: false, acceptRatingConflict: acceptRatingConflict)
        }
    }

    /// 401, который лечит новая регистрация: протухший JWT (`jwt_*`) или токен устройства,
    /// которого больше нет (`device_not_found` — строку увёл в отставку выход или смена
    /// пользователя; `device_claim_missing` — токен старого формата). До 0.2.9 на `device_*`
    /// экран обещал «Переподключаемся…», а переподключения не было.
    static func isRecoverableBySession(status: Int, code: String) -> Bool {
        guard status == 401 else { return false }
        return code.hasPrefix("jwt_") || code == "device_not_found" || code == "device_claim_missing"
    }

    /// Ошибки платформы приходят в форме Stripe/OpenAI: `{error:{type,code,message}}`.
    /// Форма общая у обоих мобильных роутов: `widgetError` (регистрация) и `mobileChatError`
    /// (чат, история) собирают один и тот же конверт.
    static func decodeError(status: Int, data: Data) -> MeerBotError {
        guard
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let error = json["error"] as? [String: Any]
        else {
            return .http(status: status, code: "http_\(status)", message: "HTTP \(status)")
        }
        return .http(
            status: status,
            code: (error["code"] as? String) ?? "http_\(status)",
            message: (error["message"] as? String) ?? "HTTP \(status)"
        )
    }

    private static func normalize(_ error: Error) -> Error {
        if let meerBotError = error as? MeerBotError { return meerBotError }
        if let urlError = error as? URLError {
            return MeerBotError.network(code: urlError.code, message: urlError.localizedDescription)
        }
        return error
    }
}
