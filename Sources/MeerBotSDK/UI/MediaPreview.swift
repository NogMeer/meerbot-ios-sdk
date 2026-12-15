import Foundation
import OSLog
import UniformTypeIdentifiers
import ImageIO

/// Quick Look и AVPlayer требуют локальный URL. Каждый просмотр владеет своим
/// каталогом, даже если разные диалоги прислали файлы с одинаковым именем.
final class MediaPreviewFile: Sendable {
    let url: URL

    private init(url: URL) { self.url = url }

    private static let prefix = "meerbot-preview-"

    // Первый просмотр в новом процессе предшествует созданию любого его файла.
    // Только на iOS временный каталог принадлежит приложению, а не всем процессам пользователя.
    #if os(iOS)
    private static let cleanPreviousSession: Void = {
        removeAbandonedPreviews(in: FileManager.default.temporaryDirectory)
    }()
    #endif

    static func removeAbandonedPreviews(in root: URL) {
        let manager = FileManager.default
        let log = Logger(subsystem: "MeerBotSDK", category: "Media")
        do {
            for entry in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                let name = entry.lastPathComponent
                guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                      name == prefix + id.uuidString else { continue }
                do {
                    let type = try manager.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType
                    if type == .typeDirectory { try manager.removeItem(at: entry) }
                } catch {
                    log.error("Не удалось удалить оставшееся превью")
                }
            }
        } catch {
            log.error("Не удалось проверить каталог временных превью")
        }
    }

    static func make(data: Data, attachment: Attachment) async throws -> MediaPreviewFile {
        try Task.checkCancellation()
        guard !data.isEmpty else { throw MeerBotError.invalidResponse }
        let name = try safeName(attachment, data: data)
        #if os(iOS)
        _ = cleanPreviousSession
        #endif
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = MediaPreviewFile(url: directory.appendingPathComponent(name))
        #if os(iOS)
        try data.write(to: file.url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file.url, options: .atomic)
        #endif
        try Task.checkCancellation()
        return file
    }

    /// Не передаём Quick Look произвольный путь, исполняемый файл или HTML.
    private static func safeName(_ attachment: Attachment, data: Data) throws -> String {
        let source = (attachment.fileName ?? "") as NSString
        let mime = attachment.mime.lowercased().components(separatedBy: ";")[0]
        let ext: String
        if attachment.kind == "image" {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source),
                  let format = UTType(type as String)?.preferredFilenameExtension else {
                throw MeerBotError.invalidResponse
            }
            ext = format
        } else if attachment.kind == "video" {
            ext = mime.contains("quicktime") ? "mov" : "mp4"
        } else {
            switch mime {
            case "text/plain": ext = "txt"
            case "application/octet-stream", "": ext = source.pathExtension.lowercased()
            default: ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? ""
            }
        }
        guard ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "mp4", "mov", "m4v",
               "pdf", "txt", "log", "csv", "json", "rtf", "doc", "docx", "xls", "xlsx",
               "ppt", "pptx", "pages", "numbers", "key"].contains(ext) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
        let base = source.lastPathComponent as NSString
        let title = base.deletingPathExtension.unicodeScalars
            .filter { allowed.contains($0) }.prefix(60)
        let stem = String(String.UnicodeScalarView(title)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (stem.isEmpty ? "MeerBot" : stem) + "." + ext
    }

    deinit {
        do {
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        } catch {
            Logger(subsystem: "MeerBotSDK", category: "Media").error("Не удалось удалить временный файл просмотра")
        }
    }
}

#if canImport(UIKit)
import QuickLook
import SwiftUI

struct AttachmentPreviewButton<Label: View>: View {
    let attachment: Attachment
    let load: MediaLoader
    @ViewBuilder let label: () -> Label

    @Environment(\.locale) private var locale
    @State private var file: MediaPreviewFile?
    @State private var loading = false
    @State private var failed = false

    private var accessibilityTitle: String {
        if let name = attachment.fileName, !name.isEmpty { return name }
        return locale.languageCode == "ru" ? "Вложение" : "Attachment"
    }

    private var retryTitle: String {
        locale.languageCode == "ru" ? "Не удалось открыть. Повторить" : "Couldn’t open. Retry"
    }

    var body: some View {
        Button {
            guard !loading, file == nil else { return }
            failed = false
            loading = true
        } label: {
            VStack(spacing: 4) {
                label().overlay {
                    if loading { ProgressView().padding(8).background(.regularMaterial, in: Circle()) }
                }
                if failed {
                    Text(retryTitle)
                        .font(.caption)
                        .underline()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint(failed ? retryTitle : (locale.languageCode == "ru" ? "Открыть вложение" : "Open attachment"))
        .task(id: loading) {
            guard loading else { return }
            defer { loading = false }
            do {
                let preview = try await MediaPreviewFile.make(data: load(), attachment: attachment)
                try Task.checkCancellation()
                guard QLPreviewController.canPreview(preview.url as NSURL) else { throw MeerBotError.invalidResponse }
                file = preview
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .quickLookPreview(Binding(
            get: { file?.url },
            set: { if $0 == nil { file = nil } }
        ))
    }
}
#endif
