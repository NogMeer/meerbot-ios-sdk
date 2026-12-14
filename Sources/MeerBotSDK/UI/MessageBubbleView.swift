// MeerBot iOS SDK — пузырь сообщения.

import SwiftUI

struct MessageBubbleView: View {
    @Environment(\.meerBotChatColors) var colors
    @EnvironmentObject private var controller: ChatController
    let message: ChatMessage
    /// Повторить отправку ЭТОГО сообщения. `nil` — повтор недоступен (не наша строка).
    ///
    /// Пузырь — единственное место, где повтор доступен всегда: баннер с «Повторить» живёт
    /// только при ошибке связи, а недоставленным сообщение остаётся и после закрытия экрана
    /// посреди отправки, когда никакой ошибки не было.
    var onRetry: (() -> Void)?
    /// Показывать текстовый пузырь: у сообщения-картинки текст пуст, и пустой пузырь под ней
    /// был бы лишним прямоугольником.
    private var showsTextBubble: Bool {
        message.streaming || !message.content.isEmpty || message.attachments.isEmpty
    }

    var body: some View {
        if message.routingEvent != nil {
            Text(verbatim: message.content)
                .font(.caption2.weight(.medium))
                .foregroundColor(colors.secondaryForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(colors.secondaryBackground))
                .frame(maxWidth: .infinity)
        } else {
            bubble
        }
    }

    private var bubble: some View {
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
                MessageExtrasView(message: message, controller: controller)
                if message.failed {
                    if message.requiresReattachment {
                        Label("Не отправлено. Прикрепите файлы заново.", systemImage: "paperclip")
                            .font(.caption)
                            .foregroundColor(.red)
                    } else if let onRetry {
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
        if message.actions.isEmpty {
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

    private var bubbleBackground: Color {
        message.role == "user" ? Color.accentColor : colors.secondaryBackground
    }

    private var bubbleForeground: Color {
        message.role == "user" ? .white : colors.foreground
    }
}
