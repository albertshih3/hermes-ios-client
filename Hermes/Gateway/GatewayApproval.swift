import Foundation

/// Converts a server request into a safe actionable approval offer when the
/// wire params qualify. Everything else is desktop-only and never answerable.
enum GatewayApprovalParser {
    static func offer(for request: GatewayServerRequest, session: SessionKey) -> ApprovalOffer? {
        guard request.method == "approval",
              let params = request.params.objectValue
        else { return nil }
        if let kindValue = params["kind"], kindValue != .null {
            guard let kind = kindValue.stringValue, kind == "command" else { return nil }
        }
        guard let requestID = params["request_id"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(requestID)
        else { return nil }
        let command: String
        let hasCommand: Bool
        if let commandValue = params["command"] {
            guard let value = commandValue.stringValue else { return nil }
            command = value
            hasCommand = value.unicodeScalars.contains { !$0.properties.isWhitespace }
        } else {
            command = ""
            hasCommand = false
        }
        let description: String
        if let descriptionValue = params["description"] {
            guard let value = descriptionValue.stringValue else { return nil }
            description = value
        } else {
            description = ""
        }
        let descriptionVisible = hasVisibleText(description)
        guard hasCommand || descriptionVisible else { return nil }
        guard let choiceValues = params["choices"]?.arrayValue else { return nil }
        var sawOnce = false
        var sawDeny = false
        for choiceValue in choiceValues {
            guard let raw = choiceValue.stringValue else { return nil }
            if raw == "once" { sawOnce = true }
            if raw == "deny" { sawDeny = true }
        }
        var choices: [ApprovalChoice] = []
        if sawOnce { choices.append(.allowOnce) }
        if sawDeny { choices.append(.deny) }
        guard !choices.isEmpty else { return nil }
        let title = sanitize(hasCommand ? command : description)
        let detail = hasCommand ? sanitize(description) : ""
        return ApprovalOffer(
            id: requestID,
            rpcRequestID: request.id,
            scope: session.scope,
            conversationID: session.conversationID,
            title: title,
            detail: detail,
            choices: choices,
            expiresAt: nil,
            hasCommand: hasCommand
        )
    }

    static func hasVisibleText(_ raw: String) -> Bool {
        raw.unicodeScalars.contains { scalar in
            !isInvisibleScalar(scalar)
        }
    }

    static func isInvisibleScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace || scalar.value == 0x2800 {
            return true
        }
        return isUnsafeDisplayScalar(scalar)
    }

    static func isUnsafeDisplayScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\t" {
            return false
        }
        if scalar.value == 0x2800 {
            return true
        }
        let properties = scalar.properties
        switch properties.generalCategory {
        case .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
            return true
        default:
            break
        }
        return properties.isDefaultIgnorableCodePoint
            || properties.isVariationSelector
            || properties.isBidiControl
    }

    static func sanitize(_ raw: String) -> String {
        var output = ""
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                output.unicodeScalars.append(scalar)
                continue
            }
            if scalar == "\\" {
                output += "\\\\"
                continue
            }
            if isUnsafeDisplayScalar(scalar) {
                let hex = String(scalar.value, radix: 16, uppercase: true)
                let padded = String(repeating: "0", count: max(0, 4 - hex.count)) + hex
                output += "\\u{\(padded)}"
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}
