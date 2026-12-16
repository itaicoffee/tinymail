import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var store = MailStore.shared
    @State private var clientSecret = Prefs.shared.clientSecret
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    /// Fixed when the window opens, so the section doesn't jump while you paste credentials.
    @State private var clientFirst = Prefs.shared.clientID.isEmpty || Prefs.shared.clientSecret.isEmpty

    private var hasClient: Bool { !prefs.clientID.isEmpty && !clientSecret.isEmpty }

    var body: some View {
        Form {
            if clientFirst { clientSection }
            Section {
                ForEach(prefs.accounts) { a in accountRow(a) }
                if prefs.accounts.isEmpty {
                    Text("No accounts yet.").foregroundStyle(.secondary)
                }
                HStack {
                    if store.signingIn {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in in your browser…").foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { store.cancelSignIn() }
                    } else {
                        Button {
                            Task { await store.addAccount() }
                        } label: { Label("Add Gmail account…", systemImage: "plus") }
                        .disabled(!hasClient)
                        if !hasClient {
                            Text("Set up the Google OAuth client first.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let err = store.signInError {
                    Text(err).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            } header: { Text("Accounts") }

            Section {
                Stepper(value: $prefs.count, in: 1...30) {
                    LabeledContent("Emails to show", value: "\(prefs.count)")
                }
                Picker("Layout", selection: $prefs.layout) {
                    ForEach(LayoutMode.allCases) { Text($0.label).tag($0) }
                }
                Text(prefs.layout == .combined
                     ? "Shows the newest \(prefs.count) emails from all accounts merged."
                     : "Shows the newest \(prefs.count) emails for each account.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Unread only", isOn: $prefs.unreadOnly)
                Toggle("Show preview line", isOn: $prefs.showSnippets)
                Toggle("Show full email when hovering", isOn: $prefs.previewOnHover)
                    .onChange(of: prefs.previewOnHover) { _, on in if !on { PreviewController.shared.hide() } }
                if prefs.previewOnHover {
                    Toggle("Load remote images in preview", isOn: $prefs.previewRemoteImages)
                    Text("Off by default: remote images often include tracking pixels, so loading them on hover tells senders you opened the email.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Check every", selection: $prefs.refreshSeconds) {
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("2 minutes").tag(120)
                    Text("5 minutes").tag(300)
                }
            } header: { Text("Display") }

            Section {
                Picker("Position", selection: $prefs.placement) {
                    ForEach(WindowPlacement.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show widget", isOn: $prefs.widgetVisible)
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLaunchAtLogin(on) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                Text("Drag the widget by its header; resize it from the bottom-right corner.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Window") }

            if !clientFirst { clientSection }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .frame(minHeight: 640)
    }

    private var clientSection: some View {
        Section {
            TextField("Client ID", text: $prefs.clientID, prompt: Text("1234-abc.apps.googleusercontent.com"))
            SecureField("Client secret", text: $clientSecret, prompt: Text("GOCSPX-…"))
                .onChange(of: clientSecret) { _, v in prefs.clientSecret = v.trimmingCharacters(in: .whitespacesAndNewlines) }
            HStack {
                Button("Import client JSON…", action: importClientJSON)
                Spacer()
                Link("Google Cloud Console ↗", destination: URL(string: "https://console.cloud.google.com/apis/credentials")!)
            }
            Text("Create an OAuth client of type **Desktop app** with the Gmail API enabled. See the README for the step-by-step.")
                .font(.caption).foregroundStyle(.secondary)
        } header: { Text("Google OAuth client") }
    }

    private func accountRow(_ a: Account) -> some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(0..<Palette.colors.count, id: \.self) { i in
                    Button { store.setColor(i, for: a) } label: {
                        Label("Color \(i + 1)", systemImage: i == a.colorIndex ? "checkmark.circle.fill" : "circle.fill")
                    }
                }
            } label: {
                Circle().fill(a.color).frame(width: 12, height: 12)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Change color")

            VStack(alignment: .leading, spacing: 2) {
                Text(a.email)
                statusText(store.status[a.email])
            }
            Spacer()
            Button(role: .destructive) { store.removeAccount(a) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help("Remove account and revoke access")
        }
    }

    @ViewBuilder private func statusText(_ s: AccountStatus?) -> some View {
        switch s {
        case .ok: Text("Connected").font(.caption).foregroundStyle(.green)
        case .loading: Text("Loading…").font(.caption).foregroundStyle(.secondary)
        case .needsReauth: Text("Sign-in expired. Add the account again.").font(.caption).foregroundStyle(.orange)
        case .error(let m): Text(m).font(.caption).foregroundStyle(.red).lineLimit(2)
        case nil: EmptyView()
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = error.localizedDescription
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func importClientJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = (obj["installed"] ?? obj["web"]) as? [String: Any],
              let id = inner["client_id"] as? String,
              let secret = inner["client_secret"] as? String
        else {
            store.signInError = "Couldn't read a client_id/client_secret from that file."
            return
        }
        prefs.clientID = id
        clientSecret = secret
    }
}
