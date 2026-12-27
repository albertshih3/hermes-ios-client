import SwiftUI

@main
struct HermesApp: App {
    @State private var model = AppModel(credentialStore: KeychainCredentialStore())

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}
