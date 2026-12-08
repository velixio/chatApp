import CallMedia
import CallCore
import AppCore
import SwiftUI
import UserNotifications

#if os(macOS)
import AppKit

/// Sidebar (search, list, section bar with Chats, Calls, Contacts, Settings and the profile photo) · conversation.
struct MacRootView: View {
    @Bindable var model: AppModel
    @State private var section: MainSection = .chats
    @State private var selectedChatID: String?
    @State private var detailPath: [ChatRoute] = []
    @State private var missedOnly = false
    @State private var showingNewChat = false
    @State private var showingNewCall = false
    @State private var showingNewGroup = false
    /// The chat a Delete Chat command asked about, while the confirmation is up.
    @State private var chatToDelete: String?
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var linkFromNewChat: URL?
    @State private var showingAddContact = false
    @State private var linkFromAddContact: URL?
    /// The person asked for the search field (⌘F), so the launch-time release below must not take it away.
    @State private var searchRequested = false
    @FocusState private var searchFocused: Bool
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    // The body is built in four steps (`shell`, `requests`, `lifecycle`, then the sheets here). As one chain of
    // modifiers the Swift compiler gave up: "unable to type-check this expression in reasonable time".
    var body: some View {
        lifecycle
        .sheet(isPresented: $showingNewCall) { NewCallView(model: model) }
        .sheet(isPresented: $showingNewGroup) {
            NewGroupView(model: model) { chatID in
                showingNewGroup = false
                section = .chats
                open(.chat(id: model.openChat(with: chatID)))
            }
        }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { chatToDelete != nil }, set: { if !$0 { chatToDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete chat", role: .destructive) {
                if let id = chatToDelete, id == selectedChatID {
                    model.deleteChat(chatID: id)
                    model.closeChatRequests += 1
                }
                chatToDelete = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removed from this device only.")
        }
        .sheet(isPresented: $showingAddContact, onDismiss: {
            if let url = linkFromAddContact { linkFromAddContact = nil; model.handle(url: url) }
        }) {
            AddContactView(model: model, onLink: { linkFromAddContact = $0 })
        }
        .sheet(isPresented: $showingNewChat, onDismiss: {
            if let url = linkFromNewChat { linkFromNewChat = nil; model.handle(url: url) }
        }) {
            NewChatView(model: model, onLink: { url in linkFromNewChat = url; showingNewChat = false }) { contactID in
                showingNewChat = false
                section = .chats
                open(.chat(id: model.openChat(with: contactID)))
            }
        }
    }

    /// The sidebar (search, list, section bar) and the conversation, in the system's split view. The sidebar collapses
    /// with the standard toolbar button.
    private var shell: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 240, ideal: 340, max: 420)
        } detail: {
            NavigationStack(path: $detailPath) {
                detailRoot
                    .navigationDestination(for: ChatRoute.self) { route in
                        ChatDestination(route: route, model: model) { detailPath.append($0) }
                    }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            // The chat toolbar is declared here, not in the per-chat ChatView (rebuilt by .id on selection): its items
            // keep their identity across chat switches, so an open inspector never re-lays out a torn-down toolbar.
            .toolbar { MacChatToolbar(model: model, chatID: section == .chats ? selectedChatID : nil) }
            // One inspector for the window, not one per chat: each chat view is rebuilt (.id) on selection, and an open
            // inspector torn down with it sent AppKit into a constraint-update loop that crashed the app.
            .inspector(isPresented: inspectorShown) {
                if let id = selectedChatID {
                    // Likely cause of the crash: the columns' minimums (sidebar 280 + chat 480 + inspector 280 = 1040)
                    // exceeded the 900 window minimum (and a small CI screen), so with the inspector open AppKit could
                    // not satisfy the layout and each chat switch re-ran constraint updates until it threw. Minimums
                    // are now 240 + 380 + 260 = 880. The info page gets its own stack so its title and links stay
                    // out of the window toolbar.
                    NavigationStack { ChatInfoView(chatID: id, model: model) }
                        .id(id)
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 320)
                }
            }
        }
        .navigationTitle("")
    }

    /// The info inspector shows for the selected chat in the Chats section; it stays open across chat switches.
    private var inspectorShown: Binding<Bool> {
        Binding(get: { model.chatInspectorOpen && section == .chats && selectedChatID != nil },
                set: { model.chatInspectorOpen = $0 })
    }

    /// The shell, acting on the model's requests (menu commands, opened chats, the key window's chat).
    private var requests: some View {
        shell
        .onChange(of: model.openChatID) { _, id in
            guard let id else { return }
            open(.chat(id: id))
            model.openChatID = nil
        }
        // Menu commands (MainCommands): the model counts up, this view acts. The lock cover removes this view, so
        // nothing here runs while locked, and the model checks the rule again before it counts.
        .onChange(of: selectedChatID) { _, id in model.onScreenChatID = id }
        // The chat commands act on the key window's chat: this window sets it when it becomes key and clears it when it
        // stops (another window, or Settings, takes over), so the items are off whenever no chat window is key.
        .onChange(of: controlActiveState) { old, new in
            if new == .key {
                model.onScreenChatID = selectedChatID
            } else if old == .key, model.onScreenChatID == selectedChatID {
                model.onScreenChatID = nil
            }
        }
        .onChange(of: section) { _, now in if now != .chats { detailPath = [] } }
        .onChange(of: model.requestedSection) { _, requested in
            guard let requested else { return }
            section = requested
            model.requestedSection = nil
        }
        .onChange(of: model.newChatRequests) { _, _ in showingNewChat = true }
        .onChange(of: model.newGroupRequests) { _, _ in
            if controlActiveState == .key { showingNewGroup = true }
        }
        .onChange(of: model.deleteChatRequest) { _, request in
            guard let request, request.isFor(selectedChatID: selectedChatID, isKeyWindow: controlActiveState == .key) else { return }
            chatToDelete = request.chatID
        }
        .onChange(of: model.markUnreadRequest) { _, request in
            guard let request, request.isFor(selectedChatID: selectedChatID, isKeyWindow: controlActiveState == .key) else { return }
            model.markUnread(chatID: request.chatID)
        }
        .onChange(of: model.listSearchRequests) { _, _ in
            searchRequested = true
            section = .chats
            searchFocused = true
        }
        .onChange(of: model.chatInfoRequests) { _, _ in
            guard selectedChatID != nil else { return }
            model.chatInspectorOpen = true
        }
        .onChange(of: model.closeChatRequests) { _, _ in
            selectedChatID = nil
            detailPath = []
        }
    }

    /// The requests layer, plus what runs when the window appears and goes, and the incoming-call banner.
    private var lifecycle: some View {
        requests
        .onDisappear { model.onScreenChatID = nil }
        .task {
            // AppKit gives the first text field the keyboard at launch; the Search field should not have it until asked.
            try? await Task.sleep(for: .milliseconds(350))
            if !searchRequested, let window = NSApp.keyWindow, window.firstResponder is NSText {
                searchFocused = false
                window.makeFirstResponder(nil)
            }
        }
        .task {
            // The update check: once shortly after launch, then when a day has passed (it skips itself otherwise).
            try? await Task.sleep(for: .seconds(15))
            while !Task.isCancelled {
                await model.updater.checkIfDue()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        .onAppear {
            model.onScreenChatID = selectedChatID
            // A chat held while the app was locked is opened once, after unlock (the view did not exist before).
            guard let id = model.openChatID else { return }
            open(.chat(id: id))
            model.openChatID = nil
        }
        .overlay(alignment: .topTrailing) {
            if let caller = model.incomingCaller {
                IncomingCallBanner(name: caller.displayName, colorKey: caller.id,
                                   previewSession: CallVideo.shared.session,
                                   previewVideoOn: model.incomingPreview && CallVideo.shared.remoteVideoOn,
                                   accept: { model.macRinger?.answerFromBanner() },
                                   decline: { model.macRinger?.declineFromBanner() })
                    // Early video: the caller's picture may be shown only while this card is up.
                    .onAppear { model.setPreviewSurface(visible: true) }
                    .onDisappear { model.setPreviewSurface(visible: false) }
                    // Below the window's top bar, so the card never covers the chat header or its buttons.
                    .padding(.top, 64)
                    .padding(.trailing, 20)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.default, value: model.incomingCaller)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            content
            UpdateBanner(updater: model.updater)
        }
        .modifier(SidebarSearch(enabled: section == .chats, text: $model.chatListQuery, focused: $searchFocused))
        .toolbar { ToolbarItem(placement: .primaryAction) { headerButton } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MacSectionBar(model: model, section: $section)
        }
    }

    /// The button in the sidebar toolbar: new chat, new call or new contact, by section.
    private var headerButton: some View {
        let spec = headerSpec
        return Button(action: spec.action) {
            Label(spec.label, systemImage: spec.symbol)
        }
        .help(spec.label)
        .accessibilityLabel(spec.label)
        .accessibilityIdentifier(spec.id)
    }

    private var headerSpec: (symbol: String, label: LocalizedStringKey, id: String, action: () -> Void) {
        switch section {
        case .chats: ("square.and.pencil", "New chat", "mac.newchat", { showingNewChat = true })
        case .calls: ("phone.badge.plus", "New call", "mac.newcall", { showingNewCall = true })
        case .contacts: ("person.badge.plus", "New contact", "mac.newcontact", { showingAddContact = true })
        }
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .calls:
            CallHistoryContent(model: model, missedOnly: $missedOnly, newCall: { showingNewCall = true })
        case .contacts:
            ContactsContent(model: model, openChat: { contactID in
                section = .chats
                open(.chat(id: model.openChat(with: contactID)))
            }, openChatByID: { chatID in
                section = .chats
                open(.chat(id: chatID))
            })
        case .chats:
            ChatListContent(model: model, selectedChatID: selectedChatID, newChat: { showingNewChat = true }, open: open)
        }
    }

    @ViewBuilder private var detailRoot: some View {
        switch section {
        case .chats:
            if let id = selectedChatID {
                ChatView(chatID: id, model: model) { detailPath.append($0) }
                    .id(id)
            } else {
                MacEmptyDetail(symbol: "bubble.left.and.bubble.right", title: "Select a chat",
                               button: "Start a chat", buttonID: "mac.detail.new", id: "mac.detail.empty") { showingNewChat = true }
            }
        case .calls:
            MacEmptyDetail(symbol: "phone", title: "Calls",
                           button: "New call", buttonID: "mac.detail.newcall", id: "mac.detail.calls") { showingNewCall = true }
        case .contacts:
            MacEmptyDetail(symbol: "person.2", title: "Contacts",
                           button: "New contact", buttonID: "mac.detail.newcontact", id: "mac.detail.contacts") { showingAddContact = true }
        }
    }

    private func open(_ route: ChatRoute) {
        switch route {
        case .chat(let id):
            selectedChatID = id
            detailPath = []
        case .info, .archive:
            detailPath = [route]
        }
    }
}

/// The centred empty state of the conversation area: a symbol, a title and one button.
private struct MacEmptyDetail: View {
    let symbol: String
    let title: LocalizedStringKey
    let button: LocalizedStringKey
    let buttonID: String
    let id: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 56))
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.weight(.semibold))
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, 4)
                .accessibilityIdentifier(buttonID)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColor.chatWallpaper)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }
}

/// Search in the sidebar (Chats only). Cmd-F focuses it where the system allows (macOS 15 and later).
private struct SidebarSearch: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            if #available(macOS 15.0, *) {
                content.searchable(text: $text, placement: .sidebar, prompt: Text("Search")).searchFocused(focused)
            } else {
                content.searchable(text: $text, placement: .sidebar, prompt: Text("Search"))
            }
        } else {
            content
        }
    }
}

/// The bottom of the sidebar: Chats, Calls, Contacts (selected one filled), then Settings and the profile photo.
private struct MacSectionBar: View {
    let model: AppModel
    @Binding var section: MainSection
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            sectionButton(.chats, symbol: "bubble.left.and.bubble.right", label: "Chats", id: "mac.sidebar.chats",
                          unread: model.chats(in: .all).filter { !$0.muted }.reduce(0) { $0 + $1.unreadCount })
            sectionButton(.calls, symbol: "phone", label: "Calls", id: "mac.sidebar.calls")
            sectionButton(.contacts, symbol: "person.2", label: "Contacts", id: "mac.sidebar.contacts")
            Spacer(minLength: 0)
            #if DEBUG
            // Test hook: an invisible strip that rings the sample incoming call.
            Button { model.simulateIncomingCall() } label: { Color.clear.frame(width: 10, height: 32).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel("Simulate incoming call")
                .accessibilityIdentifier("mac.simulateIncoming")
            #endif
            SettingsLink {
                barIcon("gearshape", selected: false)
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("mac.rail.settings")
            SettingsLink {
                Avatar(name: model.myStoredName.isEmpty ? AppBrand.name : model.myStoredName,
                       colorKey: model.chatStore.me.id, size: 28)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Your profile")
            .accessibilityLabel("Your profile")
            .accessibilityIdentifier("mac.rail.profile")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func sectionButton(_ target: MainSection, symbol: String, label: LocalizedStringKey, id: String, unread: Int = 0) -> some View {
        Button { section = target } label: {
            barIcon(symbol, selected: section == target)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(section == target ? .isSelected : [])
        // The badge sits outside the button so it is its own accessibility element: inside the button its identifier
        // is merged away (and hidden elements are invisible to UI tests). VoiceOver reads it as "N unread".
        .overlay(alignment: .topTrailing) {
            if unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(colorScheme == .dark ? Color(hex: 0x06231A) : Color.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(Capsule().fill(AppColor.accent))
                    .fixedSize()
                    .offset(x: 6, y: -4)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("\(unread) unread"))
                    .accessibilityIdentifier("mac.rail.chats.badge")
            }
        }
    }

    private func barIcon(_ symbol: String, selected: Bool) -> some View {
        Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(selected ? AppColor.onAccentContainer : AppColor.textSecondary)
            .frame(width: 40, height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? AppColor.accentContainer : Color.clear))
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Incoming call on the Mac (no CallKit on macOS): in-app banner plus a notification.
private struct IncomingCallBanner: View {
    let name: String
    let colorKey: String?
    /// Early video: the call's media session, and whether the caller's picture is arriving. Without a picture the card
    /// is the small one it always was.
    var previewSession: WebRTCMediaSession?
    var previewVideoOn = false
    let accept: () -> Void
    let decline: () -> Void

    var body: some View {
        let card = RoundedRectangle(cornerRadius: 24)
        VStack(spacing: 16) {
            if previewVideoOn { Spacer(minLength: 0) } else { Avatar(name: name, colorKey: colorKey, size: 72) }
            VStack(spacing: 2) {
                Text(name).font(.title3.weight(.semibold)).lineLimit(1)
                Text("Incoming call").font(.subheadline)
                    .foregroundStyle(previewVideoOn ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            HStack(spacing: 40) {
                IncomingCallButton(title: "Decline", symbol: "phone.down.fill", tint: .red,
                                   identifier: "mac.incoming.decline", action: decline)
                IncomingCallButton(title: "Accept", symbol: "phone.fill", tint: .green,
                                   identifier: "mac.incoming.accept", action: accept)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .foregroundStyle(previewVideoOn ? Color.white : Color.primary)
        .frame(width: previewVideoOn ? 340 : 264, height: previewVideoOn ? 440 : nil)
        .background {
            if previewVideoOn {
                IncomingPreviewBackdrop(session: previewSession).clipShape(card)
            }
        }
        .glassBackground(in: card)
        .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
    }
}

/// A round answer or decline button with its name underneath.
private struct IncomingCallButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let tint: Color
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(tint, in: Circle())
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(identifier)
    }
}

extension AppModel {
    /// Sample build: a contact calls; strangers don't ring (they become a missed call in their request).
    func simulateIncomingCall() {
        guard let caller = contacts.first else { return }
        guard chatStore.incomingCall(from: caller, video: false) == .ring else { return }
        macRinger?.ring(callID: "sample-\(UUID().uuidString)", caller: caller, video: false)
    }
}

extension AppModel: MacRingHandling {
    func macRingSetCaller(_ caller: Contact?) { incomingCaller = caller }

    /// Signed in: the live engine owns the call. Sample data: the simulated engine plays it.
    func macRingAnswer(callID: String, caller: Contact?, video: Bool) {
        if let liveCalls { liveCalls.ringAnswer(callID: callID, video: video); return }
        guard let caller, let sampleCalls else { return }   // a live account never plays a simulated call
        sampleCalls.simulateIncoming(from: caller, video: video)
        sampleCalls.answer(video: video)
    }

    func macRingDecline(callID: String) {
        if let liveCalls { liveCalls.ringDecline(callID: callID) } else { sampleCalls?.decline() }
    }

    func macRingStatus(callID: String) async -> CallStatus? { await liveCalls?.ringStatus(callID: callID) }

    func macRingFinished(callID: String, kind: CallKitEndKind) { liveCalls?.ringFinished(callID: callID, kind: kind) }
}
#endif

/// The chat window toolbar (Mac): header, calls, search and the info toggle. One stable set of items, driven by the
/// selected chat, so switching chats updates their contents instead of rebuilding them.
private struct MacChatToolbar: ToolbarContent {
    let model: AppModel
    let chatID: String?

    private var chat: Chat? { chatID.flatMap { model.chat(id: $0) } }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            if let chatID {
                let contact = chat.flatMap { model.contact(id: $0.contactID) }
                ChatHeaderView(name: chat.map { model.chatName($0) } ?? "",
                               colorKey: contact?.id ?? (ChatID.isGroup(chatID) ? chatID : nil),
                               status: subtitle(chatID)) { model.chatInspectorOpen = true }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let chatID, chat?.isRequest == false {
                if let contactID = chat?.contactID {
                    Button { model.startCall(contactID: contactID, video: true) } label: { Image(systemName: "video") }
                        .accessibilityLabel("Video call")
                        .accessibilityIdentifier("chat.call.video")
                    Button { model.startCall(contactID: contactID, video: false) } label: { Image(systemName: "phone") }
                        .accessibilityLabel("Audio call")
                        .accessibilityIdentifier("chat.call.audio")
                }
                Button { model.chatSearchRequest = chatID } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Search")
                    .accessibilityIdentifier("chat.search")
                Button { model.chatInspectorOpen.toggle() } label: { Image(systemName: "sidebar.trailing") }
                    .accessibilityLabel("Info")
                    .accessibilityIdentifier("chat.menu.info")
            }
        }
    }

    /// Typing, online or last seen; a group shows its member count when nobody is typing.
    private func subtitle(_ chatID: String) -> String? {
        if let status = model.headerStatus(chatID: chatID) { return status }
        guard ChatID.isGroup(chatID), let info = model.groupInfo(chatID: chatID) else { return nil }
        return String(localized: "\(info.members.count) members")
    }
}
