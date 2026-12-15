import XCTest
@testable import MeerBotSDK

final class MediaPreviewTests: XCTestCase {
    func testRemovesOnlyAbandonedPreviewDirectories() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try manager.removeItem(at: root) }
        let stale = root.appendingPathComponent("meerbot-preview-" + UUID().uuidString)
        let other = root.appendingPathComponent("meerbot-preview-private")
        let link = root.appendingPathComponent("meerbot-preview-" + UUID().uuidString)
        let file = root.appendingPathComponent("meerbot-preview-" + UUID().uuidString)
        try manager.createDirectory(at: stale, withIntermediateDirectories: false)
        try manager.createDirectory(at: other, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: link, withDestinationURL: other)
        try Data([1]).write(to: file)
        MediaPreviewFile.removeAbandonedPreviews(in: root)
        XCTAssertFalse(manager.fileExists(atPath: stale.path))
        for item in [other, link, file] { XCTAssertTrue(manager.fileExists(atPath: item.path)) }
    }

    func testLogHasPrivateDirectoryAndKeepsOnlyItsOwnSanitizedFileUntilRelease() async throws {
        let log = Attachment(mediaId: "1", kind: "document", mime: "text/plain; charset=utf-8",
                             fileName: "../../Логи\u{202e} чата.html", size: 3)
        let bytes = Data("abc".utf8)
        let firstURL: URL
        let second = try await MediaPreviewFile.make(data: bytes, attachment: log)
        do {
            let first = try await MediaPreviewFile.make(data: bytes, attachment: log)
            firstURL = first.url
            let directory = firstURL.deletingLastPathComponent()
            XCTAssertEqual(firstURL.lastPathComponent, "Логи чата.txt")
            XCTAssertEqual(directory.deletingLastPathComponent().resolvingSymlinksInPath().path,
                           FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
            XCTAssertNotEqual(directory, second.url.deletingLastPathComponent())
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["Логи чата.txt"])
            let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
            XCTAssertEqual(permissions as? Int, 0o700)
            #if os(iOS)
            let protection = try FileManager.default.attributesOfItem(atPath: firstURL.path)[.protectionKey]
            XCTAssertEqual(protection as? FileProtectionType, .complete)
            #endif
            XCTAssertEqual(try Data(contentsOf: first.url), bytes)
            withExtendedLifetime(first) {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: second.url), bytes)
        withExtendedLifetime(second) {}
    }

    func testOriginalImageExtensionComesFromBytesRatherThanSuppliedName() async throws {
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let image = Attachment(mediaId: "", kind: "image", mime: "image/jpeg",
                               fileName: "wrong.jpeg", size: data.count)
        let preview = try await MediaPreviewFile.make(data: data, attachment: image)
        XCTAssertEqual(preview.url.lastPathComponent, "wrong.png")
        XCTAssertEqual(try Data(contentsOf: preview.url), data)
        withExtendedLifetime(preview) {}
    }

    func testMalformedImageAndEmptyDocumentDoNotCreateAPreview() async throws {
        for (kind, bytes) in [("image", Data("не фото".utf8)), ("document", Data())] {
            let file = Attachment(mediaId: "1", kind: kind, mime: "image/png",
                                  fileName: "not-a-photo.png", size: bytes.count)
            do {
                _ = try await MediaPreviewFile.make(data: bytes, attachment: file)
                XCTFail("Создан просмотр некорректного вложения")
            } catch MeerBotError.invalidResponse {}
        }
    }

    func testUntrustedDocumentCannotSupplyActiveExtension() async throws {
        for (mime, name) in [("text/html", "page.txt"), ("application/octet-stream", "a.html"),
                             ("application/octet-stream", "a.sh")] {
            let file = Attachment(mediaId: "1", kind: "document", mime: mime, fileName: name, size: 3)
            do {
                _ = try await MediaPreviewFile.make(data: Data("abc".utf8), attachment: file)
                XCTFail("Не разрешать открытие активного содержимого")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadUnsupportedScheme)
            }
        }
    }
}
