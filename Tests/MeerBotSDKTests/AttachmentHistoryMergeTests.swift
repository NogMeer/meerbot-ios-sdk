import XCTest
@testable import MeerBotSDK

@MainActor
final class AttachmentHistoryMergeTests: XCTestCase {
    private let remote = [
        Attachment(mediaId: "remote-doc", kind: "document", mime: "text/plain", fileName: "info.txt", size: 12),
        Attachment(mediaId: "remote-image", kind: "image", mime: "image/jpeg", fileName: "photo.jpg", size: 100)
    ]

    func testHistoryResolvesFilesBothBeforeAndAfterStreamAcknowledgement() {
        for confirmed in [true, false] {
            let store = ChatStore()
            store.mergeServerMessages([ChatMessage(serverId: 40, role: "assistant", content: "Привет")])
            let local = remote.map { Attachment(mediaId: "", kind: $0.kind, mime: $0.mime, fileName: $0.fileName, size: $0.size) }
            let sent = store.appendUserMessage("", attachments: local)
            if confirmed { store.confirmUserMessage(localId: sent.id, serverId: 41) }
            XCTAssertEqual(store.lastServerMessageId, 40)
            let row = ChatMessage(serverId: 41, role: "user", content: "", attachments: remote)
            XCTAssertEqual(store.mergeServerMessages([row], clientIds: [41: sent.id]), 0)
            XCTAssertEqual(store.messages.last?.id, sent.id)
            XCTAssertEqual(store.messages.last?.attachments, remote)
            store.mergeServerMessages([ChatMessage(serverId: 41, role: "user", content: "")])
            XCTAssertEqual(store.messages.last?.attachments, remote)
            XCTAssertEqual(store.lastServerMessageId, 41)
        }
    }

    func testManagerReplayRecoversFilesWithoutDuplicatingMessage() {
        let store = ChatStore()
        store.appendOperatorMessage(content: "Ответ", authorName: nil, serverId: 42)
        store.mergeServerMessages([ChatMessage(serverId: 42, role: "assistant", content: "Ответ", attachments: remote)])
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.first?.attachments, remote)
    }
}
