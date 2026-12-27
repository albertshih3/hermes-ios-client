import SwiftUI

struct ConnectSheet: View {
    let model: AppModel

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedField: Field?
    @State private var address: String
    @State private var username = ""
    @State private var password = ""
    @State private var showCloudflare: Bool
    @State private var clientID: String
    @State private var clientSecret = ""

    private enum Field: Hashable {
        case address
        case username
        case password
        case clientID
        case clientSecret
    }

    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var canSubmit: Bool {
        !model.isSigningIn
            && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.isEmpty
            && !password.isEmpty
    }

    init(model: AppModel, initialAddress: String, initialCloudflare: CloudflareAccess?) {
        self.model = model
        _address = State(initialValue: initialAddress)
        _showCloudflare = State(initialValue: initialCloudflare != nil)
        _clientID = State(initialValue: initialCloudflare?.clientID ?? "")
        _clientSecret = State(initialValue: initialCloudflare?.clientSecret ?? "")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Connect to Hermes")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.primaryText.color)
                    .accessibilityAddTraits(.isHeader)

                Text("Loads recent history of the main chat. Sending stays off.")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)

                fieldLabel("Server address")
                fieldBox {
                    TextField("Server address", text: $address)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .address)
                        .onSubmit { focusedField = .username }
                }
                .disabled(model.isSigningIn)

                fieldLabel("Username")
                fieldBox {
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .username)
                        .onSubmit { focusedField = .password }
                }
                .disabled(model.isSigningIn)

                fieldLabel("Password")
                fieldBox {
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($focusedField, equals: .password)
                        .onSubmit { submit() }
                }
                .disabled(model.isSigningIn)

                DisclosureGroup("Cloudflare Access", isExpanded: $showCloudflare) {
                    VStack(alignment: .leading, spacing: 12) {
                        fieldLabel("Client ID")
                        fieldBox {
                            TextField("Client ID", text: $clientID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.next)
                                .focused($focusedField, equals: .clientID)
                                .onSubmit { focusedField = .clientSecret }
                        }
                        .disabled(model.isSigningIn)

                        fieldLabel("Client Secret")
                        fieldBox {
                            SecureField("Client Secret", text: $clientSecret)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.go)
                                .focused($focusedField, equals: .clientSecret)
                                .onSubmit { submit() }
                        }
                        .disabled(model.isSigningIn)
                    }
                    .padding(.top, 8)
                }
                .tint(theme.accent(for: .plum).color)
                .foregroundStyle(theme.primaryText.color)
                .disabled(model.isSigningIn)

                if let failure = model.signInFailure {
                    Text(failure.message)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.warning.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(failure.message)
                }

                if model.isSigningIn {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Signing in…")
                            .font(.subheadline)
                            .foregroundStyle(theme.secondaryText.color)
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        model.closeConnectSheet()
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.primaryText.color)
                            .frame(maxWidth: .infinity, minHeight: ChatLayoutMetrics.hitTarget)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(theme.background.color)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        submit()
                    } label: {
                        Text("Connect")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.onAccent.color)
                            .frame(maxWidth: .infinity, minHeight: ChatLayoutMetrics.hitTarget)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(theme.accent(for: .plum).color)
                            )
                    }
                    .buttonStyle(.plain)
                    .opacity(canSubmit ? 1 : 0.5)
                    .disabled(!canSubmit)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.background.color.ignoresSafeArea())
        .onChange(of: model.signInFailure) { _, failure in
            guard let failure else { return }
            AccessibilityNotification.Announcement(failure.message).post()
        }
        .onDisappear {
            password = ""
            clientSecret = ""
            if model.isSigningIn {
                model.closeConnectSheet()
            }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(theme.secondaryText.color)
    }

    private func fieldBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: ChatLayoutMetrics.hitTarget, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(theme.surface.color)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(theme.hairline.color.opacity(0.85), lineWidth: 0.75)
            }
    }

    private func submit() {
        guard canSubmit else { return }
        let addressValue = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let usernameValue = username
        let passwordValue = password
        let cloudflareIDValue = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cloudflareSecretValue = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        password = ""
        focusedField = nil
        Task {
            await model.connect(
                address: addressValue,
                username: usernameValue,
                password: passwordValue,
                cloudflareID: cloudflareIDValue,
                cloudflareSecret: cloudflareSecretValue
            )
        }
    }
}
