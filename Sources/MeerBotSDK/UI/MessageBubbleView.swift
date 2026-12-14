// MeerBot iOS SDK — пузырь сообщения.

import SwiftUI

struct MessageBubbleView: View {
    @Environment(\.meerBotChatColors) var colors
    @Environment(\.openURL) private var openURL
    let message: ChatMessage
    /// Повторить отправку ЭТОГО сообщения. `nil` — повтор недоступен (не наша строка).
    ///
    /// Пузырь — единственное место, где повтор доступен всегда: баннер с «Повторить» живёт
    /// только при ошибке связи, а недоставленным сообщение остаётся и после закрытия экрана
    /// посреди отправки, когда никакой ошибки не было.
    var onRetry: (() -> Void)?
    /// Загрузчик картинок вложений (проксирует к `ChatController.loadMedia`). Нужен инлайновой
    /// картинке; плашке — нет.
    var loadMedia: MediaLoader = { _, _ in throw MeerBotError.invalidResponse }

    /// Показывать текстовый пузырь: у сообщения-картинки текст пуст, и пустой пузырь под ней
    /// был бы лишним прямоугольником.
    private var showsTextBubble: Bool {
        message.streaming || !message.content.isEmpty || message.attachments.isEmpty
    }

    var body: some View {
        HStack {
            if message.role == "user" {
                Spacer(minLength: 40)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let authorName = message.authorName, message.author == "manager" {
                    Text(authorName)
                        .font(.caption2)
                        .foregroundColor(colors.secondaryForeground)
                }
                if showsTextBubble {
                    // С кнопками пузырь занимает всю доступную ширину: кнопки под ним — той же
                    // ширины, а не «по тексту» каждая.
                    sizedTextBubble
                }
                ForEach(message.attachments) { attachment in
                    AttachmentContentView(
                        messageId: message.serverId,
                        attachment: attachment,
                        tint: .accentColor,
                        load: loadMedia
                    )
                    .opacity(message.failed ? 0.6 : 1)
                }
                if !message.buttons.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(message.buttons) { button in
                            Button {
                                open(button.url)
                            } label: {
                                Text(button.text)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .padding(.horizontal, 12)
                                    .foregroundColor(.accentColor)
                                    .background(bubbleShape.fill(colors.secondaryBackground))
                                    .contentShape(bubbleShape)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(button.url.absoluteString)
                        }
                    }
                }
                if message.failed {
                    if let onRetry {
                        Button(action: onRetry) {
                            Label("Не отправлено. Повторить", systemImage: "arrow.clockwise.circle")
                                .font(.caption2)
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Повторить отправку")
                    } else {
                        Label("Не отправлено", systemImage: "exclamationmark.circle")
                            .font(.caption2)
                            .foregroundColor(.red)
                    }
                }
            }
            if message.role != "user" {
                Spacer(minLength: 40)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
    }

    @ViewBuilder
    private var textBubble: some View {
                Group {
                    if message.streaming && message.content.isEmpty {
                        // Модель ещё думает — текста нет вовсе. Раньше здесь оставался
                        // ОДИН символ `▍`, и пузырь выглядел как обрывок непонятного глифа:
                        // человек не понимал, ответ это или сбой. Три пульсирующие точки —
                        // то, чем «собеседник печатает» показывают все мессенджеры, и
                        // объяснять их не нужно.
                        TypingIndicator()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 12)
                            .accessibilityLabel("Ассистент печатает")
                    } else if message.streaming {
                        // Текст уже пошёл — курсор в конце строки читается как курсор
                        // (так делают ChatGPT и Claude), но ТОЛЬКО мигающий: статичный
                        // символ в конце ответа неотличим от опечатки бота.
                        TimelineView(.periodic(from: .now, by: 0.5)) { context in
                            let visible = Int(context.date.timeIntervalSince1970 * 2) % 2 == 0
                            Text(message.content + (visible ? "▍" : ""))
                        }
                    } else {
                        Text(message.content)
                    }
                }
                .padding(.horizontal, message.streaming && message.content.isEmpty ? 0 : 12)
                .padding(.vertical, message.streaming && message.content.isEmpty ? 0 : 8)
                .background(bubbleBackground)
                .foregroundColor(bubbleForeground)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .fixedSize(horizontal: false, vertical: true)
                .opacity(message.failed ? 0.6 : 1)
    }

    @ViewBuilder
    private var sizedTextBubble: some View {
        if message.buttons.isEmpty {
            textBubble
        } else {
            textBubble
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(bubbleShape.fill(bubbleBackground))
        }
    }

    private var bubbleShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    /// Хост первым решает, что делать со ссылкой (`MeerBot.onLinkTap`); не взял — система:
    /// `https` в браузере, схема приложения — через iOS.
    @MainActor
    private func open(_ url: URL) {
        if MeerBot.shared.onLinkTap?(url) == true { return }
        openURL(url)
    }

    private var bubbleBackground: Color {
        message.role == "user" ? Color.accentColor : colors.secondaryBackground
    }

    private var bubbleForeground: Color {
        message.role == "user" ? .white : colors.foreground
    }
}
