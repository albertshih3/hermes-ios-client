import CryptoKit
import Foundation

/// Rejection codes only; frames and payload text are never included.
enum GatewayFrameRejection: String, Error, Equatable, Sendable {
    case inputTooLarge
    case invalidJSON
    case invalidVersion
    case invalidEnvelope
    case invalidId
    case invalidMethod
    case invalidParams
    case invalidEvent
    case invalidResponse
}

/// Small JSON tree built with Foundation. Foundation's JSONDecoder treats
/// `1.0` as an Int, so JSONSerialization's NSNumber type is used to keep
/// booleans and fractional numbers out of integer fields.
indirect enum GatewayJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([GatewayJSON])
    case object([String: GatewayJSON])

    static func from(foundation value: Any) -> GatewayJSON? {
        if value is NSNull {
            return .null
        }
        if let string = value as? String {
            return .string(string)
        }
        if let array = value as? [Any] {
            var converted: [GatewayJSON] = []
            for item in array {
                guard let element = GatewayJSON.from(foundation: item) else { return nil }
                converted.append(element)
            }
            return .array(converted)
        }
        if let dictionary = value as? [String: Any] {
            var converted: [String: GatewayJSON] = [:]
            for (key, item) in dictionary {
                guard let element = GatewayJSON.from(foundation: item) else { return nil }
                converted[key] = element
            }
            return .object(converted)
        }
        if let number = value as? NSNumber {
            let type = String(cString: number.objCType)
            switch type {
            case "c", "B":
                return .bool(number.boolValue)
            case "d", "f":
                return .double(number.doubleValue)
            case "Q":
                if let integer = Int(exactly: number.uint64Value) {
                    return .int(integer)
                }
                return .double(number.doubleValue)
            default:
                if let integer = Int(exactly: number.int64Value) {
                    return .int(integer)
                }
                return .double(number.doubleValue)
            }
        }
        return nil
    }

    var objectValue: [String: GatewayJSON]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    var arrayValue: [GatewayJSON]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    /// Strict integer: only an exact JSON integer value.
    var strictIntValue: Int? {
        guard case .int(let value) = self else { return nil }
        return value
    }

    static func encodeJSONString(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        return "\"\""
    }
}


/// SHA-256 content digest used to compare content without retaining payloads
/// and without Swift String canonical-equivalence collapsing UTF-8 variants.
struct GatewayFingerprint: Equatable, Hashable, Sendable {
    private let digest: [UInt8]

    init(bytes: [UInt8]) {
        digest = Array(SHA256.hash(data: Data(bytes)))
    }

    static func request(method: String, params: GatewayJSON) -> GatewayFingerprint {
        var bytes: [UInt8] = [1]
        appendString(method, to: &bytes)
        appendJSON(params, to: &bytes)
        return GatewayFingerprint(bytes: bytes)
    }

    static func event(_ event: GatewaySessionEvent) -> GatewayFingerprint {
        var bytes: [UInt8] = [2]
        appendString(event.type, to: &bytes)
        appendString(event.sessionID, to: &bytes)
        appendInt(event.seq, to: &bytes)
        switch event.payload {
        case .none:
            bytes.append(0)
        case .requestCancel(let cancel):
            bytes.append(1)
            appendString(cancel.id, to: &bytes)
            appendString(cancel.method, to: &bytes)
            appendString(cancel.reason, to: &bytes)
        case .other(let value):
            bytes.append(2)
            appendJSON(value, to: &bytes)
        }
        return GatewayFingerprint(bytes: bytes)
    }

    private static func appendString(_ string: String, to bytes: inout [UInt8]) {
        let utf8 = Array(string.utf8)
        appendInt(utf8.count, to: &bytes)
        bytes.append(contentsOf: utf8)
    }

    private static func appendInt(_ value: Int, to bytes: inout [UInt8]) {
        var raw = UInt64(bitPattern: Int64(value))
        for _ in 0..<8 {
            bytes.append(UInt8(truncatingIfNeeded: raw))
            raw >>= 8
        }
    }

    private static func appendJSON(_ value: GatewayJSON, to bytes: inout [UInt8]) {
        switch value {
        case .null:
            bytes.append(0)
        case .bool(let flag):
            bytes.append(1)
            bytes.append(flag ? 1 : 0)
        case .int(let number):
            bytes.append(2)
            appendInt(number, to: &bytes)
        case .double(let number):
            bytes.append(3)
            var bits = number.bitPattern
            for _ in 0..<8 {
                bytes.append(UInt8(truncatingIfNeeded: bits))
                bits >>= 8
            }
        case .string(let string):
            bytes.append(4)
            appendString(string, to: &bytes)
        case .array(let values):
            bytes.append(5)
            appendInt(values.count, to: &bytes)
            for item in values {
                appendJSON(item, to: &bytes)
            }
        case .object(let values):
            bytes.append(6)
            let entries = values.sorted { Array($0.key.utf8).lexicographicallyPrecedes(Array($1.key.utf8)) }
            appendInt(entries.count, to: &bytes)
            for (key, item) in entries {
                appendString(key, to: &bytes)
                appendJSON(item, to: &bytes)
            }
        }
    }
}

struct GatewayRequestCancel: Equatable, Sendable {
    let id: String
    let method: String
    let reason: String
}

struct GatewaySessionEvent: Equatable, Sendable {
    enum Payload: Equatable, Sendable {
        case none
        case requestCancel(GatewayRequestCancel)
        case other(GatewayJSON)
    }

    let type: String
    let sessionID: String
    let seq: Int
    let payload: Payload
    /// Chat-scoped replay epoch carried by authority-format events; absent or
    /// non-string values decode as nil. Fingerprints intentionally ignore it.
    let replayEpoch: String?
}

struct GatewayServerRequest: Equatable, Sendable {
    let id: String
    let method: String
    let params: GatewayJSON
}

enum GatewayResponse: Equatable, Sendable {
    case result(id: Int, value: GatewayJSON)
    case error(id: Int, code: Int)

    var id: Int {
        switch self {
        case .result(let id, _), .error(let id, _):
            return id
        }
    }
}

enum GatewayFrame: Equatable, Sendable {
    case ready(replayEpoch: String, sessionAuthority: Bool)
    case ignored
    case sessionEvent(GatewaySessionEvent)
    case serverRequest(GatewayServerRequest)
    case response(GatewayResponse)
}

enum GatewayFrameCodec {
    static let maximumInputBytes = 8 * 1024 * 1024

    /// Wire identifiers are 1 to 256 printable ASCII bytes (0x21...0x7E).
    static func isValidIdentifier(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= 256 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    static func decode(_ text: String) -> Result<GatewayFrame, GatewayFrameRejection> {
        guard text.utf8.count <= maximumInputBytes else { return .failure(.inputTooLarge) }
        let root: GatewayJSON
        do {
            let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
            guard let converted = GatewayJSON.from(foundation: object) else {
                return .failure(.invalidJSON)
            }
            root = converted
        } catch {
            return .failure(.invalidJSON)
        }
        do {
            return .success(try decodeRoot(root))
        } catch let rejection as GatewayFrameRejection {
            return .failure(rejection)
        } catch {
            return .failure(.invalidJSON)
        }
    }

    private static func decodeRoot(_ root: GatewayJSON) throws -> GatewayFrame {
        guard let object = root.objectValue else {
            throw GatewayFrameRejection.invalidEnvelope
        }
        guard object["jsonrpc"]?.stringValue == "2.0" else {
            throw GatewayFrameRejection.invalidVersion
        }

        if let methodValue = object["method"] {
            guard let method = methodValue.stringValue, !method.isEmpty else {
                throw GatewayFrameRejection.invalidMethod
            }
            if method == "event" {
                return try decodeEvent(object)
            }
            guard let id = object["id"]?.stringValue, isValidIdentifier(id) else {
                throw GatewayFrameRejection.invalidId
            }
            let params = object["params"] ?? .null
            if let paramsObject = params.objectValue,
               let sessionValue = paramsObject["session_id"],
               let requestSessionID = sessionValue.stringValue,
               !isValidIdentifier(requestSessionID) {
                throw GatewayFrameRejection.invalidParams
            }
            return .serverRequest(
                GatewayServerRequest(id: id, method: method, params: params)
            )
        }

        guard object["id"] != nil else { throw GatewayFrameRejection.invalidEnvelope }
        guard let id = object["id"]?.strictIntValue else { throw GatewayFrameRejection.invalidId }
        let hasResult = object["result"] != nil
        let hasError = object["error"] != nil
        guard hasResult != hasError else { throw GatewayFrameRejection.invalidResponse }
        if let result = object["result"] {
            return .response(.result(id: id, value: result))
        }
        guard let error = object["error"]?.objectValue,
              let code = error["code"]?.strictIntValue,
              error["message"]?.stringValue != nil
        else { throw GatewayFrameRejection.invalidResponse }
        return .response(.error(id: id, code: code))
    }

    private static func decodeEvent(_ object: [String: GatewayJSON]) throws -> GatewayFrame {
        guard object["id"] == nil else { throw GatewayFrameRejection.invalidId }
        guard let params = object["params"]?.objectValue else {
            throw GatewayFrameRejection.invalidParams
        }
        guard let type = params["type"]?.stringValue, !type.isEmpty else {
            throw GatewayFrameRejection.invalidEvent
        }
        if type == "gateway.ready" {
            guard let payload = params["payload"]?.objectValue,
                  let replayEpoch = payload["replay_epoch"]?.stringValue,
                  isValidIdentifier(replayEpoch)
            else { throw GatewayFrameRejection.invalidEvent }
            if let sessionID = params["session_id"] {
                guard let value = sessionID.stringValue, value.isEmpty else {
                    throw GatewayFrameRejection.invalidEvent
                }
            }
            guard params["seq"] == nil else { throw GatewayFrameRejection.invalidEvent }
            let authority: Bool
            switch payload["session_authority"] {
            case nil, .some(.null):
                authority = false
            case .some(.bool(let flag)):
                authority = flag
            default:
                throw GatewayFrameRejection.invalidEvent
            }
            return .ready(replayEpoch: replayEpoch, sessionAuthority: authority)
        }

        guard let sessionIDValue = params["session_id"] else {
            guard params["seq"] == nil else { throw GatewayFrameRejection.invalidEvent }
            return .ignored
        }
        guard let sessionID = sessionIDValue.stringValue else {
            throw GatewayFrameRejection.invalidEvent
        }
        if sessionID.isEmpty {
            guard params["seq"] == nil else { throw GatewayFrameRejection.invalidEvent }
            return .ignored
        }
        guard let event = decodeSessionEventParams(params) else {
            throw GatewayFrameRejection.invalidEvent
        }
        return .sessionEvent(event)
    }

    /// One session-event decoder used for both live frames and read entries.
    static func decodeSessionEventParams(_ params: [String: GatewayJSON]) -> GatewaySessionEvent? {
        guard let type = params["type"]?.stringValue, !type.isEmpty,
              let sessionID = params["session_id"]?.stringValue,
              isValidIdentifier(sessionID),
              let seq = params["seq"]?.strictIntValue, seq > 0
        else { return nil }
        let payloadValue = params["payload"]
        let payload: GatewaySessionEvent.Payload
        if type == "request.cancel" {
            guard let cancelObject = payloadValue?.objectValue,
                  let id = cancelObject["id"]?.stringValue,
                  isValidIdentifier(id)
            else { return nil }
            let method = cancelObject["method"]?.stringValue ?? ""
            let reason = cancelObject["reason"]?.stringValue ?? ""
            payload = .requestCancel(GatewayRequestCancel(id: id, method: method, reason: reason))
        } else if let payloadValue {
            payload = .other(payloadValue)
        } else {
            payload = .none
        }
        return GatewaySessionEvent(
            type: type,
            sessionID: sessionID,
            seq: seq,
            payload: payload,
            replayEpoch: params["replay_epoch"]?.stringValue
        )
    }

    static func encodeSessionEventsSince(id: Int, sessionID: String, lastSeen: Int) -> String {
        let quotedSession = GatewayJSON.encodeJSONString(sessionID)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.events.since\",\"params\":{\"session_id\":\(quotedSession),\"last_seen\":\(lastSeen)}}"
    }

    static func encodeSessionList(id: Int, profile: String, title: String) -> String {
        let quotedProfile = GatewayJSON.encodeJSONString(profile)
        let quotedTitle = GatewayJSON.encodeJSONString(title)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.list\",\"params\":{\"profile\":\(quotedProfile),\"title\":\(quotedTitle),\"limit\":200,\"include_hidden\":true}}"
    }

    static func encodeSessionCreate(id: Int, profile: String) -> String {
        let quotedProfile = GatewayJSON.encodeJSONString(profile)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.create\",\"params\":{\"profile\":\(quotedProfile),\"hidden\":true,\"follow_profile_config\":true}}"
    }

    static func encodeTitledSessionCreate(id: Int, profile: String, title: String) -> String {
        let quotedProfile = GatewayJSON.encodeJSONString(profile)
        let quotedTitle = GatewayJSON.encodeJSONString(title)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.create\",\"params\":{\"profile\":\(quotedProfile),\"title\":\(quotedTitle),\"source\":\"gui\",\"hidden\":true,\"follow_profile_config\":true}}"
    }

    static func encodeSessionTitle(id: Int, sessionID: String, title: String) -> String {
        let quotedSession = GatewayJSON.encodeJSONString(sessionID)
        let quotedTitle = GatewayJSON.encodeJSONString(title)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.title\",\"params\":{\"session_id\":\(quotedSession),\"title\":\(quotedTitle)}}"
    }

    /// Explicit wire mapping: the internal `allowOnce` action is sent as
    /// `"once"`, and no other choice can be encoded here.
    static func wireValue(for choice: ApprovalChoice) -> String {
        switch choice {
        case .allowOnce:
            return "once"
        case .deny:
            return "deny"
        }
    }

    static func encodeApprovalAnswer(id: String, choice: ApprovalChoice) -> String {
        let quotedID = GatewayJSON.encodeJSONString(id)
        let quotedChoice = GatewayJSON.encodeJSONString(wireValue(for: choice))
        return "{\"jsonrpc\":\"2.0\",\"id\":\(quotedID),\"result\":{\"choice\":\(quotedChoice)}}"
    }

    static func encodeSessionResume(id: Int, profile: String, sessionID: String) -> String {
        let quotedProfile = GatewayJSON.encodeJSONString(profile)
        let quotedSession = GatewayJSON.encodeJSONString(sessionID)
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"session.resume\",\"params\":{\"profile\":\(quotedProfile),\"session_id\":\(quotedSession),\"omit_messages\":true}}"
    }

    static func encodeApprovalRespond(
        id: Int,
        profile: String,
        sessionID: String,
        executionGeneration: Int,
        promptID: String,
        choice: ApprovalChoice
    ) -> String {
        let quotedProfile = GatewayJSON.encodeJSONString(profile)
        let quotedSession = GatewayJSON.encodeJSONString(sessionID)
        let quotedPrompt = GatewayJSON.encodeJSONString(promptID)
        let quotedChoice = GatewayJSON.encodeJSONString(wireValue(for: choice))
        return "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"approval.respond\",\"params\":{\"profile\":\(quotedProfile),\"session_id\":\(quotedSession),\"execution_generation\":\(executionGeneration),\"prompt_id\":\(quotedPrompt),\"choice\":\(quotedChoice)}}"
    }
}
