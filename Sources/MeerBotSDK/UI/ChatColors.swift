import SwiftUI

/// Цвета поверхностей и подписей экрана чата. По умолчанию — системные (как до 0.6.0);
/// приложение со своей палитрой задаёт их через `meerBotChatColors(...)`.
struct ChatColors: Equatable {
    var background: Color = .mbSurface
    var secondaryBackground: Color = .mbSurfaceSecondary
    var foreground: Color = .primary
    var secondaryForeground: Color = .secondary
}

private struct ChatColorsKey: EnvironmentKey {
    static let defaultValue = ChatColors()
}

extension EnvironmentValues {
    var meerBotChatColors: ChatColors {
        get { self[ChatColorsKey.self] }
        set { self[ChatColorsKey.self] = newValue }
    }
}

public extension View {
    /// Цвета экрана чата: фон, фон пузырей бота и полей, основной и вторичный текст.
    /// Пузыри пользователя и кнопки по-прежнему берут `primaryColor`; системные окна выбора
    /// фото и файлов остаются системными. Модификатор ставится на `chatView()` или выше.
    func meerBotChatColors(
        background: Color, secondaryBackground: Color, foreground: Color, secondaryForeground: Color
    ) -> some View {
        environment(\.meerBotChatColors, ChatColors(
            background: background, secondaryBackground: secondaryBackground,
            foreground: foreground, secondaryForeground: secondaryForeground
        ))
    }
}
