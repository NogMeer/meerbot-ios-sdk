// Палитра экрана чата: без модификатора — системные цвета 0.5.0, с модификатором — цвета
// приложения во всех полях (перепутанный порядок аргументов красил бы фон цветом текста).

import SwiftUI
import XCTest
@testable import MeerBotSDK

final class ChatColorsTests: XCTestCase {

    func test_defaultPalette_isSystem() {
        let colors = EnvironmentValues().meerBotChatColors
        XCTAssertEqual(colors.background, .mbSurface)
        XCTAssertEqual(colors.secondaryBackground, .mbSurfaceSecondary)
        XCTAssertEqual(colors.foreground, .primary)
        XCTAssertEqual(colors.secondaryForeground, .secondary)
    }

    func test_customPalette_keepsEveryField() {
        var env = EnvironmentValues()
        env.meerBotChatColors = ChatColors(
            background: .red, secondaryBackground: .green, foreground: .blue, secondaryForeground: .yellow
        )
        XCTAssertEqual(env.meerBotChatColors, ChatColors(
            background: .red, secondaryBackground: .green, foreground: .blue, secondaryForeground: .yellow
        ))
    }
}
