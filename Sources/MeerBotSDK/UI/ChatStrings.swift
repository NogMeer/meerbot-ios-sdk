// MeerBot iOS SDK — строки ленты штатного экрана.
//
// Тот же механизм, что у остальных двуязычных строк SDK (`MediaPreview`, `RatingView`):
// язык берётся из `@Environment(\.locale)` экрана, `ru` — русский, иначе английский.

import Foundation

enum ChatStrings {
    static func isRussian(_ locale: Locale) -> Bool { locale.languageCode == "ru" }

    /// Плашка смены собеседника в ленте.
    static func handoff(_ kind: ChatHandler, locale: Locale) -> String {
        switch (kind, isRussian(locale)) {
        case (.manager, true): return "Менеджер подключён"
        case (.manager, false): return "A manager has joined"
        case (.assistant, true): return "Снова на связи бот"
        case (.assistant, false): return "The bot is back"
        }
    }

    /// Статус своего сообщения для VoiceOver (после времени: «<время>, <статус>»).
    static func status(_ status: OwnMessageStatus, locale: Locale) -> String {
        switch (status, isRussian(locale)) {
        case (.sending, true): return "Отправляется"
        case (.sending, false): return "Sending"
        case (.delivered, true): return "Доставлено"
        case (.delivered, false): return "Delivered"
        case (.read, true): return "Прочитано"
        case (.read, false): return "Read"
        }
    }
}
