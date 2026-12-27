import Foundation
import Testing
@testable import Hermes

struct GatewayFrameTests {
    @Test func decoderRejectsMalformedEnvelopesAndStrictIds() {
        let oversized = String(repeating: "a", count: GatewayFrameCodec.maximumInputBytes + 1)
        #expect(GatewayFrameCodec.decode(oversized) == .failure(.inputTooLarge))

        let cases: [(String, GatewayFrameRejection)] = [
            ("[]", .invalidEnvelope),
            ("{}", .invalidVersion),
            (#"{"jsonrpc":"1.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"e"}}}"#, .invalidVersion),
            (#"{"jsonrpc":"2.0","id":true,"result":{}}"#, .invalidId),
            (#"{"jsonrpc":"2.0","id":1.5,"result":{}}"#, .invalidId),
            (#"{"jsonrpc":"2.0","id":"1","result":{}}"#, .invalidId),
            (#"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-1,"message":"x"}}"#, .invalidResponse),
            (#"{"jsonrpc":"2.0","id":1}"#, .invalidResponse),
            (#"{"jsonrpc":"2.0","id":"","method":"approval","params":{}}"#, .invalidId),
            (#"{"jsonrpc":"2.0","id":7,"method":"approval","params":{}}"#, .invalidId),
            (#"{"jsonrpc":"2.0","id":"srq-1","method":"","params":{}}"#, .invalidMethod),
            (#"{"jsonrpc":"2.0","id":"srq-1","method":7,"params":{}}"#, .invalidMethod),
            (#"{"jsonrpc":"2.0","id":"srq-1","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"e"}}}"#, .invalidId),
            ("not json", .invalidJSON)
        ]
        for (text, expected) in cases {
            #expect(GatewayFrameCodec.decode(text) == .failure(expected))
        }
    }

    @Test func decoderRejectsInexactIntegersInIntegerFields() {
        for value in ["1e3", "9223372036854775808", "1.0", "true"] {
            #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"id\":\(value),\"result\":{}}") == .failure(.invalidId))
            #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"status.update\",\"session_id\":\"live-1\",\"seq\":\(value)}}") == .failure(.invalidEvent))
            #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\(value),\"message\":\"x\"}}") == .failure(.invalidResponse))
        }
    }

    @Test func encoderMapsOnlyOnceAndDenyExplicitly() {
        #expect(GatewayFrameCodec.encodeSessionEventsSince(id: 7, sessionID: "live-1", lastSeen: 3) == #"{"jsonrpc":"2.0","id":7,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#)
        #expect(GatewayFrameCodec.wireValue(for: .allowOnce) == "once")
        #expect(GatewayFrameCodec.wireValue(for: .deny) == "deny")
        #expect(GatewayFrameCodec.encodeApprovalAnswer(id: "srq-1", choice: .allowOnce) == #"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"once"}}"#)
        #expect(GatewayFrameCodec.encodeApprovalAnswer(id: "srq-1", choice: .deny) == #"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"deny"}}"#)
        #expect(GatewayFrameCodec.encodeSessionResume(id: 1, profile: "profile-a", sessionID: "live-1") == #"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"live-1","omit_messages":true}}"#)
        #expect(GatewayFrameCodec.encodeApprovalRespond(id: 2, profile: "profile-a", sessionID: "live-2", executionGeneration: 4, promptID: "p-1", choice: .allowOnce) == #"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"live-2","execution_generation":4,"prompt_id":"p-1","choice":"once"}}"#)
        #expect(GatewayFrameCodec.encodeApprovalRespond(id: 3, profile: "profile-a", sessionID: "live-2", executionGeneration: 4, promptID: "p-1", choice: .deny) == #"{"jsonrpc":"2.0","id":3,"method":"approval.respond","params":{"profile":"profile-a","session_id":"live-2","execution_generation":4,"prompt_id":"p-1","choice":"deny"}}"#)
    }

    @Test func sessionEventReplayEpochIsOptionalStringAndFingerprintIgnoresIt() {
        func event(_ text: String) -> GatewaySessionEvent? {
            if case .success(.sessionEvent(let event)) = GatewayFrameCodec.decode(text) { return event }
            return nil
        }
        let present = event(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1,"replay_epoch":"epoch-a","payload":{"x":1}}}"#)
        let absent = event(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1,"payload":{"x":1}}}"#)
        let nonString = event(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1,"replay_epoch":7,"payload":{"x":1}}}"#)
        #expect(present?.replayEpoch == "epoch-a")
        #expect(absent?.replayEpoch == nil)
        #expect(nonString?.replayEpoch == nil)
        guard let present, let absent, let nonString else {
            Issue.record("Expected decoded session events")
            return
        }
        #expect(GatewayFingerprint.event(present) == GatewayFingerprint.event(absent))
        #expect(GatewayFingerprint.event(present) == GatewayFingerprint.event(nonString))
    }

    @Test func decoderEnforcesPrintableASCIIIdentifiers() {
        let maxID = String(repeating: "a", count: 256)
        let tooLongID = String(repeating: "a", count: 257)
        let validRequest = "{\"jsonrpc\":\"2.0\",\"id\":\"\(maxID)\",\"method\":\"approval\",\"params\":{\"session_id\":\"live-1\"}}"
        if case .success(.serverRequest(let request)) = GatewayFrameCodec.decode(validRequest) {
            #expect(request.id == maxID)
        } else {
            Issue.record("Expected 256-byte ASCII request id to decode")
        }
        #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"id\":\"\(tooLongID)\",\"method\":\"approval\",\"params\":{}}") == .failure(.invalidId))
        for badID in ["bad id", "caf\u{00E9}", "line\\n", "del\u{7F}"] {
            let text = "{\"jsonrpc\":\"2.0\",\"id\":\"\(badID)\",\"method\":\"approval\",\"params\":{}}"
            #expect(GatewayFrameCodec.decode(text) == .failure(.invalidId), "\(badID)")
        }
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"bad id","seq":1}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"status.update\",\"session_id\":\"\(tooLongID)\",\"seq\":1}}") == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"bad epoch"}}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"gateway.ready\",\"payload\":{\"replay_epoch\":\"\(tooLongID)\"}}}") == .failure(.invalidEvent))
        if case .success(.ready(let epoch, _)) = GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"gateway.ready\",\"payload\":{\"replay_epoch\":\"\(maxID)\"}}}") {
            #expect(epoch == maxID)
        } else {
            Issue.record("Expected 256-byte ASCII replay_epoch to decode")
        }
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"bad id"}}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"request.cancel\",\"session_id\":\"live-1\",\"seq\":2,\"payload\":{\"id\":\"\(tooLongID)\"}}}") == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"bad id"}}"#) == .failure(.invalidParams))
        if case .success(.serverRequest) = GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":7}}"#) {
            // Wrong-typed session_id is handled by conversation conflict checks.
        } else {
            Issue.record("Expected wrong-typed session_id to stay a frame")
        }
    }

    @Test func decoderBuildsTypedFramesAndStrictEventRules() {
        func decoded(_ text: String) -> GatewayFrame? {
            if case .success(let frame) = GatewayFrameCodec.decode(text) { return frame }
            return nil
        }
        #expect(decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","session_id":"","payload":{"replay_epoch":"epoch-a"}}}"#) == .ready(replayEpoch: "epoch-a", sessionAuthority: false))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":""}}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","session_id":"live-1","payload":{"replay_epoch":"epoch-a"}}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","seq":1,"payload":{"replay_epoch":"epoch-a"}}}"#) == .failure(.invalidEvent))
        #expect(decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"skin.changed","session_id":""}}"#) == .ignored)
        #expect(decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"skin.changed"}}"#) == .ignored)
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"skin.changed","session_id":"","seq":1}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":true}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1.5}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":0}}"#) == .failure(.invalidEvent))
        if case .sessionEvent(let event)? = decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":4}}"#) {
            #expect(event.type == "status.update")
            #expect(event.sessionID == "live-1")
            #expect(event.seq == 4)
            #expect(event.payload == .none)
        } else {
            Issue.record("Expected session event")
        }
        if case .sessionEvent(let cancelEvent)? = decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}}"#) {
            #expect(cancelEvent.payload == .requestCancel(GatewayRequestCancel(id: "srq-1", method: "approval", reason: "interrupted")))
        } else {
            Issue.record("Expected request.cancel event")
        }
        if case .sessionEvent(let cancelWithoutReason)? = decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"id":"srq-1","method":"approval"}}}"#) {
            #expect(cancelWithoutReason.payload == .requestCancel(GatewayRequestCancel(id: "srq-1", method: "approval", reason: "")))
        } else {
            Issue.record("Expected request.cancel with only an id to decode")
        }
        if case .sessionEvent(let idOnlyCancel)? = decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"id":"srq-1"}}}"#) {
            #expect(idOnlyCancel.payload == .requestCancel(GatewayRequestCancel(id: "srq-1", method: "", reason: "")))
        } else {
            Issue.record("Expected id-only request.cancel to decode")
        }
        if case .sessionEvent(let emptyFields)? = decoded(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"id":"srq-1","method":"","reason":""}}}"#) {
            #expect(emptyFields.payload == .requestCancel(GatewayRequestCancel(id: "srq-1", method: "", reason: "")))
        } else {
            Issue.record("Expected empty method and reason to decode")
        }
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"method":"approval","reason":"interrupted"}}}"#) == .failure(.invalidEvent))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":5,"payload":{"id":"","method":"approval","reason":"interrupted"}}}"#) == .failure(.invalidEvent))
        if case .serverRequest(let request)? = decoded(#"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":7}"#) {
            #expect(request.id == "srq-1")
            #expect(request.method == "approval")
            #expect(request.params == .int(7))
        } else {
            Issue.record("Expected server request with bad params kept for desktop-only")
        }
        #expect(decoded(#"{"jsonrpc":"2.0","id":9,"error":{"code":-32603,"message":"x"}}"#) == .response(.error(id: 9, code: -32603)))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","id":9,"error":{"code":true,"message":"x"}}"#) == .failure(.invalidResponse))
        #expect(GatewayFrameCodec.decode(#"{"jsonrpc":"2.0","id":9,"error":{"code":1.5,"message":"x"}}"#) == .failure(.invalidResponse))
    }
}
