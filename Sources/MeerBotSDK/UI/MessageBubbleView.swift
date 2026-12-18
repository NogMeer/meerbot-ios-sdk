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
        if let event = message.routingEvent {
            // Лента рисует маркер через `ChatTimeline`; ветка — для прямого показа строки.
            HandoffNoticeView(kind: event == .managerJoined ? .manager : .assistant)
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
                // Автора ответа не подписываем: переход к менеджеру и обратно показывает
                // плашка в ленте (`ChatTimeline`).
                if showsTextBubble {
                    // С кнопками пузырь занимает всю доступную ширину: кнопки под ним — той же
                    // ширины, а не «по тексту» каждая.
                    sizedTextBubble
                }
                MessageExtrasView(message: message, controller: controller)
                if !showsTextBubble && showsMeta {
                    // Сообщение из одних вложений: пузыря-подложки нет, время — под файлами
                    // вторичным цветом палитры (цвет текста пузыря на фоне экрана не читается).
                    MessageMetaView(message: message, color: colors.secondaryForeground)
                        .frame(maxWidth: .infinity, alignment: isOwn ? .trailing : .leading)
                }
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
                        VStack(alignment: isOwn ? .trailing : .leading, spacing: 2) {
                            Text(message.content)
                            if showsMeta {
                                MessageMetaView(message: message, color: bubbleForeground.opacity(0.65))
                            }
                        }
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

    private var isOwn: Bool { message.role == "user" }

    /// Время (и у своих — отметка доставки) у своих сообщений и готовых ответов поддержки.
    /// У рассылок и потокового ответа до конца генерации — нет.
    private var showsMeta: Bool {
        isOwn || (message.role == "assistant" && !message.streaming)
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

/// Время внизу пузыря; у своего сообщения — ещё и отметка: часы (в пути), ✓ (доставлено),
/// ✓✓ (прочитано поддержкой). VoiceOver читает одним элементом «<время>, <статус>».
struct MessageMetaView: View {
    @Environment(\.locale) private var locale
    let message: ChatMessage
    let color: Color

    var body: some View {
        let status = OwnMessageStatus.of(message)
        HStack(spacing: 4) {
            Text(message.timestamp, style: .time)
            if let status {
                MessageStatusMark(status: status, color: color)
            }
        }
        .font(.system(size: 10.5))
        .foregroundColor(color)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(status))
    }

    private func accessibilityText(_ status: OwnMessageStatus?) -> Text {
        let time = Text(message.timestamp, style: .time)
        guard let status else { return time }
        return time + Text(verbatim: ", " + ChatStrings.status(status, locale: locale))
    }
}

/// Отметка своего сообщения вектором (Figma), а не глифом ✓: глиф берётся из запасного
/// шрифта, и его ширина плавает. Галочка — рамка 9×8 pt, ломаная (0, 4.5) → (3, 7.5) → (9, 0.5),
/// линия 1.1 pt; ✓✓ — вторая такая же со сдвигом +4 pt (рамка 13×8, внахлёст). Часы — круг
/// 9 pt с обводкой 1 pt и стрелками.
struct MessageStatusMark: View {
    let status: OwnMessageStatus
    let color: Color

    private static let line = StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round)

    var body: some View {
        Group {
            switch status {
            case .sending:
                ClockMark()
                    .stroke(color, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                    .frame(width: 9, height: 9)
            case .delivered:
                CheckMark().stroke(color, style: Self.line).frame(width: 9, height: 8)
            case .read:
                ZStack(alignment: .leading) {
                    CheckMark().stroke(color, style: Self.line).frame(width: 9, height: 8)
                    CheckMark().stroke(color, style: Self.line).frame(width: 9, height: 8).offset(x: 4)
                }
                .frame(width: 13, height: 8, alignment: .leading)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Галочка в рамке 9×8: (0, 4.5) → (3, 7.5) → (9, 0.5), масштабируется по рамке.
struct CheckMark: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 9, sy = rect.height / 8
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + 4.5 * sy))
        path.addLine(to: CGPoint(x: rect.minX + 3 * sx, y: rect.minY + 7.5 * sy))
        path.addLine(to: CGPoint(x: rect.minX + 9 * sx, y: rect.minY + 0.5 * sy))
        return path
    }
}

/// Часы «отправляется»: окружность (вписана с учётом обводки 1 pt) и две стрелки.
struct ClockMark: Shape {
    func path(in rect: CGRect) -> Path {
        let circle = rect.insetBy(dx: 0.5, dy: 0.5)
        let center = CGPoint(x: circle.midX, y: circle.midY)
        var path = Path(ellipseIn: circle)
        path.move(to: center)
        path.addLine(to: CGPoint(x: center.x, y: circle.minY + circle.height * 0.22))
        path.move(to: center)
        path.addLine(to: CGPoint(x: center.x + circle.width * 0.22, y: center.y))
        return path
    }
}

/// Плашка смены собеседника: «Менеджер подключён» / «Снова на связи бот». Один вид и для
/// серверного маркера `routingEvent`, и для плашки, вычисленной лентой.
struct HandoffNoticeView: View {
    @Environment(\.meerBotChatColors) private var colors
    @Environment(\.locale) private var locale
    let kind: ChatHandler

    var body: some View {
        Text(verbatim: ChatStrings.handoff(kind, locale: locale))
            .font(.caption2.weight(.medium))
            .foregroundColor(colors.secondaryForeground)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(colors.secondaryBackground))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }
}
