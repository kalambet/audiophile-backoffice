import SwiftUI
#if SWIFT_PACKAGE
import MusicImportCore
#endif

struct ImportView: View {
    private enum Section: String, CaseIterable, Identifiable {
        case sync = "Sync"
        case accounts = "Accounts"

        var id: String { rawValue }
        var image: String {
            switch self {
            case .sync: "arrow.left.arrow.right"
            case .accounts: "person.crop.circle"
            }
        }
    }

    @Bindable var model: ImportModel
    @State private var section: Section? = .sync
    @State private var qobuzSetup = false

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $section) { item in
                Label(item.rawValue, systemImage: item.image).tag(item)
            }
            .navigationTitle("Music Import")
        } detail: {
            VStack(spacing: 0) {
                switch section ?? .sync {
                case .sync:
                    FavoritesSyncView(model: model, showAccounts: { section = .accounts })
                case .accounts:
                    accountPage
                }
                if let message = model.error ?? (model.connectingQobuz ? nil : model.notice) {
                    Divider()
                    Text(message)
                        .foregroundStyle(model.error == nil ? Color.secondary : .orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                }
            }
        }
        .onOpenURL { url in
            if model.handleQobuzReturn(url) { section = .accounts }
        }
        .sheet(isPresented: $qobuzSetup) { QobuzSetupView(model: model) }
    }

    private var accountPage: some View {
        Form {
            SwiftUI.Section("Connections") {
                HStack {
                    LabeledContent("Apple Music", value: accountStatus(model.appleScope))
                    Button(model.appleScope == nil ? "Connect…" : "Reconnect…") { model.connectApple() }
                        .disabled(model.busy)
                }
                HStack {
                    LabeledContent("Qobuz", value: accountStatus(model.qobuzScope))
                    Button(model.qobuzScope == nil ? "Connect…" : "Reconnect…") { qobuzSetup = true }
                        .disabled(model.busy)
                }
                if model.connectingQobuz {
                    ProgressView(model.notice ?? "Connecting to Qobuz…").controlSize(.small)
                    Button("Cancel Qobuz Sign-In") { model.cancelRead() }
                }
                if model.qobuzScope != nil {
                    Button("Forget Qobuz Session", role: .destructive) { model.disconnectQobuz() }
                        .disabled(model.busy)
                }
            }
            SwiftUI.Section("Mac mini") {
                Toggle("Launch at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                Text(model.loginStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Accounts")
    }

    private func accountStatus(_ scope: AccountScope?) -> String {
        guard let scope else { return "Disconnected" }
        return "Connected (\(scope.storefront.uppercased()))"
    }
}

private struct QobuzSetupView: View {
    @Environment(\.dismiss) private var dismiss
    var model: ImportModel
    @State private var appID = ""
    @State private var country = Locale.current.region?.identifier ?? ""
    @State private var secret = ""
    @State private var token = ""
    @State private var experimental = true
    @State private var advanced = false

    var body: some View {
        Form {
            TextField("Qobuz account country", text: $country)
            DisclosureGroup("Advanced setup", isExpanded: $advanced) {
                Picker("Connection", selection: $experimental) {
                    Text("Official").tag(false)
                    Text("Experimental web session").tag(true)
                }
                TextField("Application ID", text: $appID)
                SecureField("User session token", text: $token)
                if token.isEmpty {
                    SecureField("Browser authorization key", text: $secret)
                }
                Link("Open Qobuz", destination: QobuzSignIn.accountPage)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Continue") {
                    if advanced {
                        model.connectQobuz(
                            appID: appID, country: country, secret: secret, token: token, experimental: experimental
                        )
                    } else {
                        model.connectQobuzInBrowser(country: country)
                    }
                    secret = ""
                    token = ""
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(country.utf8.count != 2 || !country.allSatisfy { $0.isASCII && $0.isLetter }
                          || (advanced && (appID.isEmpty || (secret.isEmpty && token.isEmpty))))
            }
        }
        .formStyle(.grouped)
        .frame(width: 470)
        .padding()
    }
}
