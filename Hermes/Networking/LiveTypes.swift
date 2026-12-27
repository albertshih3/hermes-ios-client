import Foundation

enum LiveFailure: Error, Equatable, Sendable {
    case addressRefused
    case serverUnreachable
    case cloudflareRefused
    case cloudflareTokenIncomplete
    case unsupportedSignIn
    case wrongUsernameOrPassword
    case tooManyAttempts
    case signInEnded
    case wrongAddress
    case noMainChatYet
    case lookup(BotChatLookupFailure)
    case unreadableReply
    case timedOut

    var message: String {
        switch self {
        case .addressRefused:
            return "That server address isn’t supported. Use an https address."
        case .serverUnreachable:
            return "Couldn’t reach the server."
        case .cloudflareRefused:
            return "Cloudflare Access blocked the request. Check the Client ID and Client Secret."
        case .cloudflareTokenIncomplete:
            return "Enter both the Cloudflare Client ID and Cloudflare Client Secret."
        case .unsupportedSignIn:
            return "This server doesn’t support password sign-in."
        case .wrongUsernameOrPassword:
            return "Wrong username or password."
        case .tooManyAttempts:
            return "Too many attempts. Try again shortly."
        case .signInEnded:
            return "Your sign-in ended. Sign in again."
        case .wrongAddress:
            return "Wrong address. Check the server address."
        case .noMainChatYet:
            return "This profile has no main chat yet. Start one from the desktop app."
        case .lookup(let failure):
            switch failure {
            case .invalidBot:
                return "That profile name isn’t valid."
            case .connectionLost:
                return "The connection closed during lookup."
            case .serverError:
                return "The server returned an error."
            case .unreadableReply:
                return "The server’s reply couldn’t be read."
            case .unsupportedServer:
                return "This server doesn’t support main chat lookup."
            case .ambiguous:
                return "More than one main chat matched."
            case .unconfirmed:
                return "The main chat couldn’t be confirmed."
            case .titleUnavailable:
                return "The main chat title is already in use."
            }
        case .unreadableReply:
            return "The server’s reply couldn’t be read."
        case .timedOut:
            return "The server took too long to answer."
        }
    }
}

enum LiveState: Equatable, Sendable {
    case notSignedIn
    case signingIn
    case signedIn
    case opening
    case showing(lastLoaded: Date)
    case failed(LiveFailure)
}
