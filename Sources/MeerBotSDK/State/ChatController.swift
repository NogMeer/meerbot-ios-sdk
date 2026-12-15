// MeerBot iOS SDK — связка «сеть ↔ состояние экрана».
//
// Здесь живут все решения о поведении на границе сети: что делать при обрыве, когда
// догонять историю, что показывать пользователю. ChatView остаётся тонким.

import Foundation
import Combine
import OSLog
#if canImport(UIKit)
import UIKit
#endif

@MainActor
public final class ChatController: ObservableObject {

    public let store = ChatStore()
    private let client: APIClient

    /// После подтверждения отправки подсказки скрыты до следующего открытия.
    @Published public private(set) var sentSinceOpening = false
    private var screenRevision = 0

    /// Handshake выполнен — можно отправлять.
    @Published public private(set) var isReady = false
    /// Текст, который не удалось отправить: UI показывает «Повторить».
    @Published public private(set) var retryableText: String?
    // Между SSE error и завершением сверки истории повтор ещё не опубликован.
    private var failedReplyID: String?

    /// Идентификатор текущего диалога, или `nil` пока диалог не заведён (посетитель ещё не
    /// написал первым, и заводить тред не на что).
    ///
    /// Зачем публично: приложение хоста получает пуш «оператор ответил» СВОИМ бэкендом и
    /// должно уметь его подавить, если этот же диалог сейчас открыт на экране. Без этого
    /// значения приложение сравнить не с чем, и пользователь получает баннер о сообщении,
    /// которое видит прямо перед собой.
    ///
    /// ⚠️ Значение НЕПРОЗРАЧНО и действительно только в паре с каналом, которым работает
    /// SDK: у каждого канала своя последовательность id, и на бэкенде они пересекаются.
    /// Хранить его как «вечный» ключ пользователя нельзя — для адресации на своей стороне
    /// используйте идентификатор, который передали в identity-токене.
    @Published public private(set) var conversationId: Int?

    @Published public private(set) var unread: ChatUnread?
    @Published public private(set) var historyRevision = 0
    /// Только фактически подтверждённые строки, в том числе при повторе после перезапуска.
    public let readReceipts = PassthroughSubject<ChatReadResult, Never>()
    private var readSequence = 0
    private var readScope: String?
    private var readTask: Task<Void, Never>?
    private var pendingReads = Set<Int>()
    private var unreadRequest: UUID?
    private static let readLog = Logger(subsystem: "MeerBotSDK", category: "receipts")

    private var streamTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    /// Экран чата на виду. Догон крутится ТОЛЬКО когда `screenVisible && isReady`.
    private var screenVisible = false
    /// Растёт при смене identity. Задачи, начатые до неё, сверяют значение после каждого
    /// `await`: отмена не останавливает уже отправленный запрос, и без сверки его ответ —
    /// страница ПРЕЖНЕГО пользователя — лёг бы в только что очищенную ленту.
    private var identityEpoch = 0
    /// Сколько смен identity начато (`beginIdentityChange`) и ещё не применено к `APIClient`.
    ///
    /// Между очисткой ленты и применением новой identity к клиенту есть `await`. Отправка,
    /// начатая в это окно, ушла бы с ПРЕЖНЕЙ identity (или зарегистрировалась бы уже с новой
    /// и попала в новый тред) — а сброс, пришедший следом, стёр бы её из ленты. Поэтому пока
    /// счётчик не ноль, сеть не трогаем: отправка ждёт в `queuedSend`, старт — в `finish`.
    private var pendingIdentityChanges = 0
    /// Сообщение, отправленное, пока применялась смена identity. Уходит сразу после неё.
    private var queuedSend: (text: String, userMessageId: String, uploadIds: [String])?
    /// Вопросы из кабинета текущего приложения.
    @Published public private(set) var quickReplies: [QuickReply] = []
    // В истории могут прийти подтверждения отправок с прошлого открытия чата.
    // Скрываем кнопки только при подтверждении попытки из текущего открытия.
    private var awaitingDelivery = Set<String>()
    private var pendingTaps: [String: ChatTap] = [:]
    /// Файлы исходящих сообщений, ещё не загруженные или недогруженные (обрыв на upload).
    /// Ключ — id локальной строки; по нему `retry(messageId:)` повторяет загрузку.
    private var pendingUploads: [String: [OutgoingAttachment]] = [:]
    // После upload сохраняем только идентификаторы. Обрыв до подтверждения или
    // сбой генерации после него требуют того же тела запроса, даже без подписи.
    private var uploadedIds: [String: [String]] = [:]
    /// Фоновый догон остановлен: сессию не восстановила даже перерегистрация (`device_*`,
    /// `jwt_*` после повтора). Крутить его дальше — две регистрации и две истории каждые
    /// 12 секунд без шанса на успех. Снимается явным действием: показ экрана, отправка,
    /// `refresh()`.
    private var catchUpSuspended = false
    /// Номер текущей отправки — чтобы завершившаяся задача не обнулила ссылку на следующую.
    private var streamRunId = 0
    /// Сколько смен строки устройства контроллер уже применил к ленте (см. `APIClient.deviceChanges`).
    private var seenDeviceChanges = 0
    private var lifecycleSubscriptions = Set<AnyCancellable>()

    /// Периоды догона — те же, что у веб-виджета. `var` ради тестов: они ужимают их до
    /// миллисекунд, иначе проверка «ответ менеджера доехал» ждала бы шесть секунд.
    static var managerPollInterval: TimeInterval = 6
    static var idlePollInterval: TimeInterval = 12
    /// Потолок страниц за один догон: сервер отдаёт `hasMore`, но цикл не имеет права стать
    /// бесконечным — при расхождении курсора он выжег бы батарею молча.
    private static let maxCatchUpPages = 5
    /// Стартовый хвост ленты: экран открывается с последними сообщениями, а не ждёт всю
    /// переписку. Остальное — страницами `olderPageLimit` при прокрутке вверх.
    static let initialHistoryLimit = 30
    static let olderPageLimit = 30

    public init(client: APIClient) {
        self.client = client
        observeAppLifecycle()
    }

    /// Возврат приложения из фона.
    ///
    /// Подписка живёт в КОНТРОЛЛЕРЕ, а не во вью, по двум причинам. Первая: `chatController()`
    /// — задокументированная точка интеграции для хостов, которые рисуют свой UI, и поведение
    /// SDK не имеет права зависеть от того, наш ли экран на виду. Вторая: `swift test` идёт на
    /// macOS, где UIKit нет, а `scenePhase` из XCTest не подделать — метод ниже тест зовёт
    /// напрямую.
    private func observeAppLifecycle() {
        #if canImport(UIKit)
        NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.onEnterForeground() }
            }
            .store(in: &lifecycleSubscriptions)
        NotificationCenter.default
            .publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.onEnterBackground() }
            }
            .store(in: &lifecycleSubscriptions)
        #endif
    }

    /// Приложение вернулось на передний план: догоняем немедленно, не дожидаясь тика.
    func onEnterForeground() {
        // Возврат из фона — не действие пользователя в чате: остановленный догон не будим.
        guard screenVisible, isReady, !catchUpSuspended else { return }
        Task { [weak self] in await self?.catchUp(silent: true) }
        startPolling()
    }

    /// Ушли в фон: опрос останавливаем — в фоне он всё равно не даёт ничего, кроме трафика.
    func onEnterBackground() {
        stopPolling()
    }

    /// Зарегистрировать устройство и подтянуть историю треда.
    public func start() {
        let reopening = !screenVisible
        if reopening {
            awaitingDelivery.removeAll()
            sentSinceOpening = false
        }
        screenVisible = true
        // Показ экрана — явное действие: даём догону ещё одну попытку.
        catchUpSuspended = false
        // Сессия поднимется, когда смена identity дойдёт до клиента (`finishIdentityChange`):
        // сейчас регистрация ушла бы с прежней.
        guard pendingIdentityChanges == 0 else { return }
        guard startTask == nil else { return }

        // Сессия уже поднята: контроллер живёт в синглтоне SDK и переживает закрытие экрана.
        // Второй handshake не нужен (каждая регистрация — ещё один jti в Redis-allowlist и
        // upsert устройства), НО пока экран был закрыт, менеджер мог ответить. Раньше здесь
        // стоял молчаливый выход, и повторное открытие чата не перечитывало ленту вовсе.
        if isReady {
            if reopening {
                // Пауза могла длиться месяцами. Один хвост вместо обхода всех страниц since.
                let epoch = identityEpoch
                let revision = screenRevision
                startTask = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.screenRevision == revision,
                          self.identityEpoch == epoch else { return }
                    defer {
                        if revision == self.screenRevision, epoch == self.identityEpoch { self.startTask = nil }
                    }
                    do {
                        try await self.loadHistory(limit: Self.initialHistoryLimit, reopening: true)
                        guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                        if self.retryableText == nil { self.store.setError(nil) }
                    } catch {
                        guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                        self.store.setError(Self.message(for: error))
                    }
                }
            } else {
                Task { [weak self] in await self?.catchUp(silent: true) }
            }
            startPolling()
            return
        }
        let epoch = identityEpoch
        let revision = screenRevision
        startTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.screenRevision == revision,
                  self.identityEpoch == epoch else { return }
            do {
                _ = try await self.client.openSession()
                let replies = await self.client.quickReplies
                guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                self.quickReplies = replies
                self.store.setError(nil)
                // История тянется ВСЕГДА: тред мобильного канала ключуется на устройстве, и
                // регистрация про существование диалога ничего не сообщает. Пустая лента —
                // штатный ответ, а не ошибка. Оттуда же приходит режим: кто отвечает
                // пользователю (`ai` | `human`), знает только серверная строка диалога.
                try await self.loadHistory(limit: Self.initialHistoryLimit)
                guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                self.isReady = true
                self.startPolling()
            } catch {
                guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                self.isReady = false
                self.store.setError(Self.message(for: error))
            }
            self.startTask = nil
        }
    }

    public func send(_ text: String) { send(text, tap: nil) }

    public func send(quickReply: QuickReply) {
        guard quickReplies.contains(quickReply) else { return }
        send(quickReply.text, tap: .quickReply(quickReply.id))
    }

    public func reply(messageId: Int, action: MessageAction) {
        guard action.kind == .reply, store.messages.contains(where: {
            $0.serverId == messageId && $0.actions.contains(action)
        }) else { return }
        send(action.text, tap: .reply(messageId: messageId, buttonId: action.id))
    }

    public func recordClick(messageId: Int, buttonId: String? = nil, attachmentId: String? = nil) {
        let epoch = identityEpoch
        Task {
            guard identityEpoch == epoch else { return }
            do {
                _ = try await client.action(messageId: messageId, buttonId: buttonId, attachmentId: attachmentId)
            } catch {
                Logger(subsystem: "MeerBotSDK", category: "actions")
                    .warning("Не удалось зарегистрировать нажатие: \((error as? MeerBotError)?.code ?? "unknown", privacy: .public)")
            }
        }
    }

    public func rate(messageId: Int, buttonId: String, value: Int) async throws {
        let epoch = identityEpoch
        guard let result = try await client.action(messageId: messageId, buttonId: buttonId, value: value),
              identityEpoch == epoch else { throw MeerBotError.cancelled }
        store.applyRating(messageId: messageId, buttonId: buttonId, value: result)
    }

    @Published public private(set) var pendingReactions = Set<Int>()

    public func setReaction(messageId: Int, emoji: String?) async throws {
        guard store.messages.contains(where: { $0.quote?.id == messageId }),
              pendingReactions.insert(messageId).inserted else { throw MeerBotError.cancelled }
        let epoch = identityEpoch
        defer { if identityEpoch == epoch { pendingReactions.remove(messageId) } }
        let device = seenDeviceChanges
        try await client.setReaction(messageId: messageId, emoji: emoji)
        let revision = await client.deviceChanges
        guard identityEpoch == epoch, device == revision else { throw MeerBotError.cancelled }
        store.applyReaction(messageId: messageId, emoji: emoji)
    }

    private func send(_ text: String, tap: ChatTap?, replyTo: MessageQuote? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !store.sending, store.mode != .closed else { return }
        retryableText = nil
        let userMessage = store.appendUserMessage(trimmed, replyTo: replyTo)
        pendingTaps[userMessage.id] = tap
        run(text: trimmed, userMessageId: userMessage.id)
    }

    /// Отправить сообщение с вложениями. Файлы сперва грузятся (`POST /mobile/upload`), затем
    /// сообщение уходит с их `uploadIds`. Текст может быть пустым, если вложение есть.
    ///
    /// Порядок ради shadow-путей: оптимистичная строка появляется СРАЗУ (с локальными
    /// превью-плашками), загрузка идёт следом. Сбой загрузки — строка помечается
    /// недоставленной, текст НЕ теряется (лежит в строке), «Повторить» повторяет и загрузку.
    public func send(_ text: String, attachments: [OutgoingAttachment]) {
        send(text, attachments: attachments, replyTo: nil)
    }

    /// При устаревшей цитате хост сохраняет черновик и предлагает выбрать сообщение заново.
    @discardableResult
    public func send(_ text: String, attachments: [OutgoingAttachment] = [], replyTo: MessageQuote?) -> Bool {
        guard !store.sending, store.mode != .closed else { return false }
        if let replyTo, !store.messages.contains(where: { $0.quote == replyTo }) { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard attachments.count <= APIClient.maxAttachments else {
            store.setError("Можно приложить до \(APIClient.maxAttachments) файлов. Разделите их на несколько сообщений.")
            return false
        }
        let files = attachments
        guard files.isEmpty == false else {
            guard !trimmed.isEmpty else { return false }
            send(trimmed, tap: nil, replyTo: replyTo)
            return true
        }
        retryableText = nil
        let previews = files.map { file in
            let item = Attachment(mediaId: "", kind: file.kind, mime: file.mime, fileName: file.fileName, size: file.data.count)
            if file.kind == "image" || file.kind == "document" {
                store.mediaCache.setObject(file.data as NSData, forKey: item.id as NSString, cost: file.data.count)
            }
            return item
        }
        let userMessage = store.appendUserMessage(trimmed, attachments: previews, replyTo: replyTo)
        pendingUploads[userMessage.id] = files
        runWithAttachments(text: trimmed, userMessageId: userMessage.id)
        return true
    }

    /// Скачать байты вложения для показа (картинка). Проксирует к клиенту, чтобы вью не знали
    /// ни про baseURL, ни про токен.
    public func loadMedia(messageId: Int, mediaId: String) async throws -> Data {
        try await client.mediaData(messageId: messageId, mediaId: mediaId)
    }

    /// До прихода серверного mediaId не отправляем локальный UUID в API.
    func attachmentData(messageId: Int?, attachment: Attachment) async throws -> Data {
        try Task.checkCancellation()
        let cache = store.mediaCache
        if attachment.mediaId.isEmpty {
            if let bytes = cache.object(forKey: attachment.id as NSString) { return bytes as Data }
            // При отправке нескольких больших файлов NSCache может вытеснить первый
            // раньше, чем завершится его загрузка. Не копируем уже имеющиеся байты.
            for (id, files) in pendingUploads {
                if let row = store.messages.first(where: { $0.id == id }),
                   let index = row.attachments.firstIndex(where: { $0.id == attachment.id }),
                   files.indices.contains(index) { return files[index].data }
            }
            throw MeerBotError.invalidResponse
        }
        guard let messageId else { throw MeerBotError.invalidResponse }
        let key = "\(messageId)/\(attachment.mediaId)" as NSString
        if let bytes = cache.object(forKey: key) { return bytes as Data }
        let data = try await loadMedia(messageId: messageId, mediaId: attachment.mediaId)
        try Task.checkCancellation()
        guard cache === store.mediaCache else { throw CancellationError() }
        guard !data.isEmpty else { throw MeerBotError.invalidResponse }
        if attachment.kind == "image" {
            cache.setObject(data as NSData, forKey: key, cost: data.count)
        }
        return data
    }

    /// Повторить последнюю неудачную отправку.
    ///
    /// Повторяется СТРОКА ленты, помеченная недоставленной, и её же текст. Нет такой строки —
    /// повторять нечего: пометку снимает только слияние, узнавшее сообщение на сервере. Раньше
    /// здесь стоял запасной `send(text)`, и «Повторить» после такого слияния отправлял уже
    /// доставленное сообщение второй раз — с дублем в треде и вторым платным ответом модели.
    ///
    /// Условие — именно недоставленная строка, а не `retryableText`: повтор доступен и тапом по
    /// пузырю, где баннера с текстом ошибки нет.
    public func retry() {
        if !isReady, retryableText == nil { start(); return }
        guard let failed = store.messages.last(where: { $0.canRetry && $0.role == "user" }) else { return }
        retry(messageId: failed.id)
    }

    /// Повторить КОНКРЕТНОЕ недоставленное сообщение (тап по пузырю).
    ///
    /// Отправка уже идёт или диалог закрыт — повтор молча игнорируется: второй поток поверх
    /// первого сломал бы и `sending`, и плейсхолдер ответа.
    public func retry(messageId: String) {
        guard !store.sending, store.mode != .closed else { return }
        guard
            let message = store.messages.first(where: { $0.id == messageId }),
            message.role == "user",
            message.canRetry
        else { return }
        retryableText = nil
        store.setFailed(id: messageId, false)
        // Осталась незавершённая загрузка вложений — повторяем её, а не только отправку текста.
        if pendingUploads[messageId] != nil {
            runWithAttachments(text: message.content, userMessageId: messageId)
        } else {
            run(text: message.content, userMessageId: messageId, uploadIds: uploadedIds[messageId] ?? [])
        }
    }

    /// Загрузить вложения строки и отправить сообщение с их `uploadIds`. Сбой загрузки не
    /// теряет ни текст, ни файлы: строка остаётся недоставленной, `pendingUploads` — для повтора.
    private func runWithAttachments(text: String, userMessageId: String) {
        guard let files = pendingUploads[userMessageId], !files.isEmpty else {
            pendingUploads[userMessageId] = nil
            run(text: text, userMessageId: userMessageId)
            return
        }
        // Ждёт применения смены identity — уйдёт (вместе с загрузкой) после неё.
        if pendingIdentityChanges > 0 {
            store.setError(nil)
            store.setSending(true)
            queuedSend = (text, userMessageId, [])
            return
        }
        store.setError(nil)
        store.setSending(true)
        let epoch = identityEpoch
        Task { [weak self] in
            guard let self else { return }
            do {
                var uploadIds: [String] = []
                for file in files {
                    let result = try await self.client.uploadAttachment(
                        data: file.data, fileName: file.fileName, mime: file.mime
                    )
                    guard self.identityEpoch == epoch else { return }
                    uploadIds.append(result.uploadId)
                }
                guard self.identityEpoch == epoch else { return }
                self.uploadedIds[userMessageId] = uploadIds
                self.pendingUploads[userMessageId] = nil
                self.run(text: text, userMessageId: userMessageId, uploadIds: uploadIds)
            } catch {
                guard self.identityEpoch == epoch else { return }
                // Файл не загрузился: сообщение недоставлено, текст и файлы остаются для повтора.
                self.store.setSending(false)
                self.store.setFailed(id: userMessageId, true)
                self.store.setError(Self.message(for: error))
                self.retryableText = text
            }
        }
    }

    /// Открыть диалог по deep link из пуша.
    ///
    /// У мобильного канала тред один и ключуется на устройстве, поэтому «открыть другой
    /// диалог» здесь означает «подтянуть свежую ленту»: id из пуша только запоминается —
    /// чтобы приложение могло сверять его с открытым экраном — и в запрос не уходит.
    public func openConversation(id: Int) {
        // Пуш пришёл посреди смены identity — он адресован прежнему человеку. Лента нового
        // поднимется сама, когда смена применится.
        guard pendingIdentityChanges == 0 else { return }
        // Эпоха — на момент ВЫЗОВА: взятая внутри задачи, она оказалась бы уже новой, и id
        // диалога прежнего пользователя лёг бы в сессию следующего.
        let epoch = identityEpoch
        Task { [weak self] in
            guard let self else { return }
            guard self.identityEpoch == epoch else { return }
            await self.client.setConversationId(id)
            guard self.identityEpoch == epoch else { return }
            self.conversationId = id
            do {
                try await self.loadHistory()
                guard self.identityEpoch == epoch else { return }
                self.store.setError(nil)
            } catch {
                guard self.identityEpoch == epoch else { return }
                self.store.setError(Self.message(for: error))
            }
        }
    }

    /// Привести ленту к серверной, не открывая новый диалог и не перерегистрируя устройство.
    ///
    /// Когда звать: приложение вернулось на передний план либо его бэкенд получил вебхук
    /// `manager_reply` и разбудил приложение пушем. Своей отправки пушей у платформы нет —
    /// ответ менеджера уходит вебхуком на бэкенд интегратора, и он же адресует пуш.
    ///
    /// Отличие от `openConversation(id:)`: тот запоминает id из пуша (чтобы хост мог сверить
    /// его с открытым экраном) и перечитывает ленту целиком, этот догоняет текущую по курсору
    /// и id не трогает. Тред у канала один, поэтому ни тот, ни другой его не переключает.
    /// Паритет с Android (`MeerBot.refresh()`).
    public func refresh() {
        catchUpSuspended = false
        Task { [weak self] in
            guard let self else { return }
            await self.catchUp(silent: false)
            // Догон удался — возвращаем фоновый опрос, если его останавливал отказ сессии.
            if self.screenVisible, self.isReady, !self.catchUpSuspended { self.startPolling() }
        }
    }

    /// Обновление счётчика не открывает экран и не сдвигает курсор ленты.
    public func refreshUnread() async {
        guard pendingIdentityChanges == 0, unreadRequest == nil else { return }
        let epoch = identityEpoch
        let request = UUID()
        unreadRequest = request
        defer { if unreadRequest == request { unreadRequest = nil } }
        let sequence = store.nextReactionSequence()
        do {
            let page = try await client.history(limit: 1)
            guard epoch == identityEpoch, !Task.isCancelled else { return }
            let changed = await applyDeviceChangeIfNeeded()
            guard epoch == identityEpoch, !Task.isCancelled else { return }
            if changed && screenVisible { try await loadHistory(); return }
            updateUnread(page, sequence: sequence)
        } catch {
            guard epoch == identityEpoch, !Task.isCancelled else { return }
            Self.readLog.warning("Счётчик чата недоступен: \((error as? MeerBotError)?.code ?? "transport", privacy: .public)")
        }
    }

    /// UI зовёт только после непрерывного показа входящего сообщения.
    public func markRead(messageId: Int) {
        guard screenVisible, isReady, pendingIdentityChanges == 0,
              let thread = unread?.conversationId, thread == conversationId, readScope != nil,
              store.messages.contains(where: { $0.serverId == messageId && $0.canMarkRead }),
              pendingReads.insert(messageId).inserted else { return }
        persistReads()
        flushReads()
    }

    private var readKey: String? {
        guard let scope = readScope, let thread = unread?.conversationId else { return nil }
        return "meerbot.read.\(scope).\(thread)"
    }

    private func persistReads() {
        guard let key = readKey else { return }
        if pendingReads.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(Array(pendingReads), forKey: key) }
    }

    private func resetUnread() {
        unreadRequest = nil
        readTask?.cancel()
        readTask = nil
        pendingReads.removeAll()
        readScope = nil
        unread = nil
    }

    private func updateUnread(_ page: HistoryPage, sequence: Int) {
        guard sequence > readSequence, let state = page.unread, let scope = page.receiptScope else { return }
        readSequence = sequence
        let changed = readScope != scope || unread?.conversationId != state.conversationId
        if changed {
            resetUnread()
            readScope = scope
        }
        if unread != state { unread = state }
        if let id = state.conversationId, conversationId != id { conversationId = id }
        if changed, let key = readKey, let saved = UserDefaults.standard.array(forKey: key) as? [Int] {
            pendingReads = Set(saved.filter { $0 > 0 && $0 <= Int32.max })
        }
        var known: [Int: Date] = [:]
        for row in page.messages where row.role == "assistant" { known[row.id] = row.visitorFirstReadAt }
        if !known.isEmpty {
            store.applyReceipts(known)
            readReceipts.send(ChatReadResult(unread: state, receipts: known))
        }
        flushReads()
    }

    private func flushReads() {
        guard readTask == nil, !pendingReads.isEmpty, let thread = unread?.conversationId,
              let scope = readScope, thread == conversationId else { return }
        let epoch = identityEpoch
        readTask = Task { [weak self] in
            // Строки одного кадра уходят пакетом. Запись на диск уже состоялась.
            do { try await Task.sleep(nanoseconds: 60_000_000) } catch { return }
            guard let self, !Task.isCancelled, epoch == self.identityEpoch else { return }
            defer { if !Task.isCancelled { self.readTask = nil } }
            while !self.pendingReads.isEmpty, !Task.isCancelled, self.conversationId == thread {
                let batch = Array(self.pendingReads.sorted().prefix(50))
                do {
                    let result = try await self.client.markRead(conversationId: thread, messageIds: batch, scope: scope)
                    guard epoch == self.identityEpoch, !Task.isCancelled, self.conversationId == thread else { return }
                    self.pendingReads.subtract(result.receipts.keys)
                    self.persistReads()
                    self.store.applyReceipts(result.receipts)
                    // GET, начатый до завершения записи, может принести старый счётчик.
                    self.readSequence = self.store.nextReactionSequence()
                    if self.unread != result.unread { self.unread = result.unread }
                    self.readReceipts.send(result)
                    guard result.receipts.count == batch.count else {
                        Self.readLog.warning("Часть прочтений не подтверждена, повтор после сверки истории")
                        return
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    Self.readLog.warning("Прочтения сохранены до следующей сверки: \((error as? MeerBotError)?.code ?? "transport", privacy: .public)")
                    return
                }
            }
        }
    }

    public func stop() {
        screenVisible = false
        screenRevision += 1
        sentSinceOpening = false
        awaitingDelivery.removeAll()
        store.retainTail(Self.initialHistoryLimit)
        store.setLoadingOlder(false)
        stopPolling()
        streamTask?.cancel()
        streamTask = nil
        startTask?.cancel()
        startTask = nil
        store.setSending(false)
        // Отправка ждала смены identity, а экран закрыли: уйти ей теперь не с чего. Молча
        // пропасть она не имеет права — остаётся в ленте недоставленной, с «Повторить».
        if let queued = queuedSend {
            queuedSend = nil
            store.setFailed(id: queued.userMessageId, true)
            retryableText = queued.text
        }
        // `isReady` СОЗНАТЕЛЬНО не сбрасываем: сессия остаётся живой, и следующее открытие
        // экрана обойдётся догоном вместо новой регистрации устройства.
    }

    /// Сменился пользователь (`MeerBot.identify`): переписка прежнего человека не должна
    /// остаться на экране. Задачи отменяются, лента чистится (приветствие хоста остаётся),
    /// сессия считается закрытой.
    ///
    /// Звать СИНХРОННО в момент смены, ДО применения identity к `APIClient`; после
    /// применения — `finishIdentityChange()`. Между ними контроллер в сеть не ходит.
    func beginIdentityChange() {
        pendingIdentityChanges += 1
        identityEpoch += 1
        resetUnread()
        stopPolling()
        streamTask?.cancel()
        streamTask = nil
        startTask?.cancel()
        startTask = nil
        // Сообщение, ждавшее ПРЕДЫДУЩУЮ смену (вторая смена пришла, пока первая применялась),
        // отбрасывается СОЗНАТЕЛЬНО, а не помечается недоставленным, как при `stop()`. Его
        // набрал человек, чья лента сейчас стирается: оставить строку с «Повторить» значит
        // показать его текст следующему и дать отправить в свой тред. Сообщить об отказе тоже
        // некому — прежнего пользователя на экране уже нет. Строку и `sending` снимает сброс
        // ленты ниже.
        queuedSend = nil
        // Файлы прежнего человека не должны пережить смену: его лента стирается ниже.
        pendingUploads.removeAll()
        uploadedIds.removeAll()
        quickReplies.removeAll()
        sentSinceOpening = false
        awaitingDelivery.removeAll()
        pendingTaps.removeAll()
        pendingReactions.removeAll()
        store.resetForIdentityChange()
        isReady = false
        retryableText = nil
        conversationId = nil
        catchUpSuspended = false
    }

    /// Новая identity применена к `APIClient`. Открытый экран переподключается уже с ней,
    /// закрытый в сеть не ходит и поднимет сессию при следующем показе.
    func finishIdentityChange() {
        guard pendingIdentityChanges > 0 else { return }
        pendingIdentityChanges -= 1
        guard pendingIdentityChanges == 0 else { return }
        if screenVisible { start() }
        if let queued = queuedSend {
            queuedSend = nil
            // Строку с ещё не загруженными файлами доводим через загрузку; остальные — обычным
            // путём с уже полученными `uploadIds`.
            if pendingUploads[queued.userMessageId] != nil {
                runWithAttachments(text: queued.text, userMessageId: queued.userMessageId)
            } else {
                run(text: queued.text, userMessageId: queued.userMessageId, uploadIds: queued.uploadIds)
            }
        }
    }

    /// Смена identity целиком — для случаев, когда новая identity уже применена к клиенту.
    func resetForIdentityChange() {
        beginIdentityChange()
        finishIdentityChange()
    }

    // MARK: - Догон ленты

    /// Пока экран открыт, лента подтягивается сама.
    ///
    /// Это ЕДИНСТВЕННЫЙ надёжный канал «менеджер ответил → пользователь увидел»: поток
    /// живёт только на время ответа бота, а пуш зависит от бэкенда интегратора. Период
    /// пересчитывается на каждом витке, поэтому переход диалога к человеку ускоряет догон
    /// со следующего тика, без пересоздания задачи.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Не удерживаем закрытый контроллер во время паузы. Иначе через 6–12 с
                // он делает ещё один запрос истории даже после уничтожения экрана и хоста.
                guard let mode = self?.store.mode else { return }
                let interval = mode == .human || mode == .pendingEscalation
                    ? Self.managerPollInterval : Self.idlePollInterval
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch { return }
                await self?.catchUp(silent: true)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Подтянуть всё, что появилось после нашего курсора.
    ///
    /// `silent` — фоновый тик: его ошибки НЕ красят экран. Оборванная сеть у человека,
    /// который просто смотрит на переписку, не повод показывать ему «нет связи»; настоящую
    /// ошибку он и так увидит при отправке.
    ///
    /// Во время отправки догон не идёт: серверная страница принесла бы половину ещё
    /// стримящегося ответа и подралась бы с плейсхолдером.
    private func catchUp(silent: Bool) async {
        guard isReady, !store.sending, !catchUpSuspended, !Task.isCancelled else { return }
        let epoch = identityEpoch

        do {
            for _ in 0..<Self.maxCatchUpPages {
                // Отмена проверяется ПЕРЕД каждой страницей: закрытый экран не должен
                // дочитывать длинную ленту. Уже отправленный запрос при этом долетит —
                // оборвать его на полпути нечем, да и незачем: ответ просто отбрасывается.
                if Task.isCancelled { return }
                let cursor = store.lastServerMessageId
                let sequence = store.nextReactionSequence()
                let page = try await client.history(since: cursor > 0 ? cursor : nil, limit: 50,
                                                    reactionIds: store.nextReactionIds())
                guard identityEpoch == epoch else { return }
                // Устройство сменило строку: курсор относился к прежнему диалогу, и страница,
                // прочитанная по нему, к новому не подходит — читаем историю целиком.
                let changed = await applyDeviceChangeIfNeeded()
                guard identityEpoch == epoch, !Task.isCancelled else { return }
                if changed {
                    try await loadHistory()
                    return
                }
                store.setMode(page.mode, fromHistory: sequence)
                mergeServerPage(page, sequence: sequence)
                // Без курсора сервер отдал хвост: `hasMore` значит «выше есть старее», а не
                // «догоняй дальше» — новее хвоста ничего нет, а старое подгрузит прокрутка.
                if cursor <= 0 {
                    store.setHasOlder(page.hasMore)
                    break
                }
                if !page.hasMore { break }
            }
            // Баннер снимаем только если повторять нечего: иначе с экрана исчезла бы кнопка
            // «Повторить» вместе с сообщением о том, почему она там.
            if let id = failedReplyID, store.isIdConfirmed(id), !store.isSettled(id) { return }
            if retryableText == nil { store.setError(nil) }
        } catch {
            guard identityEpoch == epoch else { return }
            // Сессию не восстановила даже перерегистрация с повтором (они уже были внутри
            // `history`). Следующий тик кончится тем же — останавливаемся и говорим об этом
            // даже фоновому догону: иначе лента молча перестаёт обновляться.
            if Self.isSessionLost(error) {
                catchUpSuspended = true
                stopPolling()
                store.setError(Self.message(for: error))
                return
            }
            guard !silent else { return }
            store.setError(Self.message(for: error))
        }
    }

    /// 401, который клиент уже пытался вылечить перерегистрацией (см.
    /// `APIClient.isRecoverableBySession`), — до контроллера он доходит только после неудачи.
    private static func isSessionLost(_ error: Error) -> Bool {
        guard case let .http(status, code, _) = error as? MeerBotError else { return false }
        return APIClient.isRecoverableBySession(status: status, code: code)
    }

    // MARK: - Поток

    private func run(text: String, userMessageId: String, uploadIds: [String] = []) {
        if pendingIdentityChanges > 0 {
            // Сообщение остаётся в ленте и уйдёт, как только смена identity применится
            // (`finishIdentityChange`); `sending` не даёт отправить второе поверх.
            queuedSend = (text, userMessageId, uploadIds)
            store.setError(nil)
            store.setSending(true)
            return
        }
        streamTask?.cancel()
        store.setError(nil)
        store.setSending(true)
        if !sentSinceOpening { awaitingDelivery.insert(userMessageId) }
        let placeholder = store.appendAssistantPlaceholder()

        let epoch = identityEpoch
        streamRunId += 1
        failedReplyID = nil
        let runId = streamRunId
        // Идентификатор отправки: сервер запишет сообщение под ним и узнает повтор, поэтому
        // «Повторить» после обрыва не создаёт второго сообщения и второго платного ответа.
        let clientMessageId = Self.clientMessageId(for: userMessageId)
        let replyToMessageId = store.messages.first(where: { $0.id == userMessageId })?.replyTo?.id
        streamTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.streamRunId == runId { self.failedReplyID = nil }
            }
            // Сервер закончил ответ сам (`[DONE]`, ошибка, таймаут, рестарт) — отличает
            // завершённый поток от оборванного отменой.
            var serverFinished = false
            do {
                for try await event in await self.client.sendMessage(
                    text, clientMessageId: clientMessageId, uploadIds: uploadIds, tap: self.pendingTaps[userMessageId],
                    replyToMessageId: replyToMessageId
                ) {
                    // Смена identity отменяет задачу, но кадр, уже лежащий в буфере потока,
                    // мог бы дойти — в ленту нового пользователя.
                    guard self.identityEpoch == epoch else { return }
                    if self.handle(event, userMessageId: userMessageId, placeholderId: placeholder.id) {
                        serverFinished = true
                    }
                }
                guard self.identityEpoch == epoch else { return }
                // Отмена потребителем (`stop()` — экран закрыли) заканчивает `AsyncThrowingStream`
                // НЕ ошибкой, а обычным концом цикла. Без этой ветки она проходила как успех:
                // сообщение, чья регистрация ещё шла, пропадало без пометки, а в ленте
                // оставался недописанный пузырь.
                if Task.isCancelled, !serverFinished {
                    self.settleCancelledSend(
                        text: text,
                        userMessageId: userMessageId,
                        placeholderId: placeholder.id,
                        runId: runId
                    )
                    if self.streamRunId == runId { self.streamTask = nil }
                    return
                }
                self.store.finalizeAssistant(id: placeholder.id)
                self.store.dropEmptyPlaceholder(id: placeholder.id)
                self.store.setSending(false)
                // Отправка прошла — сессия жива: снимаем остановку догона, если она была.
                if self.catchUpSuspended {
                    self.catchUpSuspended = false
                    if self.screenVisible, self.isReady { self.startPolling() }
                }
                // Разовый догон сразу после потока: он проставляет серверные id только что
                // отправленному сообщению и ответу. Без него первый же тик поллинга принёс бы
                // обе строки как «новые», и слияние держалось бы на совпадении текста.
                await self.catchUp(silent: true)
                guard self.identityEpoch == epoch else { return }
                // Поток закончился, а ответа нет: сервер сохранил сообщение и сорвался
                // (`generation_failed`, таймаут жизни потока). Сообщение при этом ДОШЛО —
                // повтор идемпотентен по `clientMessageId` и либо догенерирует ответ, либо
                // отдаст уже сохранённый.
                if self.replyMissing(placeholderId: placeholder.id) {
                    self.offerRetryIfUnanswered(userMessageId: userMessageId, text: text, runId: runId)
                }
            } catch {
                guard self.identityEpoch == epoch else { return }
                await self.handleFailure(
                    error,
                    text: text,
                    userMessageId: userMessageId,
                    placeholderId: placeholder.id,
                    runId: runId
                )
            }
            // Обнуляем ссылку, только если она всё ещё указывает на ЭТУ задачу: иначе
            // отправка, начатая следом, потеряла бы возможность быть отменённой. Сверка по
            // номеру, а не по самой задаче: захват изменяемой ссылки на задачу в её же
            // замыкании Swift 6 запрещает.
            if self.streamRunId == runId { self.streamTask = nil }
        }
    }

    /// - Returns: `true` — событие завершает ответ со стороны сервера.
    private func handle(_ event: StreamEvent, userMessageId: String, placeholderId: String) -> Bool {
        switch event {
        case let .event(published):
            return handle(published, userMessageId: userMessageId, placeholderId: placeholderId)

        case let .routing(item):
            store.appendRoutingEvent(Self.mapMessage(item))
            return false

        case let .reaction(change):
            store.applyReactions(change, sequence: store.nextReactionSequence())
            return false

        case let .accepted(acceptance):
            // Сервер прислал `clientMessageId` — он умеет идемпотентную отправку, и текстовое
            // сопоставление своих сообщений ленте больше не нужно.
            store.noteClientIdsSupported()
            guard acceptance.clientMessageId.caseInsensitiveCompare(userMessageId) == .orderedSame
            else { return false }
            // Сообщение записано. Дальше обрыв уже не повод показывать «не отправлено» без
            // проверки: повтор не создаст второй строки, а ответ может приехать догоном.
            confirmDelivery(userMessageId)
            pendingTaps[userMessageId] = nil
            store.confirmUserMessage(localId: userMessageId, serverId: acceptance.userMessageId)
            return false
        }
    }

    private func handle(_ event: ChatStreamEvent, userMessageId: String, placeholderId: String) -> Bool {
        switch event {
        case let .meta(id, mode):
            // Первое сообщение в новом треде: диалог заводит сервер и сообщает его id
            // именно здесь. До этого события `conversationId` пуст — это не ошибка.
            // `-1` парсер отдаёт, когда поля в событии не было вовсе (см. ChatStreamEvent).
            if id > 0 { conversationId = id }
            store.setMode(mode)
            return false

        case let .contentDelta(text):
            store.updateAssistantContent(id: placeholderId, delta: text)
            return false

        case .done:
            confirmDelivery(userMessageId)
            store.finalizeAssistant(id: placeholderId)
            store.dropEmptyPlaceholder(id: placeholderId)
            store.setSending(false)
            return true

        case let .managerMessage(message):
            if message.isBroadcast {
                // Рассылка — не реплика оператора: индикатор «печатает» не трогаем, автора
                // «оператор» не ставим.
                store.appendBroadcastMessage(
                    content: message.text,
                    serverId: message.messageId > 0 ? message.messageId : nil,
                    attachments: message.attachments,
                    buttons: message.buttons,
                    actions: message.actions,
                    replyTo: message.replyTo,
                    reaction: message.reaction,
                    managerReaction: message.managerReaction
                )
                return false
            }
            store.appendOperatorMessage(
                content: message.text,
                authorName: message.authorName,
                serverId: message.messageId > 0 ? message.messageId : nil,
                attachments: message.attachments,
                replyTo: message.replyTo,
                reaction: message.reaction,
                managerReaction: message.managerReaction
            )
            store.setOperatorTyping(nil)
            return false

        case .escalation:
            store.setMode(.pendingEscalation)
            return false

        case let .forwardedToManager(mode):
            store.setMode(mode)
            return false

        case .heartbeat:
            // Живое соединение — снимаем баннер предыдущей ошибки.
            store.setError(nil)
            return false

        case let .serverError(code, message):
            store.finalizeAssistant(id: placeholderId)
            store.dropEmptyPlaceholder(id: placeholderId)
            store.setSending(false)
            if replyMissing(placeholderId: placeholderId) { failedReplyID = userMessageId }
            store.setError(MeerBotError.stream(code: code, message: message).userMessage)
            return true

        case .timeout:
            store.finalizeAssistant(id: placeholderId)
            store.setSending(false)
            return true

        case .shutdown:
            // Плановый рестарт сервера — не сетевой сбой. Ответ уже могли дописать в БД.
            // История вливается, а не заменяет ленту, поэтому недописанный пузырь убираем
            // сами, если сервер ответ дописал. Смена identity между этими шагами безопасна:
            // `loadHistory` сверяет эпоху, а id сообщений прежней ленты в новой не найдутся.
            store.finalizeAssistant(id: placeholderId)
            store.setSending(false)
            Task {
                try? await self.loadHistory()
                _ = self.settleInterruptedReply(userMessageId: userMessageId, placeholderId: placeholderId)
            }
            return true

        case .unknown:
            return false
        }
    }

    /// Обрыв или ошибка транспорта. Частично полученный текст НЕ выбрасываем, состояние
    /// пытаемся привести к серверному: если диалог уже заведён — перечитываем ленту.
    private func handleFailure(
        _ error: Error,
        text: String,
        userMessageId: String,
        placeholderId: String,
        runId: Int
    ) async {
        // Отменили САМУ отправку (`stop()`, новая отправка): смену identity отсекла сверка
        // эпохи до вызова. Разбор — тот же, что у отмены, закончившей поток без ошибки.
        // `.cancelled` при живой задаче — это исчерпанные попытки регистрации: запрос не ушёл,
        // и он идёт по обычной ветке ниже — к «Повторить».
        if Task.isCancelled {
            settleCancelledSend(
                text: text,
                userMessageId: userMessageId,
                placeholderId: placeholderId,
                runId: runId
            )
            return
        }

        let current = streamRunId == runId
        if current { store.setSending(false) }
        store.finalizeAssistant(id: placeholderId)
        store.dropEmptyPlaceholder(id: placeholderId)
        if let failure = error as? MeerBotError, failure.code == "attachment_not_found",
           uploadedIds.removeValue(forKey: userMessageId) != nil {
            // Сервер явно отклонил uploadId до приёма. Не отправлять текст отдельно
            // и не предлагать повтор запроса, который уже не может пройти.
            store.markAttachmentExpired(id: userMessageId)
            if current { retryableText = nil }
            return
        }
        if current { store.setError(Self.message(for: error)) }
        let epoch = identityEpoch

        // Диалог мог быть уже заведён, а ответ — дописан сервером, пока рвалось соединение.
        // Историю вливаем, а доставкой считаем только эхо ЭТОГО сообщения с ответом после
        // него. Раньше хватало «лента кончается ответом»: прошлый ответ бота выдавал
        // недошедшее сообщение за доставленное, замена ленты убирала его, и «Повторить» не было.
        let sequence = store.nextReactionSequence()
        if await client.conversationId != nil, let page = try? await client.history(reactionIds: store.nextReactionIds()) {
            guard identityEpoch == epoch else { return }
            await applyDeviceChangeIfNeeded()
            guard identityEpoch == epoch else { return }
            // Режим — из истории: «диалог у менеджера» означает, что ответа от модели не будет
            // вовсе, и сообщение считается устроенным без ответа.
            store.setMode(page.mode, fromHistory: sequence)
            mergeServerPage(page, sequence: sequence)
            if settleInterruptedReply(userMessageId: userMessageId, placeholderId: placeholderId) {
                return
            }
        }
        guard identityEpoch == epoch else { return }

        settleUndelivered(text: text, userMessageId: userMessageId, applyBanner: current)
    }

    /// Что показать про сообщение, чья отправка кончилась ничем.
    ///
    /// Сервер подтвердил приём по `clientMessageId` — решает `isSettled`: за сообщением уже
    /// есть строка (или диалог у менеджера) → пользователю повторять нечего; строки нет →
    /// «Повторить» безопасно, потому что повтор идемпотентен.
    ///
    /// Подтверждения не было (старый сервер, хост со своими id) — прежнее осторожное правило:
    /// доставкой считается только эхо, узнанное слиянием.
    private func settleUndelivered(text: String, userMessageId: String, applyBanner: Bool) {
        if store.isIdConfirmed(userMessageId) {
            guard !store.isSettled(userMessageId) else { return }
        } else if isDelivered(userMessageId) {
            // Эхо сообщения уже в ленте (его принесла стартовая история или сверка выше), а
            // ответа ещё нет: сообщение ДОСТАВЛЕНО, ответ приедет догоном. «Повторить» здесь
            // отправил бы его второй раз — дубль в треде и второй платный ответ модели.
            return
        }
        store.setFailed(id: userMessageId, true)
        if applyBanner { retryableText = text }
    }

    /// Сервер сохранил сообщение, но ответа так и не дал. Повтор идемпотентен, поэтому
    /// предлагаем его — но только пока за сообщением в треде ничего нет.
    private func offerRetryIfUnanswered(userMessageId: String, text: String, runId: Int) {
        guard store.isIdConfirmed(userMessageId), !store.isSettled(userMessageId) else { return }
        store.setFailed(id: userMessageId, true)
        if streamRunId == runId { retryableText = text }
    }

    /// Ответа на отправку в ленте нет: пузырь пуст или его уже убрали.
    private func replyMissing(placeholderId: String) -> Bool {
        store.messages.first(where: { $0.id == placeholderId })?.content.isEmpty ?? true
    }

    /// `clientMessageId` для отправки: id локальной строки в нижнем регистре.
    ///
    /// Строку мог создать хост со своим идентификатором — тогда идентификатора у отправки нет
    /// и сервер идёт прежним путём: контракт требует UUID, а придумывать за хост новый id
    /// нельзя, повтор должен нести ТОТ ЖЕ идентификатор.
    private static func clientMessageId(for localId: String) -> String? {
        guard UUID(uuidString: localId) != nil else { return nil }
        return localId.lowercased()
    }

    /// Сервер выдал устройству другую строку: прежний диалог, курсор и серверные id к новой не
    /// относятся. Сбрасываем ленту и читаем историю заново (полностью, не `since=`).
    ///
    /// - Returns: `true` — сброс выполнен.
    @discardableResult
    private func applyDeviceChangeIfNeeded() async -> Bool {
        let changes = await client.deviceChanges
        guard changes != seenDeviceChanges else { return false }
        seenDeviceChanges = changes
        store.resetForDeviceChange()
        resetUnread()
        conversationId = nil
        return true
    }

    /// Отправку отменили изнутри приложения — закрыли экран (`stop()`) или начали новую.
    ///
    /// Разбор тот же, что у сообщения, ждавшего смены identity при закрытии экрана
    /// (`stop()`): сообщение без серверного эха считается НЕДОСТАВЛЕННЫМ — дошёл ли запрос,
    /// не знает никто, а молча пропасть оно не имеет права. Если запрос всё же дошёл, догон
    /// при следующем показе экрана узнает эхо, снимет пометку и уберёт «Повторить»
    /// (`mergeServerPage`). Баннер не ставим: ошибки связи не было.
    ///
    /// Недописанный пузырь убирается: сервер на обрыв соединения прерывает генерацию, и
    /// обрывок окончательной версией не станет — что сервер сохранил, принесёт догон.
    private func settleCancelledSend(text: String, userMessageId: String, placeholderId: String, runId: Int) {
        // Отправку отменила НОВАЯ отправка: её `sending`, баннер и «Повторить» принадлежат уже
        // ей, и эта, уходящая, задача их менять не имеет права. Пометку на своей строке она
        // ставит всё равно — строка её собственная.
        let current = streamRunId == runId
        if current { store.setSending(false) }
        if store.messages.first(where: { $0.id == placeholderId })?.serverId == nil {
            store.removeMessage(id: placeholderId)
        }
        settleUndelivered(text: text, userMessageId: userMessageId, applyBanner: current)
    }

    private func confirmDelivery(_ id: String) {
        guard awaitingDelivery.contains(id) else { return }
        sentSinceOpening = true
        awaitingDelivery.removeAll()
    }

    /// Сервер узнал в строке своё сообщение (слияние проставило ей серверный id).
    private func isDelivered(_ userMessageId: String) -> Bool {
        store.messages.first(where: { $0.id == userMessageId })?.serverId != nil
    }

    /// Влить серверную страницу и привести «Повторить» к ленте.
    ///
    /// Слияние снимает пометку «не доставлено» с сообщения, которое сервер всё-таки принял.
    /// `retryableText` при этом оставался, и кнопка вела в повтор уже доставленного. Теперь он
    /// следует за последней ещё недоставленной строкой, а если таких нет — снимается.
    private func mergeServerPage(_ page: HistoryPage, sequence: Int) {
        // Поддержку признаём по НАЛИЧИЮ ключа у строки пользователя (пусть и со значением
        // `null`): по значению старый сервер не отличить от строк, записанных до 0.2.9.
        updateUnread(page, sequence: sequence)
        if page.unread == nil, let id = page.conversationId, id > 0, id != conversationId { conversationId = id }
        if page.clientMessageIdsSupported { store.noteClientIdsSupported() }
        var clientIds: [Int: String] = [:]
        for item in page.messages {
            if let clientMessageId = item.clientMessageId, !clientMessageId.isEmpty {
                clientIds[item.id] = clientMessageId
            }
        }
        store.mergeServerMessages(page.messages.map(Self.mapMessage), clientIds: clientIds)
        for change in page.messageReactions { store.applyReactions(change, sequence: sequence) }
        for change in page.reactions { store.applyReactions(change, sequence: sequence) }
        if !awaitingDelivery.isEmpty,
           let row = store.messages.first(where: { $0.serverId != nil && awaitingDelivery.contains($0.id) }) {
            confirmDelivery(row.id)
        }
        pendingTaps = pendingTaps.filter { !isDelivered($0.key) }
        if !uploadedIds.isEmpty {
            // Режим менеджера сам по себе не подтверждает приём файла.
            let live = Set(store.messages.map(\.id))
            uploadedIds = uploadedIds.filter { live.contains($0.key) }
        }
        guard retryableText != nil else { return }
        retryableText = store.messages.last(where: { $0.canRetry && $0.role == "user" })?.content
    }

    /// Полная история треда, ВЛИТАЯ в ленту.
    ///
    /// Не замена: пользователь пишет, как только открылся экран, и ответ стартовой истории
    /// приходит уже после отправки. Замена убирала с экрана отправленное сообщение и
    /// стримящийся ответ — при том что сообщение могло уже дойти до сервера. Слияние
    /// сохраняет неподтверждённые строки, узнаёт эхо своих и ставит историю над ними.
    ///
    /// Режим применяется ДАЖЕ при пустой ленте: «диалог у менеджера» — это состояние треда,
    /// а не свойство сообщений, и пропусти мы его, экран предлагал бы писать боту, который
    /// в этом режиме молчит.
    private func loadHistory(limit: Int = 30, reopening: Bool = false) async throws {
        let epoch = identityEpoch
        let sequence = store.nextReactionSequence()
        let page = try await client.history(limit: limit, reactionIds: store.nextReactionIds())
        try Task.checkCancellation()
        guard identityEpoch == epoch else { return }
        // Страница прочитана уже ПОСЛЕ регистрации, то есть новой строкой устройства: сброс
        // ленты перед слиянием безопасен, полную историю можно вливать сразу.
        await applyDeviceChangeIfNeeded()
        guard identityEpoch == epoch else { return }
        store.setMode(page.mode, fromHistory: sequence)
        mergeServerPage(page, sequence: sequence)
        if reopening, page.hasMore { store.retainTail(limit) }
        // Хвост без курсора: `hasMore` — «выше есть старее».
        store.setHasOlder(page.hasMore)
        // С последнего непрочитанного могли прийти десятки своих и служебных строк.
        // Не оставляем дыр в курсорах и не дочитываем весь тред без необходимости.
        while store.hasOlder, let last = unread?.lastUnreadMessageId,
              let before = store.oldestServerMessageId, last < before {
            let devices = seenDeviceChanges
            let sequence = store.nextReactionSequence()
            let older = try await client.history(before: before, limit: Self.olderPageLimit)
            let current = await client.deviceChanges
            try Task.checkCancellation()
            guard identityEpoch == epoch, devices == current, older.conversationId == conversationId else { return }
            mergeServerPage(older, sequence: sequence)
            store.setHasOlder(older.hasMore)
            if store.oldestServerMessageId == before { break }
        }
        historyRevision += 1
    }

    /// Подгрузить страницу более старых сообщений — экран зовёт, когда пользователь докрутил
    /// до начала ленты. Курсор догона не трогает: страница старее всего, что уже в ленте.
    /// Ошибка не роняет экран — ставит `olderFailed`, и экран предлагает «Повторить».
    public func loadOlder() {
        guard isReady, store.hasOlder, !store.loadingOlder,
              let before = store.oldestServerMessageId else { return }
        let epoch = identityEpoch
        let revision = screenRevision
        let devices = seenDeviceChanges
        store.setLoadingOlder(true)
        Task { [weak self] in
            guard let self else { return }
            do {
                let sequence = self.store.nextReactionSequence()
                let page = try await self.client.history(before: before, limit: Self.olderPageLimit)
                // Сменился пользователь или строка устройства — страница от чужого треда.
                let changes = await self.client.deviceChanges
                guard revision == self.screenRevision, self.identityEpoch == epoch else { return }
                guard changes == devices else {
                    self.store.setLoadingOlder(false)
                    return
                }
                self.mergeServerPage(page, sequence: sequence)
                self.store.setHasOlder(page.hasMore)
                self.store.setLoadingOlder(false)
            } catch {
                guard self.identityEpoch == epoch, revision == self.screenRevision else { return }
                self.store.setLoadingOlder(false, failed: true)
            }
        }
    }

    /// Сервер дописал ответ на прерванную отправку: сообщение получило серверный id, и после
    /// него есть серверный ответ. Недописанный локальный пузырь тогда лишний — серверная
    /// версия ответа уже в ленте, и без удаления пользователь видел бы ответ дважды.
    ///
    /// Серверный id у сообщения — это эхо, которое слияние признало НОВЕЕ курсора на момент
    /// отправки (`ChatStore.canBeEcho`), поэтому вчерашняя строка с тем же текстом и ответ
    /// на неё доставкой здесь не посчитаются.
    ///
    /// Звать ПОСЛЕ слияния полной истории.
    private func settleInterruptedReply(userMessageId: String, placeholderId: String) -> Bool {
        let feed = store.messages
        guard
            let userServerId = feed.first(where: { $0.id == userMessageId })?.serverId,
            feed.contains(where: { $0.role == "assistant" && ($0.serverId ?? 0) > userServerId })
        else { return false }
        if feed.first(where: { $0.id == placeholderId })?.serverId == nil {
            store.removeMessage(id: placeholderId)
        }
        return true
    }

    /// Автор берётся из ответа сервера, а не выводится из роли.
    ///
    /// Раньше здесь стояло `role == "assistant" ? "ai"`, и ответ живого менеджера,
    /// прочитанный из истории, подписывался ботом: в потоке автор приходит кадром
    /// `operator_message`, но после перезапуска приложения лента перечитывается отсюда.
    /// То есть подпись менеджера жила ровно до сворачивания приложения — в сценарии
    /// «менеджер ответил → пуш → пользователь вернулся» её не было никогда.
    ///
    /// `authorKind` отсутствует у старых сборок платформы → фолбэк на прежнее поведение.
    private static func mapMessage(_ item: HistoryMessage) -> ChatMessage {
        let isManager = item.authorKind == "manager"
        // Служебная отметка и рассылка имеют одинаковые роли: `role: "system"` + `authorKind: "system"`.
        let isSystem = item.role == "system" && item.authorKind == "system"
        return ChatMessage(
            id: "srv-\(item.id)",
            serverId: item.id,
            role: item.role,
            author: item.role == "assistant"
                ? (isManager ? "manager" : "ai")
                : (isSystem ? "system" : nil),
            authorName: isManager ? item.authorName : nil,
            content: item.content,
            timestamp: item.createdAt ?? Date(),
            attachments: item.attachments,
            buttons: item.buttons,
            actions: item.actions,
            replyTo: item.replyTo,
            routingEvent: item.routingEvent,
            visitorFirstReadAt: item.visitorFirstReadAt,
            isUnread: item.isUnread
        )
    }

    private static func message(for error: Error) -> String {
        // До экрана `.cancelled` доходит только как несостоявшийся запрос (отмену самой
        // задачи экран не показывает), и «Отменено.» пользователю ничего не объясняет.
        if case .cancelled = error as? MeerBotError {
            return "Запрос не выполнен. Попробуйте ещё раз."
        }
        return (error as? MeerBotError)?.userMessage ?? MeerBotError
            .network(code: .unknown, message: error.localizedDescription).userMessage
    }
}
