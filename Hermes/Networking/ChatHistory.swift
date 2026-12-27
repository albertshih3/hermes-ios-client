import Foundation

struct ChatHistoryPage: Equatable, Sendable {
    let messages: [ChatMessage]
    let hasMore: Bool
    let nextCursor: String?
}

/// Plain-value decoder for one history page. Rows with a wrong-typed id, role
/// or timestamp make the whole page unreadable; unknown extra keys are fine.
enum ChatHistoryDecoder {
    static func decode(_ data: Data) -> ChatHistoryPage? {
        guard let foundation = try? JSONSerialization.jsonObject(with: data),
              let root = GatewayJSON.from(foundation: foundation),
              let object = root.objectValue,
              let rows = object["messages"]?.arrayValue,
              let pagination = object["pagination"]?.objectValue,
              let hasMore = pagination["has_more"]?.boolValue
        else { return nil }

        let nextCursor: String?
        switch pagination["next_cursor"] {
        case .none, .some(.null):
            nextCursor = nil
        case .some(.string(let value)):
            nextCursor = value
        default:
            return nil
        }

        var messages: [ChatMessage] = []
        for entry in rows {
            guard let row = entry.objectValue else { return nil }
            guard let id = row["id"]?.strictIntValue else { return nil }
            guard let roleValue = row["role"], case .string(let role) = roleValue else {
                return nil
            }
            guard let timestampValue = row["timestamp"] else { return nil }
            let timestamp: Double
            switch timestampValue {
            case .int(let value):
                timestamp = Double(value)
            case .double(let value):
                timestamp = value
            default:
                return nil
            }

            let displayKind = row["display_kind"]
            let kindString: String?
            let kindIsNull: Bool
            switch displayKind {
            case .none, .some(.null):
                kindString = nil
                kindIsNull = true
            case .some(.string(let value)):
                kindString = value
                kindIsNull = false
            default:
                kindString = nil
                kindIsNull = false
            }

            let messageRole: MessageRole
            switch role {
            case "user":
                if kindIsNull {
                    messageRole = .user
                } else if let kindString, kindString.isEmpty || kindString == "steer" {
                    messageRole = .user
                } else {
                    continue
                }
            case "assistant":
                if let kindString, kindString == "hidden" {
                    continue
                }
                messageRole = .assistant
            default:
                continue
            }

            let text: String?
            if let displayContent = row["display_content"], case .string(let value) = displayContent {
                text = value
            } else if let content = row["content"], case .string(let value) = content {
                text = value
            } else {
                text = nil
            }
            guard let text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }

            messages.append(
                ChatMessage(
                    id: "hermes-\(id)",
                    role: messageRole,
                    text: text,
                    timestamp: Date(timeIntervalSince1970: timestamp),
                    delivery: .delivered
                )
            )
        }
        return ChatHistoryPage(messages: messages, hasMore: hasMore, nextCursor: nextCursor)
    }
}
