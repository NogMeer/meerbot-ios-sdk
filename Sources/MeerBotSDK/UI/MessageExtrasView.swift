import SwiftUI

/// Встраивается и в собственный пузырь хоста. Наблюдайте за controller.store.messages.
public struct MessageExtrasView: View {
    @Environment(\.meerBotChatColors) private var colors
    @Environment(\.openURL) private var openURL
    private let message: ChatMessage
    private let controller: ChatController
    @ObservedObject private var store: ChatStore
    private let documentLabel: ((Attachment) -> AnyView)?

    /// Собственный вид документа у хоста не меняет обработку ссылок и медиавложений.
    public init(message: ChatMessage, controller: ChatController, documentLabel: ((Attachment) -> AnyView)? = nil) {
        self.documentLabel = documentLabel
        self.message = message
        self.controller = controller
        self.store = controller.store
    }

    @ViewBuilder private func label(_ attachment: Attachment, load: @escaping MediaLoader) -> some View {
        if attachment.kind == "document", let documentLabel {
            documentLabel(attachment)
        } else {
            AttachmentContentView(
                messageId: message.serverId, attachment: attachment, tint: .accentColor,
                load: load
            )
        }
    }

    public var body: some View {
        // При подтверждении локального файла меняется mediaId, но не позиция в сообщении.
        // Открытый Quick Look в этот момент не должен исчезать.
        ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, attachment in
            let load: MediaLoader = {
                try await controller.attachmentData(messageId: message.serverId, attachment: attachment)
            }
            let content = label(attachment, load: load).opacity(message.failed ? 0.6 : 1)
            if let link = attachment.link, let id = message.serverId {
                Button {
                    controller.recordClick(messageId: id, attachmentId: attachment.mediaId)
                    open(link)
                } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.fileName ?? link.absoluteString)
            } else {
                #if canImport(UIKit)
                if attachment.kind == "image" || attachment.kind == "document" {
                    AttachmentPreviewButton(attachment: attachment, load: load) { content }
                } else {
                    content
                }
                #else
                content
                #endif
            }
        }
        .id(message.id)
        if let id = message.serverId {
            ForEach(message.actions) { action in
                switch action.kind {
                case let .rating(scale, value):
                    RatingView(controller: controller, messageId: id, action: action, scale: scale, value: value)
                case .reply, .link:
                    Button {
                        if case let .link(url) = action.kind {
                            controller.recordClick(messageId: id, buttonId: action.id)
                            open(url)
                        } else {
                            controller.reply(messageId: id, action: action)
                        }
                    } label: {
                        Text(action.text)
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .padding(.horizontal, 12)
                            .background(RoundedRectangle(cornerRadius: 14).fill(colors.secondaryBackground))
                    }
                    .buttonStyle(.borderless)
                    .disabled(action.kind == .reply && (store.sending || store.mode == .closed))
                }
            }
        }
    }

    @MainActor private func open(_ url: URL) {
        if MeerBot.shared.onLinkTap?(url) != true { openURL(url) }
    }
}

private struct RatingView: View {
    let controller: ChatController
    let messageId: Int
    let action: MessageAction
    let scale: MessageAction.Scale
    let value: Int?
    @State private var sending = false
    @State private var failed = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading) {
            if !action.text.isEmpty { Text(action.text).font(.subheadline) }
            HStack(spacing: 0) {
                ForEach(scale.values, id: \.self) { score in
                    let selected = scale == .stars ? (value ?? 0) >= score : value == score
                    let symbol = scale == .stars ? "star" : (score == 1 ? "hand.thumbsdown" : "hand.thumbsup")
                    Button {
                        guard !sending, value == nil else { return }
                        sending = true
                        failed = false
                        Task {
                            defer { sending = false }
                            do {
                                try await controller.rate(messageId: messageId, buttonId: action.id, value: score)
                            } catch {
                                failed = true
                            }
                        }
                    } label: {
                        Image(systemName: selected ? symbol + ".fill" : symbol)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(sending || value != nil)
                    .accessibilityLabel("\(score) / 5")
                    .accessibilityAddTraits(value == score ? .isSelected : [])
                }
            }
            if sending { ProgressView() }
            if failed {
                Text(locale.languageCode == "ru" ? "Оценка не отправлена. Повторите." : "Rating failed. Try again.")
                    .font(.caption).foregroundColor(.red)
            }
        }
    }
}

/// Горизонтальная полоса вопросов из кабинета.
public struct QuickRepliesView: View {
    @ObservedObject private var controller: ChatController
    @ObservedObject private var store: ChatStore
    public init(controller: ChatController) {
        self.controller = controller
        self.store = controller.store
    }
    public var body: some View {
        if controller.isReady && !controller.sentSinceOpening && !controller.quickReplies.isEmpty && store.mode != .closed {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(controller.quickReplies) { reply in
                        Button { controller.send(quickReply: reply) } label: {
                            Text(reply.text).font(.subheadline).frame(minHeight: 44)
                        }.buttonStyle(.bordered)
                    }
                }.padding(.horizontal, 12)
            }.disabled(store.sending)
        }
    }
}
