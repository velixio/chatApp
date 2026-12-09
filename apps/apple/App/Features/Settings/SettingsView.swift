import AppCore
import Messaging
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Every page the Settings root can open. The same list drives the iPhone navigation stack and the Mac
/// list/detail arrangement.
enum SettingsPage: String, Hashable, CaseIterable, Identifiable {
    case profile, privacy, devices, server, folders, appearance, notifications, data, calls, help, licenses

    var id: String { rawValue }
}

/// The settings root: profile card, then grouped rows with coloured icons. On iPhone each row is a
/// `NavigationLink(value:)` (add `.navigationDestination(for: SettingsPage.self)` above it); on the Mac
/// the rows set `selection`, so the host shows `SettingsPageView` in its detail area.
struct SettingsRootList: View {
    @Bindable var model: AppModel
    @Binding var selection: SettingsPage?
    /// The icon tile grows with the text size, so a large size never squeezes or clips the icon.
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 28
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        #if os(iOS)
        List { rows }
        #else
        macSidebar
        #endif
    }

    #if os(macOS)
    /// Mac: cards on the raised surface; the chosen row sits on accentContainer with normal text colours.
    private var macSidebar: some View {
        ScrollView {
            VStack(spacing: 14) {
                macCard {
                    macRow(.profile, id: "settings.profile") {
                        HStack(spacing: 12) {
                            Avatar(name: model.me.displayName, colorKey: model.me.id, size: 52)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.me.displayName).font(.headline).lineLimit(1)
                                Text("@\(model.me.username)").font(.subheadline).foregroundStyle(AppColor.textSecondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                macCard {
                    macRow(.privacy, id: "settings.privacy") { row("Privacy", "lock.fill", .blue) }
                    macRow(.devices, id: "settings.devices") { row("Linked devices", "laptopcomputer.and.iphone", .green, value: "\(model.linkedDevices.count)") }
                    macRow(.server, id: "settings.server") {
                        row("Server", "server.rack", .indigo) {
                            Circle().fill(model.connectionStatus.dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
                        }
                    }
                }
                macCard {
                    macRow(.folders, id: "settings.folders") { row("Chat folders", "folder.fill", .orange) }
                    macRow(.appearance, id: "settings.appearance") { row("Appearance", "paintbrush.fill", .purple) }
                    macRow(.notifications, id: "settings.notifications") { row("Notifications", "bell.badge.fill", .red) }
                }
                macCard {
                    macRow(.data, id: "settings.data") { row("Storage and data", "internaldrive.fill", .teal) }
                    macRow(.calls, id: "settings.calls") { row("Calls & Audio", "waveform", .pink) }
                }
                macCard {
                    macRow(.help, id: "settings.help") { row("Help", "questionmark.circle.fill", .blue) }
                    macRow(.licenses, id: "settings.licenses") { row("Open-source licenses", "doc.text.fill", .gray) }
                }
            }
            .padding(12)
        }
    }

    private func macCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 2) { content() }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 12).fill(AppColor.surfaceRaised))
    }

    private func macRow<Content: View>(_ page: SettingsPage, id: String, @ViewBuilder _ label: () -> Content) -> some View {
        Button { selection = page } label: {
            label()
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(selection == page ? AppColor.accentContainer : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityAddTraits(selection == page ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
    #endif

    #if os(iOS)
    @ViewBuilder private var rows: some View {
        Section {
            link(.profile) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 14))
                layout {
                    Avatar(name: model.me.displayName, colorKey: model.me.id, size: min(60, tile * 2))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.me.displayName).font(.title3.weight(.semibold)).lineLimit(3)
                        Text("@\(model.me.username)").font(.subheadline).foregroundStyle(AppColor.textSecondary).lineLimit(2)
                    }
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
            .accessibilityIdentifier("settings.profile")
        }
        Section {
            link(.privacy) { row("Privacy", "lock.fill", .blue) }
                .accessibilityIdentifier("settings.privacy")
            link(.devices) { row("Linked devices", "laptopcomputer.and.iphone", .green, value: "\(model.linkedDevices.count)") }
                .accessibilityIdentifier("settings.devices")
            link(.server) {
                row("Server", "server.rack", .indigo) {
                    HStack(spacing: 6) {
                        Circle().fill(model.connectionStatus.dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(model.server.host).lineLimit(2)
                    }
                    .font(.subheadline).foregroundStyle(AppColor.textSecondary)
                }
            }
            .accessibilityIdentifier("settings.server")
        }
        Section {
            link(.folders) { row("Chat folders", "folder.fill", .orange) }
                .accessibilityIdentifier("settings.folders")
            link(.appearance) { row("Appearance", "paintbrush.fill", .purple) }
                .accessibilityIdentifier("settings.appearance")
            link(.notifications) { row("Notifications", "bell.badge.fill", .red) }
                .accessibilityIdentifier("settings.notifications")
        }
        Section {
            link(.data) { row("Storage and data", "internaldrive.fill", .teal, value: model.stripLabel) }
                .accessibilityIdentifier("settings.data")
            link(.calls) { row("Calls & Audio", "waveform", .pink) }
                .accessibilityIdentifier("settings.calls")
        }
        Section {
            link(.help) { row("Help", "questionmark.circle.fill", .blue) }
                .accessibilityIdentifier("settings.help")
            link(.licenses) { row("Open-source licenses", "doc.text.fill", .gray) }
                .accessibilityIdentifier("settings.licenses")
        }
    }

    @ViewBuilder private func link<Content: View>(_ page: SettingsPage, @ViewBuilder label: () -> Content) -> some View {
        NavigationLink(value: page) { label() }
    }
    #endif

    private func row(_ title: LocalizedStringKey, _ symbol: String, _ color: Color, value: String) -> some View {
        row(title, symbol, color) { Text(value).foregroundStyle(AppColor.textSecondary) }
    }

    private func row<Trailing: View>(_ title: LocalizedStringKey, _ symbol: String, _ color: Color,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            let tileView = Image(systemName: symbol)
                .font(.system(size: tile * 0.5))
                .foregroundStyle(.white)
                .frame(width: tile, height: tile)
                .background(RoundedRectangle(cornerRadius: tile / 4).fill(color))
                .accessibilityHidden(true)
            let titleView = Text(title).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            if stacked {
                // The tile above, the words below across the full width, so they wrap by word.
                VStack(alignment: .leading, spacing: 6) { tileView; titleView }
            } else {
                HStack(spacing: 12) { tileView; titleView }
            }
            if !stacked { Spacer(minLength: 8) }
            trailing()
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ title: LocalizedStringKey, _ symbol: String, _ color: Color) -> some View {
        row(title, symbol, color) { EmptyView() }
    }
}

/// The page a Settings row opens.
struct SettingsPageView: View {
    @Bindable var model: AppModel
    let page: SettingsPage

    var body: some View {
        switch page {
        case .profile: ProfileView(model: model)
        case .privacy: PrivacyView(model: model)
        case .devices: LinkedDevicesView(model: model)
        case .server: ServerInfoView(model: model)
        case .folders: ChatFoldersView(model: model)
        case .appearance: AppearanceView()
        case .notifications: NotificationSettingsForm()
        case .data: DataStorageView(model: model)
        case .calls: CallsAudioView(model: model)
        case .help: HelpView(model: model)
        case .licenses: LicensesView()
        }
    }
}

#if os(iOS)
/// The Settings tab.
struct SettingsView: View {
    @Bindable var model: AppModel

    @State private var path: [SettingsPage] = []

    var body: some View {
        NavigationStack(path: $path) {
            SettingsRootList(model: model, selection: .constant(nil))
                .navigationTitle("Settings")
                .navigationDestination(for: SettingsPage.self) { SettingsPageView(model: model, page: $0) }
                .task { await model.refreshDevices() }
        }
        .onAppear(perform: takePageRequest)
        .onChange(of: model.settingsPageRequest) { _, _ in takePageRequest() }
    }

    private func takePageRequest() {
        guard let page = model.settingsPageRequest else { return }
        model.settingsPageRequest = nil
        path = [page]
    }
}
#endif

#if os(macOS)
/// Settings window on the Mac (⌘,): the root list on the leading side, the chosen page beside it.
struct MacSettingsView: View {
    @Bindable var model: AppModel
    @State private var selection: SettingsPage? = .profile

    var body: some View {
        HStack(spacing: 0) {
            SettingsRootList(model: model, selection: $selection)
                .frame(width: 280)
            Divider()
            NavigationStack {
                SettingsPageView(model: model, page: selection ?? .profile)
            }
            .id(selection)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 840, height: 640)
        .task { await model.refreshDevices() }
    }
}
#endif

/// Name, username, and account deletion (App Store Guideline 5.1.1(v)).
struct ProfileView: View {
    @Bindable var model: AppModel
    @State private var confirmDelete = false
    @State private var deleteError: AccountError?
    @State private var confirmSignOut = false
    @State private var signOutError: SignOutDecision?
    @State private var editingName = false
    @State private var nameSaveError: AccountError?

    var body: some View {
        Form {
            ProfilePhotoSection(model: model)
            Section {
                Button { editingName = true } label: {
                    LabeledContent("Name") {
                        HStack(spacing: 6) {
                            Text(model.me.displayName)
                            Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                    }
                }
                .foregroundStyle(.primary)
                .formRowButton(accent: false)
                .disabled(model.accountAction != nil)
                .accessibilityHint("Edit name")
                .accessibilityIdentifier("profile.name")
                LabeledContent("Username", value: "@\(model.me.username)")
                MyQRCodeRow(model: model)
                if let nameSaveError {
                    Text(nameSaveError == .suspended ? (nameSaveError.message ?? "") : String(localized: "Couldn't save your name. Try again."))
                        .font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("profile.name.error")
                }
            }
            Section {
                Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
                    .formRowButton()
                    .foregroundStyle(AppColor.danger)
                    .disabled(model.isSigningOut || model.accountAction != nil)
                    .accessibilityIdentifier("profile.signout")
            }
            Section {
                Button("Delete account", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .formRowButton()
                    .foregroundStyle(AppColor.danger)
                    .disabled(model.accountAction != nil)
                    .accessibilityIdentifier("profile.delete")
            }
            AccountErrorText(error: deleteError)
        }
        .formStyle(.grouped)
        .navigationTitle("Account")
        .sheet(isPresented: $editingName) {
            EditNameView(
                // The cleaned form, so a stored name the rule refuses does not leave Save stuck off.
                current: DisplayNameRule.forDisplay(model.myStoredName, fallback: ""),
                onSave: { name in
                    editingName = false
                    nameSaveError = nil
                    Task { nameSaveError = await model.saveDisplayName(name) }
                },
                onCancel: { editingName = false })
        }
        // The editor closes when a save, a sign-out or a delete starts.
        .onChange(of: model.accountAction) { _, running in
            if !AccountActionGate.keepsEditorOpen(running: running) { editingName = false }
        }
        .confirmationDialog("Sign out?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                guard !model.isSigningOut else { return }
                Task {
                    let result = await model.signOut()
                    signOutError = result == .wipe ? nil : result
                }
            }
        } message: {
            Text("Messages on this device are removed.")
        }
        .alert(signOutError == .noConnection ? Text("No connection") : Text("Couldn't sign out"),
               isPresented: Binding(get: { signOutError != nil }, set: { if !$0 { signOutError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if signOutError == .noConnection {
                Text("Nothing was removed. Try again.")
            } else {
                Text("Server problem. Try again later.")
            }
        }
        .confirmationDialog("Delete your account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete account", role: .destructive) {
                Task { deleteError = await model.deleteAccount() }
            }
        } message: {
            Text("Your account and messages are deleted for good.")
        }
    }
}

struct ServerInfoView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Address", value: model.server.host)
                LabeledContent("Status") {
                    Label { Text(model.connectionStatus.title) } icon: {
                        Circle().fill(model.connectionStatus.dotColor).frame(width: 8, height: 8)
                    }
                    .accessibilityIdentifier("server.status")
                }
            } footer: {
                Text("Switching servers doesn't move contacts or chats.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Server")
    }
}

/// Opens the system settings page for this app's notifications (the app has no switches of its own).
@MainActor
func openNotificationSettings() {
    #if os(iOS)
    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    #else
    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
    #endif
}

/// Notifications: how they work and a button to the system page that holds the switches.
struct NotificationSettingsForm: View {
    /// "Show in notifications": per device, in the shared app-group defaults so the notification extension reads it.
    @AppStorage(NotificationPreview.defaultsKey, store: MessagingLocations.appGroupID.flatMap { UserDefaults(suiteName: $0) })
    private var preview = NotificationPreview.full.rawValue

    var body: some View {
        Form {
            Section {
                Picker("Show in notifications", selection: $preview) {
                    Text("Name and message").tag(NotificationPreview.full.rawValue)
                    Text("Name only").tag(NotificationPreview.nameOnly.rawValue)
                    Text("Nothing").tag(NotificationPreview.none.rawValue)
                }
                .accessibilityIdentifier("notifications.preview")
            } footer: {
                Text("This is what appears on the lock screen and in banners.")
            }
            Section {
                Button("Open notification settings", systemImage: "gearshape") { openNotificationSettings() }
                    .formRowButton()
                    .accessibilityIdentifier("notifications.open")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Notifications")
    }
}

extension ConnectionStatus {
    var title: LocalizedStringKey {
        switch self {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .offline: "No connection"
        case .suspended: "Account suspended"
        }
    }

    var dotColor: Color {
        switch self {
        case .connected: AppColor.accent
        case .suspended: AppColor.danger
        case .connecting, .offline: .gray
        }
    }
}

enum AppearanceChoice: String, CaseIterable {
    case system, light, dark

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct AppearanceView: View {
    @AppStorage("appearance") private var appearance = AppearanceChoice.system.rawValue

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppearanceChoice.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.inline)
        }
        .formStyle(.grouped)
        .navigationTitle("Appearance")
    }
}

struct HelpView: View {
    let model: AppModel

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            Section("Calls use too much data?") {
                Text("Set a limit in Storage and data, or tap Data in a call.")
            }
            Section("Can't hear the other person clearly?") {
                Text("Turn on Voice Isolation in Calls & Audio.")
            }
            Section("Lost your phone?") {
                Text("Sign in with passkey or email. Old messages need a backup.")
            }
            Section("About") {
                LabeledContent("Version", value: version)
                LabeledContent("Server", value: model.server.host)
                #if os(macOS) && !MAC_APP_STORE
                UpdateSettingsRows(updater: model.updater)
                #endif
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Help")
    }
}
