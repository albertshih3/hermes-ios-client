import Foundation
import Testing
@testable import Hermes

struct ServerAddressTests {
    @Test func acceptsHttpsHostAndOptionalPort() {
        #expect(ServerAddress.parse("chat.example")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("Chat.Example")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("chat.example:8443")?.origin == "https://chat.example:8443")
        #expect(ServerAddress.parse("https://chat.example")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("HTTPS://Chat.Example:443")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("chat.example:443")?.port == nil)
        #expect(ServerAddress.parse("https://chat.example:65535")?.origin == "https://chat.example:65535")
        #expect(ServerAddress.parse("https://[::1]:8443")?.origin == "https://[::1]:8443")
        #expect(ServerAddress.parse("chat.invalid")?.origin == "https://chat.invalid")
    }

    @MainActor
    @Test func explicit443MatchesRedirectWithoutPort() {
        let address = ServerAddress.parse("https://chat.example:443")!
        #expect(address.port == nil)
        #expect(address.origin == "https://chat.example")
        #expect(OriginClient.sameOrigin(URL(string: "https://chat.example/login"), as: address))
        #expect(OriginClient.sameOrigin(URL(string: "https://chat.example:443/login?x=1"), as: address))
        #expect(!OriginClient.sameOrigin(URL(string: "https://chat.example:8443/login"), as: address))
    }

    @Test func dropsPathQueryAndFragment() {
        #expect(ServerAddress.parse("https://chat.example/a/b?x=1#frag")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("chat.example/a/b?x=1#frag")?.origin == "https://chat.example")
        #expect(ServerAddress.parse("chat.example:8443/a?b#c")?.origin == "https://chat.example:8443")
        #expect(ServerAddress.parse("host/@path")?.origin == "https://host")
        #expect(ServerAddress.parse("https://chat.example/@user")?.origin == "https://chat.example")
    }

    @Test func refusesNonHttpsSchemesAndUserInfo() {
        let refused = [
            "",
            "https://",
            "http://chat.example",
            "ftp://chat.example",
            "wss://chat.example",
            "ws://chat.example",
            "file://chat.example",
            "user@chat.example",
            "user:pw@chat.example",
            "https://user@chat.example",
            "https://user:pw@chat.example",
            "@chat.example",
            "https://@chat.example",
            "chat.example/path with space",
            " chat.example",
            "chat.example ",
            "chat example",
            "chat.example\n",
            "chat.example\\path",
            "chat.example:0",
            "chat.example:99999",
            "chat.example:abc",
            "chat.example:",
            "https://chat.example:0",
            "https://chat.example:99999",
            "https:chat.example",
            "/just/a/path",
            "https:///just/a/path"
        ]
        for raw in refused {
            #expect(ServerAddress.parse(raw) == nil, "expected refused: \(raw)")
        }
    }
}
