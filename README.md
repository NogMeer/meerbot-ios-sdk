# MeerBot iOS SDK

Экран чата с ИИ-ассистентом MeerBot внутри вашего iOS-приложения: SwiftUI-вью, потоковые
ответы (SSE), эскалация на менеджера, догон истории после обрыва связи, пуш-уведомления.

**Статус:** `0.2.9` — рабочий чат на собственном канале платформы (`mobile_app`), один ключ,
verified identity; выход и смена пользователя отвязывают устройство. Не сделано: вложения,
App Attest, cert pinning. См. [Границы](#границы-текущей-версии).

Полная документация: [meerbot.ru/docs/mobile-sdk](https://meerbot.ru/docs/mobile-sdk).

> ### ⚠️ Правки — в `agentbot-platform`, не в репозитории `meerbot-ios-sdk`
>
> `github.com/NogMeer/meerbot-ios-sdk` — **зеркало**. Его содержимое целиком
> перезаписывается срезом каталога `mobile-sdk-ios/` из приватного `agentbot-platform`,
> откуда его публикует CI по тегу `ios-X.Y.Z` (ручной аналог — `scripts/release-ios-sdk.sh`).
>
> Коммит, сделанный прямо в зеркале, обратно не возвращается: следующий выпуск версии
> соберёт срез **без него**, а до того момента релиз будет падать на `non-fast-forward`.
> Уже поправили в зеркале? Верните правки в исходник — из чекаута `agentbot-platform`:
> `scripts/sync-sdk-mirror-back.sh ios`.

> **0.2.0 ломает интеграцию 0.1.x.** Чат переехал с `/api/v1/widget/*` на `/api/v1/mobile/*`:
> вместо двух ключей — один (мобильного приложения), `pushApiKey` и `origin` из `configure`
> убраны, разрешённые домены каналу больше не нужны. Что делать — [Миграция](#миграция-с-01x).

---

## Требования

- iOS 15+ (многострочное поле ввода — с iOS 16, на 15 однострочное)
- Swift 5.9+ / Xcode 15+
- Аккаунт в кабинете MeerBot с настроенным ассистентом

---

## Установка (Swift Package Manager)

```
https://github.com/NogMeer/meerbot-ios-sdk
```

В Xcode: **File → Add Package Dependencies…** → вставить URL → правило версии
**Up to Next Minor `0.2.9`** (до 1.0 минорная версия может ломать контракт). Пакет уже
подключён на `0.2.8` — Xcode держит её в `Package.resolved` и сам не обновит: **File → Packages →
Update to Latest Package Versions** (или `swift package update`).

Или в `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/NogMeer/meerbot-ios-sdk.git", .upToNextMinor(from: "0.2.9"))
]
```

> **Почему отдельный репозиторий, а не путь внутри `agentbot-platform`.**
> SPM умеет ставить пакет только из **корня** репозитория (или из корня submodule):
> манифест обязан лежать в `Package.swift` на верхнем уровне. Корень `agentbot-platform` —
> Next.js-приложение, поэтому подключить `agentbot-platform/mobile-sdk-ios` как SPM-зависимость
> технически невозможно — это ограничение SPM, а не наше решение.
>
> Исходник остаётся здесь (правка контракта и бэкенда — один PR), публикация — зеркало.
> Каждый релиз — тег `ios-X.Y.Z` в `agentbot-platform`: CI (`.github/workflows/ios-sdk-publish.yml`)
> проверяет версию, CHANGELOG, сборку и тесты и публикует срез. Вручную это выглядит так:
> ```bash
> SHA=$(git subtree split --prefix=mobile-sdk-ios HEAD)
> git push --atomic git@github.com:NogMeer/meerbot-ios-sdk.git $SHA:refs/heads/main $SHA:refs/tags/0.2.9
> ```
> Тег обязан указывать на **коммит зеркала** (`$SHA`), а не на коммит монорепозитория:
> SPM резолвит semver-теги того репозитория, откуда ставят, и в дереве тега `Package.swift`
> должен лежать в корне.

---

## Настройка в кабинете (обязательный шаг)

1. **Кабинет → Бот → Каналы → Мобильные приложения → Создать**. Платформа — **iOS**
   (ключ, выданный Android-приложению, ответит `platform_mismatch`).
2. Скопировать показанный один раз ключ `pk_live_…`. Он публичен по замыслу — зашит в
   бинарник; всё, что стоит между ним и платным вызовом модели, — серверные лимиты и допуск.
3. Для verified identity — сохранить «Секрет для identity-токена» (тоже показывается один раз;
   потерян — «Перевыпустить секрет identity») и передать разработчику бэкенда.

Разрешённые домены и `Origin` каналу не нужны: это была плата за виджетный контракт в 0.1.x.

---

## Быстрый старт

```swift
import SwiftUI
import MeerBotSDK

@main
struct MyApp: App {
    init() {
        MeerBot.shared.configure(apiKey: "pk_live_…")
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var showChat = false

    var body: some View {
        Button("Поддержка") { showChat = true }
            .sheet(isPresented: $showChat) {
                MeerBot.shared.chatView(title: "Поддержка", primaryColor: .accentColor) {
                    showChat = false
                }
            }
    }
}
```

Регистрация устройства происходит при первом показе экрана, а не в `configure(...)`: она
заводит строку устройства, и вызов на старте приложения приписывал бы владельцу
«пользователей», которые чат не открывали. Нужен прогрев (например, по наведению на кнопку) —
`MeerBot.shared.preconnect()`. Если `configure` не вызвали, `chatView()` покажет явное
сообщение об ошибке, а не пустой экран.

Цвета экрана под палитру приложения (с `0.6.0`; без модификатора — системные):

```swift
MeerBot.shared.chatView(title: "Поддержка", primaryColor: .accentColor) { showChat = false }
    .meerBotChatColors(
        background: Color("ChatBackground"),
        secondaryBackground: Color("ChatBubble"),   // пузыри бота, поле ввода, вложения
        foreground: .primary,
        secondaryForeground: .secondary
    )
```

Приветствие над пустой лентой задаёт приложение
(`MeerBot.shared.chatController()?.store.setGreeting("…")`): у мобильного канала серверного
источника для него нет — `ClientMobileApp` не хранит ни названия чата, ни приветствия.

### Свой UI поверх нашего состояния

```swift
if let controller = MeerBot.shared.chatController() {
    // controller.store — ObservableObject: messages / mode / sending / connectionError / draft
    // controller.send("текст"), controller.retry()
    // черновик — store.draft / store.setDraft(_:), не @State: смена пользователя стирает его с лентой
    // controller.openConversation(id:) — запомнить id из пуша и перечитать ленту текущего треда
}
```

---

## Пуш-уведомления

```swift
func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
) {
    MeerBot.shared.setPushToken(deviceToken)
}

func application(
    _ application: UIApplication,
    didReceiveRemoteNotification payload: [AnyHashable: Any]
) -> Bool {
    // true — в нагрузке есть conversationId, пуш наш. SDK запоминает id и перечитывает ленту
    // текущего треда; до configure и посреди смены пользователя ничего не делает, но true вернёт
    MeerBot.shared.handlePush(payload)
}
```

### Пуш отправляет ВАШ бэкенд, а не MeerBot

`setPushToken` только сохраняет токен в `MeerBot.shared.pushToken` — в MeerBot он не уходит.
Платформа пуши не отправляет вовсе: когда менеджер отвечает, она зовёт **вебхук** вашего
бэкенда (`X-MeerBot-Signature: sha256=HMAC(timestamp.body)` «Секретом подписи вебхука»), а тот
адресует уведомление сам — по `external_user_id`, который вы передали в identity-токене.
Заберите токен из `MeerBot.shared.pushToken` и отправьте на свой сервер вместе с этим же
идентификатором. Контракт вебхука — [meerbot.ru/docs/mobile-sdk/webhook](https://meerbot.ru/docs/mobile-sdk/webhook).

Почему APNs-токен не уходит в MeerBot: в регистрации поле `deviceToken` — это ключ
уникальности устройства, от которого зависит **тред диалога**. Отправляй мы туда APNs-токен,
его ротация или восстановление из бэкапа заводили бы пользователю новый диалог с пустой
историей, а до выдачи разрешения на уведомления чат был бы недоступен вовсе. Поэтому SDK шлёт
стабильный идентификатор установки.

Полезная нагрузка вашего пуша должна содержать `conversationId` (число или строка) из вебхука:
`handlePush(payload)` запоминает его и перечитывает ленту текущего треда. Другой диалог так не
открыть — тред у установки один.

### Verified identity

```swift
// перед открытием чата — токен только что получен от вашего бэкенда
MeerBot.shared.identify(token: tokenОтВашегоБэкенда)
// пользователь вышел из аккаунта — и только тогда
MeerBot.shared.identify(token: nil)
```

`token` — HS256-JWT, подписанный **вашим** бэкендом «Секретом для identity-токена» этого
приложения. Claims: `sub` — ваш id пользователя (строка до 255 символов, из авторизации
запроса к вашей ручке), обязательные `iat` и `exp` (не дальше 7 суток), опционально
`email`/`name`. Claim `vid` **не кладите**: сервер сверяет его с `visitorUuid` устройства, а SDK
это значение наружу не отдаёт — любое значение даст `rejected`.

Токен должен быть свежим — не старше 5 минут **в момент регистрации сессии** (показ экрана,
`preconnect()`, первый запрос после `identify`, обновление сессии), а не в момент `identify`.
Запрашивайте его прямо перед открытием чата. 15-минутную сессию SDK обновляет, когда делает
запрос меньше чем за 60 секунд до её истечения, и отправляет последний токен из `identify`. Пока
чат открыт, вызывайте `identify` со свежим токеном не реже раза в 5 минут и при возврате из фона:
сессия, обновлённая со старым токеном, теряет инструменты с доступом к вашим данным (связь и
вебхук остаются). Токен того же `sub` ленту не очищает.

Провал проверки **мягкий**: сессия живёт, пользователь просто анонимен, а причина — в
`await MeerBot.shared.identityStatus()` (`verified` · `stale` · `rejected` · `not_configured` ·
`not_provided`; `nil` — только до `configure`). Если у приложения включено требование
идентификации (включается только на стороне платформы), анонимная сессия получит
`403 identity_required`.

**Выход (с 0.2.9).** `identify(token: nil)` отвязывает устройство на сервере при следующей
регистрации: прежний тред остаётся за прежним пользователем, новый начинается пустым, лента и
черновик на экране очищаются сразу. Сигнал сохраняется в `UserDefaults` (в том числе до
`configure`) и снимается только подтверждением сервера. Любой токен, кроме токена уже
применённого пользователя (другой или нечитаемый `sub`, первый `identify` на установке),
отвязывает прежнего и без выхода; токен того же пользователя ленту не трогает; повторный вход со
свежим токеном, выпущенным после выхода, возвращает тред. Сервер, не знающий выхода, сигнал
игнорирует — там устройство остаётся за последним вошедшим, как в 0.2.8. Вызывайте `nil`
**только на настоящий выход**.

---

## Что делает SDK

| Возможность | Как работает |
|---|---|
| Сессия | `POST /api/v1/mobile/register` — регистрация устройства и JWT одним запросом |
| Потоковый ответ | `POST /api/v1/mobile/chat/stream`, SSE; текст появляется по мере генерации |
| Ответ менеджера | событие `manager_message` в открытом потоке; закрытому приложению — вебхук вашему бэкенду |
| Эскалация | событие `escalation` → `store.mode = .pendingEscalation` |
| Диалог у менеджера | событие `forwarded_to_manager`: сообщение сохранено и передано человеку, модель не звалась |
| Обрыв связи | частичный текст сохраняется, показывается баннер с «Повторить»; если сервер успел дописать ответ — лента перечитывается через `GET /api/v1/mobile/messages` |
| Протухшая сессия | 15-минутный JWT обновляется прозрачно, запрос повторяется ровно один раз; с 0.2.9 так же — `device_not_found` / `device_claim_missing` |
| Пуш → диалог | `handlePush` запоминает `conversationId` и подтягивает свежую ленту |
| Идентификация | `identify(token:)` — связь с пользователем вашей системы; `identify(token: nil)` — выход |
| Сброс | `MeerBot.shared.reset()` — идентификатор установки, история и токены на устройстве |
| Рассылка от вашего бэкенда | `POST /api/v1/mobile/outbound` → событие `manager_message` с `role: "system"`; рисуется служебным сообщением с кнопками-ссылками (с 0.7.0) |
| Кнопки-ссылки | до 3 на сообщение; нажатие — `MeerBot.shared.onLinkTap`, иначе открывает система |

Идентификатор установки и `visitorUuid` хранятся в `UserDefaults`; JWT живёт только в памяти
(15 минут, обновляется перерегистрацией) — в Keychain хранить нечего.

⚠️ `reset()` заводит **новый** идентификатор установки, то есть новый тред: прежняя переписка
остаётся на сервере за прежним устройством и в приложении больше не появится. Серверного
эндпоинта стирания у канала пока нет.

---

### Интерактивная рассылка (0.8.0)

Для исходящих сообщений до первого открытия чата вызовите после настройки SDK
`let status = try await MeerBot.shared.registerIdentity(token: token)`. Проверяйте
`status == .verified`. Метод регистрирует устройство без запуска опроса чата.
Пока пользователь не идентифицирован, доставка по внешнему ID недоступна.
`ChatController.$conversationId` получает ID из истории и первого кадра потока.
На смене аккаунта сбрасывайте привязку ID к устройству на своём сервере.

Встроенный экран показывает вопросы из кабинета, GIF/WebP, кнопки и оценки.
Свой экран может использовать `MessageExtrasView(message: message, controller: controller)`
под текстом каждого пузыря и `QuickRepliesView(controller: controller)` над полем ввода.
Наблюдайте за `controller.store.messages` для обновления оценки. В `message.actions`
лежат все действия в исходном порядке, в `message.buttons` для совместимости только ссылки.
Нажатие на баннер или кнопку-ссылку передаётся `onLinkTap` сразу. Сбой записи клика
фиксируется в системном журнале. Оценка блокируется после подтверждения сервера,
при конфликте показывается уже записанное значение. В режиме уменьшения движения
анимированные баннеры показывают первый кадр.

Ваш бэкенд может сам написать пользователю — текст, картинку или видео и до шести кнопок
(`POST /api/v1/mobile/outbound`, контракт — `docs/mobile-sdk/webhook.md`). Кнопку со своей
схемой обработайте в приложении:

```swift
MeerBot.shared.onLinkTap = { url in
    guard url.scheme == "myapp" else { return false } // https и прочее откроет система
    router.open(url)
    return true
}
```

Колбэк зовётся на главном потоке. Вернули `false` или колбэк не задан — ссылку открывает
система (`openURL`).

---

## Миграция с 0.1.x

| 0.1.x | 0.2.0 |
|---|---|
| `configure(apiKey: <ключ виджета>, pushApiKey: <ключ приложения>)` | `configure(apiKey: <ключ приложения>)` |
| `origin:` в `configure`, домен в «Разрешённых доменах» кабинета | не нужны — удалить |
| канал: headless-виджет | мобильное приложение (кабинет → Каналы → Мобильные приложения) |
| `setPushToken` регистрировал APNs-токен на сервере | токен только сохраняется; пуш шлёт ваш бэкенд по вебхуку |
| приветствие приходило из handshake виджета | задаётся приложением (`store.setGreeting`) |
| identity не поддержана | `identify(token:)` |

История прошлых диалогов **не переезжает**: она осталась в веб-канале, привязанная к виджету.
Пользователь получает пустой тред в мобильном канале.

---

## Границы текущей версии

- **Вложения** не поддержаны — только текст (`capabilities.attachments: false` на бэкенде).
- **App Attest / cert pinning** — не реализованы (на бэкенде проверка аттестации тоже
  заглушка, `/api/v1/mobile/attestation` всегда отвечает `verified: true`).
- **Название чата и приветствие** не настраиваются из кабинета — их задаёт приложение.
- **`ChatMode.closed`** блокирует ввод, но сервер этот режим сегодня не присылает.

---

## Разработка

```bash
swift build
swift test
```

Пакет объявляет `macOS(.v12)` только чтобы сборка и тесты шли на хосте без симулятора;
весь UIKit-зависимый код изолирован в `Sources/MeerBotSDK/Support/PlatformAppearance.swift`.
Продуктовая площадка — iOS. Проверка iOS-сборки:

```bash
xcodebuild -scheme MeerBotSDK -destination 'generic/platform=iOS Simulator' build
```

Тесты не ходят в сеть: транспорт подменяется `StubURLProtocol`, который умеет резать ответ
на произвольные чанки и обрывать соединение посреди потока.

### Структура

```
Sources/MeerBotSDK/
  MeerBotSDK.swift              публичный фасад MeerBot
  Networking/APIClient.swift    регистрация+JWT, SSE-поток, история, identity
  Networking/SSEParser.swift    побайтовый разбор event-stream
  Networking/ChatStreamEvent.swift  отображение событий сервера в типы SDK
  State/ChatController.swift    поведение: отправка, обрыв, повтор, догон истории
  State/ChatStore.swift         наблюдаемое состояние экрана
  UI/                           SwiftUI: ChatView, MessageBubbleView
```

### Контракт с бэкендом

Источник правды — `agentbot-platform`:
`src/app/api/v1/mobile/{register,chat/stream,messages}/route.ts` и общий контекст допуска
`src/app/api/v1/mobile/chat/_lib/context.ts`.
Форма SSE-кадров намеренно совпадает с веб-виджетом (`widget/src/chat/api/stream.ts`) —
парсер общий. Меняется контракт — синхронно правятся роут, этот SDK и Android/RN.
