import Foundation

public struct QuickReply: Identifiable, Equatable, Sendable, Decodable {
    public let id: String
    public let text: String
}

enum ChatTap: Sendable {
    case reply(messageId: Int, buttonId: String)
    case quickReply(String)
}

public struct MessageAction: Identifiable, Equatable, Sendable {
    public enum Scale: String, Sendable {
        case stars, thumbs
        public var values: [Int] { self == .stars ? [1, 2, 3, 4, 5] : [1, 5] }
    }
    public enum Kind: Equatable, Sendable {
        case link(URL)
        case reply
        case rating(scale: Scale, value: Int?)
    }
    public let id: String
    public let text: String
    public internal(set) var kind: Kind

    static func link(_ raw: Any?) -> URL? {
        guard let raw = raw as? String, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              !["javascript", "file", "data", "http", "vbscript", "blob", "about"].contains(scheme),
              scheme != "https" || url.host?.isEmpty == false else { return nil }
        return url
    }

    static func parse(_ raw: [[String: Any]]) -> [MessageAction] {
        var actions: [MessageAction] = []
        for (index, item) in raw.enumerated() {
            let id = item["id"] as? String ?? String(index)
            guard !id.isEmpty, !actions.contains(where: { $0.id == id }) else { continue }
            let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let kind: Kind
            switch item["type"] as? String ?? "link" {
            case "link":
                guard !text.isEmpty, let url = link(item["url"]) else { continue }
                kind = .link(url)
            case "reply":
                guard !text.isEmpty else { continue }
                kind = .reply
            case "rating":
                guard let scale = Scale(rawValue: item["scale"] as? String ?? "") else { continue }
                let value = item["value"] as? Int
                if let value, !scale.values.contains(value) { continue }
                kind = .rating(scale: scale, value: value)
            default: continue
            }
            actions.append(MessageAction(id: id, text: text, kind: kind))
            if actions.count == 6 { break }
        }
        return actions
    }

    static func legacy(_ buttons: [MessageButton]) -> [MessageAction] {
        buttons.map { MessageAction(id: String($0.id), text: $0.text, kind: .link($0.url)) }
    }
}
