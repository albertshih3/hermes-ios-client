import Foundation

/// Validated Hermes server address: always https, a host and an optional port.
/// Path, query and fragment are dropped. User info, other schemes, http and
/// whitespace are refused.
struct ServerAddress: Equatable, Sendable {
    let host: String
    let port: Int?

    var authority: String {
        guard let port else { return host }
        return "\(host):\(port)"
    }

    var origin: String {
        "https://\(authority)"
    }

    static func parse(_ raw: String) -> ServerAddress? {
        guard !raw.isEmpty else { return nil }
        guard !raw.unicodeScalars.contains(where: { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }) else { return nil }
        guard !raw.contains("\\") else { return nil }

        let candidate: String
        if let range = raw.range(of: "://") {
            let scheme = String(raw[..<range.lowerBound])
            guard scheme.lowercased() == "https" else { return nil }
            candidate = raw
        } else {
            candidate = "https://\(raw)"
        }

        if let schemeRange = candidate.range(of: "://") {
            var authority = String(candidate[schemeRange.upperBound...])
            if let end = authority.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
                authority = String(authority[..<end])
            }
            if authority.hasSuffix(":") { return nil }
        }
        guard let components = URLComponents(string: candidate) else { return nil }
        guard components.scheme?.lowercased() == "https" else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        guard let rawHost = components.host, !rawHost.isEmpty else { return nil }
        let host = rawHost.lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-:[]_")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        if let port = components.port {
            guard (1...65535).contains(port) else { return nil }
            return ServerAddress(host: host, port: port == 443 ? nil : port)
        }
        return ServerAddress(host: host, port: nil)
    }
}
