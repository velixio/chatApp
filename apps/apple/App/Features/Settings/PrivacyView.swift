import AppCore
import SwiftUI

struct PrivacyView: View {
    @Bindable var model: AppModel
    @State private var findByEmailError: AccountError?

    private static func delayTitle(_ seconds: Int) -> LocalizedStringKey {
        switch seconds {
        case 0: "Immediately"
        case 300: "5 minutes"
        case 3600: "1 hour"
        default: "1 minute"
        }
    }

    /// Only in a build that has a report address; the switch is off until the person turns it on.
    @ViewBuilder private var crashReportsSection: some View {
        if Reporter.isAvailable {
            Section {
                Toggle("Send crash reports", isOn: $model.settings.sendCrashReports)
                    .accessibilityLabel("Send crash reports")
                    .accessibilityIdentifier("privacy.crashreports")
            } footer: {
                Text("Sends technical details about crashes and errors to the developers. Never your messages, contacts or keys.")
            }
        }
    }

    var body: some View {
        let _ = model.revision
        Form {
            Section("Hide my IP address in calls") {
                ForEach(IPHiding.allCases, id: \.self) { option in
                    Button { model.settings.ipHiding = option } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                if let subtitle = option.subtitle {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if model.settings.ipHiding == option {
                                Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.settings.ipHiding == option ? .isSelected : [])
                    .accessibilityIdentifier("privacy.ip.\(option)")
                }
            }

            Section {
                Toggle("Show video before answering", isOn: $model.settings.showVideoBeforeAnswering)
                    .accessibilityLabel("Show video before answering")
                    .accessibilityIdentifier("privacy.videobeforeanswer")
            } footer: {
                Text("When a contact video calls you, see them while it rings. They can tell you're online, and may see your IP address unless you hide it. Turning this off also stops your video showing before others answer.")
            }

            Section("Who can find me") {
                Toggle("By email", isOn: Binding(
                    get: { model.settings.findByEmail },
                    set: { on in Task { findByEmailError = await model.setFindByEmail(on) } }))
                    .accessibilityIdentifier("privacy.findemail")
            }

            Section {
                let available = model.lock.availability == .ready
                Toggle(isOn: Binding(
                    get: { model.lock.appLockOn },
                    set: { on in Task { _ = await model.setAppLock(on) } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("App lock")
                        if !(available || model.lock.appLockOn) {
                            #if os(iOS)
                            Text("Set a passcode in Settings first.").font(.caption).foregroundStyle(.secondary)
                            #else
                            Text("Set a password in System Settings first.").font(.caption).foregroundStyle(.secondary)
                            #endif
                        }
                    }
                }
                .disabled(!available && !model.lock.appLockOn)
                .accessibilityIdentifier("privacy.applock")
                if model.lock.appLockOn {
                    Picker("Lock after", selection: Binding(
                        get: { model.lock.lockAfterSeconds },
                        set: { model.setLockAfter($0) })) {
                        ForEach(AppLockPolicy.delays, id: \.self) { seconds in
                            Text(Self.delayTitle(seconds)).tag(seconds)
                        }
                    }
                    .accessibilityIdentifier("privacy.lockafter")
                }
            }

            Section("Messages") {
                Toggle("Read receipts", isOn: $model.settings.readReceipts)
                NavigationLink {
                    BlockedListView(model: model)
                } label: {
                    LabeledContent("Blocked", value: "\(model.chatStore.blockedIDs.count)")
                }
            }

            Section {
                Toggle("Typing indicator", isOn: $model.settings.typingIndicator)
                    .accessibilityIdentifier("privacy.typing")
                Toggle("Online and last seen", isOn: $model.settings.onlineAndLastSeen)
                    .accessibilityIdentifier("privacy.presence")
            } footer: {
                Text("If you hide yours, you can't see others'.")
            }

            Section {
                Toggle("Link previews", isOn: $model.settings.linkPreviews)
                    .accessibilityIdentifier("privacy.linkpreviews")
            } footer: {
                Text("Websites you preview see your IP address.")
            }

            crashReportsSection
        }
        .formStyle(.grouped)
        .navigationTitle("Privacy")
        .task { await model.loadFindByEmail() }
        .alert("Couldn't save", isPresented: Binding(
            get: { findByEmailError != nil }, set: { if !$0 { findByEmailError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(findByEmailError?.message ?? "")
        }
    }
}

private struct BlockedListView: View {
    let model: AppModel

    /// Name, then username, then the ID (a person never seen before has only the ID).
    private func label(for id: String) -> String {
        if let contact = model.contact(id: id) {
            if !contact.displayName.isEmpty { return contact.displayName }
            if !contact.username.isEmpty { return "@\(contact.username)" }
        }
        return id
    }

    var body: some View {
        let _ = model.revision   // the store is not observable: re-read after every change
        List(Array(model.chatStore.blockedIDs).sorted(), id: \.self) { id in
            HStack {
                Text(label(for: id))
                Spacer()
                Button("Unblock") { model.unblock(contactID: id) }
                    .formRowButton()
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Unblock \(label(for: id))"))
                    .accessibilityIdentifier("blocked.unblock.\(id)")
            }
        }
        .overlay {
            if model.chatStore.blockedIDs.isEmpty {
                ContentUnavailableView("No one blocked", systemImage: "hand.raised")
            }
        }
        .navigationTitle("Blocked")
    }
}
