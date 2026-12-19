import SwiftUI

struct RootView: View {
    let model: AppModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var menuFocused: Bool
    @AccessibilityFocusState private var drawerCloseFocused: Bool
    private var theme: HermesTheme { .palette(for: colorScheme) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack {
                ChatScreen(
                    model: model,
                    screenWidth: width,
                    menuFocus: $menuFocused
                )

                if model.isDrawerOpen {
                    theme.scrim.color.opacity(0.22)
                        .ignoresSafeArea()
                        .onTapGesture {
                            model.closeDrawer()
                        }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                        .zIndex(1)

                    HStack(spacing: 0) {
                        DrawerView(
                            model: model,
                            screenWidth: width,
                            closeFocus: $drawerCloseFocused
                        )
                        Spacer(minLength: 0)
                    }
                    .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    .zIndex(2)
                }
            }
            .background(theme.background.color)
            .animation(reduceMotion ? nil : .snappy(duration: 0.26), value: model.isDrawerOpen)
            .onChange(of: model.isDrawerOpen) { _, isOpen in
                Task { @MainActor in
                    if isOpen {
                        drawerCloseFocused = true
                    } else {
                        menuFocused = true
                    }
                }
            }
        }
        .background(theme.background.color.ignoresSafeArea())
    }
}
