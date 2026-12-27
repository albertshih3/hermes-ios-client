import Foundation
import Testing
@testable import Hermes

struct ChatHistoryTests {
    private func decode(_ json: String) -> ChatHistoryPage? {
        ChatHistoryDecoder.decode(Data(json.utf8))
    }

    @Test func decodesVisibleRowsWithDisplayRulesAndServerOrder() throws {
        let json = #"""
        {
          "session_id":"s-1",
          "profile":"default",
          "unknown_top":{"anything":true},
          "messages":[
            {"id":1,"role":"user","content":"plain user","timestamp":1000,"display_kind":null},
            {"id":2,"role":"user","content":"empty kind","timestamp":1001,"display_kind":""},
            {"id":3,"role":"user","content":"steer kind","timestamp":1002,"display_kind":"steer"},
            {"id":4,"role":"user","content":"other user kind","timestamp":1003,"display_kind":"notice"},
            {"id":5,"role":"assistant","content":"assistant normal","timestamp":1004.25,"display_kind":null},
            {"id":6,"role":"assistant","content":"raw content","display_content":"display wins","timestamp":1005,"display_kind":"tool"},
            {"id":7,"role":"assistant","content":"hidden","timestamp":1006,"display_kind":"hidden"},
            {"id":8,"role":"system","content":"system row","timestamp":1007,"display_kind":null},
            {"id":9,"role":"user","content":"   \n","timestamp":1008,"display_kind":null},
            {"id":10,"role":"assistant","content":"fallback content","display_content":7,"timestamp":1009,"unknown_extra":[1,2]}
          ],
          "pagination":{"has_more":true,"next_cursor":"cursor-2","limit":100,"returned":10}
        }
        """#
        let page = try #require(decode(json))
        #expect(page.hasMore)
        #expect(page.nextCursor == "cursor-2")
        #expect(page.messages.map(\.id) == [
            "hermes-1",
            "hermes-2",
            "hermes-3",
            "hermes-5",
            "hermes-6",
            "hermes-10"
        ])
        #expect(page.messages.map(\.text) == [
            "plain user",
            "empty kind",
            "steer kind",
            "assistant normal",
            "display wins",
            "fallback content"
        ])
        #expect(page.messages.map(\.role) == [
            .user,
            .user,
            .user,
            .assistant,
            .assistant,
            .assistant
        ])
        #expect(page.messages.allSatisfy { $0.delivery == .delivered })
        #expect(page.messages[3].timestamp == Date(timeIntervalSince1970: 1004.25))
        #expect(page.messages[5].timestamp == Date(timeIntervalSince1970: 1009))
    }

    @Test func emptyDisplayContentSkipsInsteadOfFallingBack() throws {
        let json = #"{"session_id":"s","profile":"default","messages":[{"id":1,"role":"assistant","content":"fallback","display_content":"","timestamp":1}],"pagination":{"has_more":false,"next_cursor":null}}"#
        let page = try #require(decode(json))
        #expect(page.messages.isEmpty)
        #expect(!page.hasMore)
        #expect(page.nextCursor == nil)
    }

    @Test func plainTextIsPreservedExactly() throws {
        let text = "# Title **bold** [link](https://evil.example/a_b?c=1) <tag> &amp;\n\n  spaced  "
        let json = "{\"session_id\":\"s\",\"profile\":\"default\",\"messages\":[{\"id\":7,\"role\":\"assistant\",\"content\":\(GatewayJSON.encodeJSONString(text)),\"timestamp\":1}],\"pagination\":{\"has_more\":false,\"next_cursor\":null}}"
        let page = try #require(decode(json))
        #expect(page.messages.count == 1)
        #expect(page.messages[0].text == text)
        #expect(page.messages[0].id == "hermes-7")
    }

    @Test func wrongTypedIdentityFieldsMakeWholePageUnreadable() {
        let badRows = [
            #"{"id":"1","role":"user","content":"x","timestamp":1}"#,
            #"{"id":1.0,"role":"user","content":"x","timestamp":1}"#,
            #"{"id":true,"role":"user","content":"x","timestamp":1}"#,
            #"{"role":"user","content":"x","timestamp":1}"#,
            #"{"id":1,"role":7,"content":"x","timestamp":1}"#,
            #"{"id":1,"role":null,"content":"x","timestamp":1}"#,
            #"{"id":1,"role":"user","content":"x"}"#,
            #"{"id":1,"role":"user","content":"x","timestamp":"1"}"#,
            #"{"id":1,"role":"user","content":"x","timestamp":true}"#,
            #"{"id":1,"role":"user","content":"x","timestamp":null}"#,
            "not an object"
        ]
        for bad in badRows {
            let json = "{\"session_id\":\"s\",\"profile\":\"default\",\"messages\":[{\"id\":2,\"role\":\"user\",\"content\":\"ok\",\"timestamp\":2},\(bad)],\"pagination\":{\"has_more\":false,\"next_cursor\":null}}"
            #expect(decode(json) == nil)
        }
    }

    @Test func malformedEnvelopeAndPaginationAreUnreadable() {
        let cases = [
            "not json",
            "{}{}",
            #"{"messages":[],"pagination":{"has_more":null,"next_cursor":null}}"#,
            #"{"messages":[],"pagination":{"has_more":true,"next_cursor":7}}"#,
            #"{"messages":"nope","pagination":{"has_more":false,"next_cursor":null}}"#,
            #"{"messages":[],"pagination":[]}"#,
            #"{"messages":[]}"#
        ]
        for json in cases {
            #expect(decode(json) == nil)
        }
    }

    @Test func oldestPageWithoutHasMoreIsRefused() {
        let json = #"{"session_id":"s","profile":"default","messages":[{"id":1,"role":"user","content":"oldest","timestamp":1}],"pagination":{"limit":100,"offset":0,"order":"oldest","returned":1}}"#
        #expect(decode(json) == nil)
    }

    @Test func missingContentOrWrongContentTypeIsSkipped() throws {
        let json = #"{"session_id":"s","profile":"default","messages":[{"id":1,"role":"assistant","content":null,"timestamp":1},{"id":2,"role":"user","content":7,"timestamp":2},{"id":3,"role":"assistant","display_content":false,"content":null,"timestamp":3},{"id":4,"role":"assistant","content":"ok","display_kind":"anything","timestamp":4}],"pagination":{"has_more":false,"next_cursor":null}}"#
        let page = try #require(decode(json))
        #expect(page.messages.map(\.id) == ["hermes-4"])
    }
}
