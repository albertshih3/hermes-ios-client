import Foundation

/// Deterministic fixture scenarios selectable only via DEBUG launch arguments.
enum FixtureScenario: String, Equatable, Sendable, CaseIterable {
    case standard
    case busy
    case unconfirmed
}

/// Reproducible DEBUG-only screenshot/QA notices.
enum FixtureNotice: String, Equatable, Sendable, CaseIterable {
    case attachments
    case audio
    case calls
}

/// Options parsed only from explicit DEBUG launch arguments. Production builds
/// never parse these flags and always resolve to the disconnected state.
struct FixtureLaunchOptions: Equatable, Sendable {
    var scenario: FixtureScenario = .standard
    /// Fixture agent alias: hermes (main/default), mint, or citrus.
    var agentAlias: String?
    var openDrawer: Bool = false
    var longHistory: Bool = false
    var autoSend: Bool = false
    var notice: FixtureNotice?
    var focusComposer: Bool = false

    init(
        scenario: FixtureScenario = .standard,
        agentAlias: String? = nil,
        openDrawer: Bool = false,
        longHistory: Bool = false,
        autoSend: Bool = false,
        notice: FixtureNotice? = nil,
        focusComposer: Bool = false
    ) {
        self.scenario = scenario
        self.agentAlias = agentAlias
        self.openDrawer = openDrawer
        self.longHistory = longHistory
        self.autoSend = autoSend
        self.notice = notice
        self.focusComposer = focusComposer
    }
}

/// Resolves launch arguments. Production always starts in the honest
/// disconnected state; fixture arguments exist only in DEBUG builds.
struct LaunchConfiguration: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case productionDisconnected
        case debugFixtures(FixtureLaunchOptions)
    }

    let mode: Mode

    static var current: LaunchConfiguration {
        #if DEBUG
        return resolve(arguments: ProcessInfo.processInfo.arguments, debugBuild: true)
        #else
        return resolve(arguments: [], debugBuild: false)
        #endif
    }

    static func resolve(arguments: [String], debugBuild: Bool) -> LaunchConfiguration {
        #if DEBUG
        if debugBuild, arguments.contains("--hermes-fixtures") {
            return LaunchConfiguration(mode: .debugFixtures(parseOptions(arguments)))
        }
        #endif
        _ = arguments
        _ = debugBuild
        return LaunchConfiguration(mode: .productionDisconnected)
    }

    #if DEBUG
    private static func parseOptions(_ arguments: [String]) -> FixtureLaunchOptions {
        var options = FixtureLaunchOptions()

        if let value = value(after: "--hermes-scenario", in: arguments),
           let scenario = FixtureScenario(rawValue: value) {
            options.scenario = scenario
        }
        if let value = value(after: "--hermes-agent", in: arguments) {
            options.agentAlias = value.lowercased()
        }
        if let value = value(after: "--hermes-notice", in: arguments) {
            options.notice = FixtureNotice(rawValue: value.lowercased())
        }
        options.openDrawer = arguments.contains("--hermes-open-drawer")
            || arguments.contains("--hermes-open-switcher")
        options.longHistory = arguments.contains("--hermes-long-history")
        options.autoSend = arguments.contains("--hermes-autosend")
        options.focusComposer = arguments.contains("--hermes-focus-composer")
        return options
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: flag),
              flagIndex + 1 < arguments.count
        else { return nil }
        return arguments[flagIndex + 1]
    }
    #endif
}
