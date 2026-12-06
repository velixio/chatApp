import AppCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A request to scroll to a message and highlight it. The token makes repeat requests for one message distinct.
private struct JumpRequest: Equatable {
    let messageID: String
    /// False when the scroll only puts the chat back where it was (no flash).
    var flash = true
    let token = UUID()
}

private struct ForwardItem: Identifiable {
    let id = UUID()
    let text: String
}

/// The scroll place to return to when the search bar closes.
private struct SearchAnchor {
    /// The message at the bottom of the screen, or nil when the chat was at its end.
    let messageID: String?
    let newestID: String?
}

/// A conversation. Request chats show Accept / Block / Report instead of the composer.
struct ChatView: View {
    let chatID: String
    @Bindable var model: AppModel
    let open: (ChatRoute) -> Void
    @State private var draft = ""
    /// Mac: files dropped on the conversation, waiting for the composer to take them.
    @State private var dropped = DropBatch()
    /// Tells the person's typing from text the screen sets itself (a saved draft, an edit): only typing is signalled.
    @State private var editTracker = ComposerEditTracker()
    /// The draft set aside while the edit bar fills the composer.
    @State private var draftBeforeEdit = ""
    /// Set while the composer is emptied by a send: that change is not saved as a new draft.
    @State private var sentClear = false
    /// Messages whose download the person started; older loaded pages are re-read until each one finishes.
    @State private var downloading: Set<String> = []
    @State private var voice = VoicePlayer()
    @State private var preview = MediaPreview()
    /// The photo and video viewer over this chat's media; set when a local photo or video is tapped.
    @State private var viewer: ViewerRequest?
    @Environment(\.scenePhase) private var scenePhase
    @State private var history = ChatHistory()
    /// The store's newest messages as of the last sync, so ones that slide out of that window are kept.
    @State private var lastNewest: [Message] = []
    /// Set when this screen reacts to, edits or deletes a message, which may be older than the newest window.
    @State private var needsOlderRefresh = false
    /// The message rows on screen. A plain object, so rows coming and going on a scroll redraw nothing.
    @State private var onScreen = RowWatch()
    /// The identity of the message list. A new number builds the list again, and a new list starts at the end.
    @State private var listGeneration = 0
    /// The list is rebuilt at most once per chat open, so a slow layout can never make the rebuild repeat.
    @State private var rebuiltOnce = false
    /// The list identity that got its start position (iOS 17 / macOS 14 only).
    @State private var startedGeneration = -1
    /// How many times the scroll-to-newest button ran (shown to UI tests in debug builds only).
    @State private var scrollTaps = 0
    /// The floating date. A plain observable object that only its own overlay reads, so scrolling redraws nothing here.
    @State private var datePill = DatePillState()
    /// Shared by the photo thumbnails and the viewer, so the viewer opens out of the photo (iOS 18+).
    @Namespace private var mediaZoom
    /// Counters that fire the haptics (iPhone only): a reaction was set, a message of mine failed to send.
    @State private var reactTick = 0
    @State private var failTick = 0
    @State private var hits: [MessageHit] = []
    /// The query `hits` answers; "No results" shows only once it matches what is typed.
    @State private var searchedQuery = ""
    /// Index into `hits` (newest first) of the result the search bar is on.
    @State private var currentHit: Int?
    /// Where the chat was when the search bar opened, so closing the bar can return there.
    @State private var searchAnchor: SearchAnchor?
    @State private var tracker = NewestTracker()
    @State private var firstUnreadID: String?
    @State private var capturedUnread = false
    @State private var highlightID: String?
    @State private var jump: JumpRequest?
    @State private var replyingTo: Message?
    @State private var editing: Message?
    @State private var previews = LinkPreviewComposerModel()
    @State private var deleteTarget: Message?
    /// Selection mode (multi-select delete) and the dialog that confirms it.
    @State private var selection = MessageSelection()
    @State private var bulkDeleteShown = false
    @State private var forwardItem: ForwardItem?
    /// The message of mine whose Message info is open (group chats).
    @State private var infoTarget: Message?
    @State private var searching = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var chat: Chat? { model.chat(id: chatID) }
    /// A drop is taken only where the composer shows and the chat is live.
    private var dropEnabled: Bool {
        guard let chat else { return false }
        return !chat.isRequest && !chat.myGroupState.isReadOnly && !model.isSampleData && editing == nil
    }

    /// Typing, online or last seen; a group shows how many members it has when nobody is typing.
    private var headerSubtitle: String? {
        if let status = model.headerStatus(chatID: chatID) { return status }
        guard ChatID.isGroup(chatID), let info = model.groupInfo(chatID: chatID) else { return nil }
        return String(localized: "\(info.members.count) members")
    }
    /// Messages of mine that did not send (the newest window): a new one gets an error tick.
    private var failedCount: Int {
        guard let chat else { return 0 }
        return chat.messages.reduce(0) { $0 + ($1.status == .failed && $1.senderID == model.me.id ? 1 : 0) }
    }
    /// The other person (or a group member) is typing: a bubble with three dots shows after the newest message.
    private var typingNow: Bool { model.isTyping(chatID: chatID) || model.groupTypingText(chatID: chatID) != nil }
    private var contact: Contact? { chat.flatMap { model.contact(id: $0.contactID) } }

    private var content: some View {
        Group {
            if let chat {
                messages(chat)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if searching { searchBar }
                    }
                    .safeAreaInset(edge: .bottom) {
                        if selection.isActive {
                            selectionBar
                        } else if chat.isRequest {
                            RequestActionsBar(chat: chat, model: model)
                        } else if chat.myGroupState.isReadOnly {
                            GroupReadOnlyBar()
                        } else {
                            ComposerWithPreview(previews: previews) {
                            ComposerView(text: $draft, send: { send(chat) }, sendSample: sendSample,
                                         sendAttachment: { model.sendAttachment($0, in: chatID) },
                                         sendMedia: { model.sendMedia($0, caption: $1, in: chatID) },
                                         sendPoll: { model.sendPoll($0, in: chatID) },
                                         attachmentLimit: model.attachmentLimitBytes,
                                         sampleMedia: model.isSampleData,
                                         replyingTo: replyingTo,
                                         replyingToName: replyingTo.map { senderName($0.senderID) } ?? "",
                                         editing: editing,
                                         cancelBar: cancelBar,
                                         sampleMode: model.isSampleData,
                                         callActive: model.activeCall?.isEnded == false,
                                         incoming: $dropped,
                                         dropEnabled: dropEnabled)
                            }
                        }
                    }
            } else {
                ContentUnavailableView("This chat was removed", systemImage: "bubble.left.and.exclamationmark.bubble.right")
            }
        }
        .chatDropTarget(enabled: dropEnabled, batch: $dropped)
        .toolbar {
            if selection.isActive {
                ToolbarItem(placement: .principal) {
                    Text("\(selection.count) selected")
                        .font(.headline)
                        .accessibilityIdentifier("chat.select.count")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { selection.clear() }
                        .accessibilityIdentifier("chat.select.cancel")
                }
            } else {
            ToolbarItem(placement: .principal) {
                ChatHeaderView(name: chat.map { model.chatName($0) } ?? "", colorKey: contact?.id ?? (ChatID.isGroup(chatID) ? chatID : nil), status: headerSubtitle) {
                    open(.info(chatID: chatID))
                }
            }
            }
            if chat?.isRequest == false, !selection.isActive {
                ToolbarItemGroup(placement: .primaryAction) {
                    if let contactID = chat?.contactID {
                        Button { model.startCall(contactID: contactID, video: true) } label: { Image(systemName: "video") }
                            .accessibilityLabel("Video call")
                            .accessibilityIdentifier("chat.call.video")
                        Button { model.startCall(contactID: contactID, video: false) } label: { Image(systemName: "phone") }
                            .accessibilityLabel("Audio call")
                            .accessibilityIdentifier("chat.call.audio")
                    }
                    #if os(macOS)
                    // Mockup 13: video, voice and search sit in the header on the Mac.
                    Button { startSearch() } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Search")
                        .accessibilityIdentifier("chat.search")
                    #endif
                    Menu {
                        #if os(iOS)
                        Button("Search", systemImage: "magnifyingglass") { startSearch() }
                            .accessibilityIdentifier("chat.menu.search")
                        #endif
                        Button("Chat info", systemImage: "info.circle") { open(.info(chatID: chatID)) }
                            .accessibilityIdentifier("chat.menu.info")
                    } label: { Label("More", systemImage: "ellipsis.circle") }
                        .accessibilityLabel("More")
                        .accessibilityIdentifier("chat.menu")
                }
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selection.isActive)   // Cancel takes its place
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(.bar, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        #endif
    }

    var body: some View {
        sheetsAndDialogs(draftHandlers(handlers(lifecycle(content))))
    }

    private var deleteDialogShown: Binding<Bool> {
        Binding<Bool>(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }

    private func lifecycle(_ view: some View) -> some View {
        view
        .onAppear {
            // Also for a chat that has no row yet: its pending text is in the store.
            if !capturedUnread { setDraftFromCode(model.draft(for: chatID)) }
            if !capturedUnread, let chat {
                // Before markRead clears the count.
                capturedUnread = true
                lastNewest = chat.messages
                firstUnreadID = ChatTimeline.firstUnreadID(messages: chat.messages, unreadCount: chat.unreadCount, myID: model.me.id)
            }
            datePill.quiet()
            model.markRead(chatID: chatID)
            model.chatAppeared(chatID)
            openSearchIfRequested()
        }
        .onAppear {
            MediaPreview.sweepStale()
            voice.isInCall = { [weak model] in model?.activeCall?.isEnded == false }
            voice.callStateChanged(inCall: model.activeCall?.isEnded == false)
        }
        .onChange(of: model.activeCall?.isEnded == false) { _, inCall in voice.callStateChanged(inCall: inCall) }
        .onDisappear { voice.stop(); preview.close(); model.flushDrafts(); model.chatDisappeared(chatID); selection.clear() }
        #if os(macOS)
        .onExitCommand { if selection.isActive { selection.clear() } }
        #endif
        .onChange(of: scenePhase) { _, phase in if phase != .active { voice.stop(); model.flushDrafts() } }
        // Nothing is fetched while the app is not in front (so never behind the lock cover).
        .onChange(of: scenePhase) { _, phase in if phase != .active { previews.reset() } }
        .onDisappear { previews.reset() }
        // The lock cover: a fetch in flight is cancelled and nothing new starts while it is up.
        .onChange(of: model.lock.coversContent || model.lock.showsPrivacyCover) { _, covered in if covered { previews.reset() } }
        .mediaPreview(preview)
        .mediaViewer($viewer, zoom: mediaZoom)
        .environment(\.mediaZoomNamespace, mediaZoom)
    }

    private func handlers(_ view: some View) -> some View {
        view
        .tickOnChange(of: reactTick, .light)
        .tickOnChange(of: failTick, .error)
        .onChange(of: failedCount) { old, new in if new > old { failTick += 1 } }
        .onChange(of: model.chatSearchRequest) { _, _ in openSearchIfRequested() }
    }

    private func draftHandlers(_ view: some View) -> some View {
        view
        .onChange(of: draft) { _, text in
            previews.draftChanged(text, enabled: model.settings.linkPreviews && editing == nil && !model.lock.coversContent, fetcher: model.linkPreviewFetcher)
        }
        .onChange(of: draft) { _, text in
            // The clearing after a send is the store's job (it clears the draft only once the message is queued).
            if sentClear { sentClear = false; return }
            if editing == nil { model.setDraft(text, for: chatID) }
        }
        .onChange(of: draft) { _, text in
            // Typing signals (spec 6.1): only the person's own edits, not a draft or an edit put there by the screen.
            if editTracker.isUserEdit(newText: text), editing == nil { model.composerChanged(chatID: chatID, isEmpty: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }
        .onDisappear { model.composerSent(chatID: chatID) }
        .onChange(of: chat?.messages) { _, _ in
            closeBarsForChangedMessages()
            // A message that came, went or changed while the search bar is open: read the hits again.
            if searching, !trimmedQuery.isEmpty, searchedQuery == trimmedQuery { runSearch(trimmedQuery, jumpToFirst: false) }
        }
        .onChange(of: model.revision) { _, _ in syncHistory() }
        .task { await model.refreshAttachmentLimit() }
    }

    private func sheetsAndDialogs(_ view: some View) -> some View {
        view
        .confirmationDialog("Delete message?",
                            isPresented: deleteDialogShown,
                            titleVisibility: .visible,
                            presenting: deleteTarget) { target in
            if model.canDeleteForEveryone(target) {
                Button("Delete for Everyone", role: .destructive) { confirmDelete(target, forEveryone: true) }
                    .accessibilityIdentifier("chat.delete.everyone")
            }
            Button("Delete for Me", role: .destructive) { confirmDelete(target, forEveryone: false) }
                .accessibilityIdentifier("chat.delete.me")
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: { target in
            if !model.canDeleteForEveryone(target) { Text("It's removed from this device only.") }
        }
        .confirmationDialog("Delete \(selectedMessages.count) messages?",
                            isPresented: $bulkDeleteShown,
                            titleVisibility: .visible) {
            if model.canDeleteForEveryone(selectedMessages) {
                Button("Delete for Everyone", role: .destructive) { confirmBulkDelete(forEveryone: true) }
                    .accessibilityIdentifier("chat.select.delete.everyone")
            }
            Button("Delete for Me", role: .destructive) { confirmBulkDelete(forEveryone: false) }
                .accessibilityIdentifier("chat.select.delete.me")
            Button("Cancel", role: .cancel) {}
        } message: {
            if !model.canDeleteForEveryone(selectedMessages) {
                Text(selectedMessages.count == 1 ? "It's removed from this device only." : "They're removed from this device only.")
            }
        }
        .sheet(item: $infoTarget) { message in
            MessageInfoView(model: model, chatID: chatID, messageID: message.id)
        }
        .sheet(item: $forwardItem) { item in
            ForwardPickerView(model: model) { contactID in
                forwardItem = nil
                let target = model.forward(text: item.text, to: contactID)
                model.openChatID = target
            }
        }
    }

    // MARK: - Timeline

    private static let bottomID = "chat-bottom"

    /// Starts the list at the end. The anchor applies to the initial offset only: a general bottom anchor re-applies
    /// on every content-size change, and a lazy stack that keeps re-estimating tall rows above never settled.
    private struct StartAtBottom: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 18, macOS 15, *) {
                content.defaultScrollAnchor(.bottom, for: .initialOffset)
            } else {
                content
            }
        }
    }

    /// The message rows on screen, written by the rows as they come and go. A plain class held in view state, so
    /// those writes redraw nothing; it is read when the screen needs the place the person is at.
    private final class RowWatch {
        var rows = VisibleRows()
        /// The scroll to the unread marker ran (once per screen).
        var markerScrolled = false
        /// No other scroll runs before this time: the marker scroll is the only one in the first second.
        var quietUntil = Date.distantPast
        /// The list is a plain (not lazy) stack: every row is realized, so rows coming and going say nothing.
        var plain = false
        /// Height of the scroll view (iOS 17 / macOS 14, plain stack): the bottom edge test needs it.
        var viewportHeight: CGFloat = 0
    }

    /// Up to this many timeline rows the list is a plain VStack. A lazy stack estimates the rows it has not
    /// built, and a row that differs from the estimate (a date header) made the height flip between two values for
    /// ever while the scroll was pinned. A plain stack knows every height.
    private static let plainStackLimit = 150

    /// Plain stack, iOS 18 / macOS 15+: watches the scroll geometry. Each Bool is written only when it flips.
    /// Before that it only names the scroll view's space and measures its height for `PlainEdgeProbe`.
    /// One reading of the scroll geometry. Equal when `atBottom` is equal, so the action runs only on a flip.
    private struct BottomReading: Equatable {
        let atBottom: Bool
        let visibleMaxY: CGFloat
        let content: CGFloat
        let container: CGFloat
        let offset: CGFloat
        let insetBottom: CGFloat
        static func == (a: BottomReading, b: BottomReading) -> Bool { a.atBottom == b.atBottom }
    }

    private struct PlainScrollWatch: ViewModifier {
        static let space = "chatScroll"
        let enabled: Bool
        let watch: RowWatch
        let atBottom: (Bool) -> Void
        let nearTop: (Bool) -> Void

        @ViewBuilder
        func body(content: Content) -> some View {
            if !enabled {
                content
            } else if #available(iOS 18, macOS 15, *) {
                content
                    // `visibleRect` is in content coordinates and already accounts for the insets (the composer's
                    // safe-area inset, the keyboard, the bars), so its bottom edge meets the content height at the end.
                    .onScrollGeometryChange(for: BottomReading.self) { g in
                        BottomReading(atBottom: g.visibleRect.maxY >= g.contentSize.height - 24,
                                      visibleMaxY: g.visibleRect.maxY, content: g.contentSize.height,
                                      container: g.containerSize.height, offset: g.contentOffset.y,
                                      insetBottom: g.contentInsets.bottom)
                    } action: { _, new in
                        #if DEBUG
                        ChatDebug.counters.trace("plain bottom", label: new.atBottom ? "bottom" : "away",
                                                 Double(new.visibleMaxY), Double(new.content),
                                                 Double(new.container), Double(new.offset))
                        #endif
                        atBottom(new.atBottom)
                    }
                    .onScrollGeometryChange(for: Bool.self) { g in
                        g.contentOffset.y <= 80
                    } action: { _, new in nearTop(new) }
                    // A chat that fits on screen never scrolls, so the top watcher above never flips. The value is the
                    // content height while it fits (-1 when it does not): it changes only when a page was added, never
                    // while scrolling. Each change asks for the next page; the pager stops it (a load adding 0 changes nothing).
                    .onScrollGeometryChange(for: Int.self) { g in
                        g.contentSize.height <= g.containerSize.height ? Int(g.contentSize.height) : -1
                    } action: { _, new in if new >= 0 { nearTop(true) } }
            } else {
                content
                    .coordinateSpace(.named(Self.space))
                    .background {
                        GeometryReader { g in
                            Color.clear
                                .onAppear { watch.viewportHeight = g.size.height }
                                .onChange(of: g.size.height) { _, height in watch.viewportHeight = height }
                        }
                    }
            }
        }
    }

    /// Plain stack, iOS 17 / macOS 14: one reader on the stack compares its frame with the scroll view's space.
    /// It writes only when the answer flips. Nothing on iOS 18 / macOS 15+.
    private struct PlainEdgeProbe: ViewModifier {
        let enabled: Bool
        let watch: RowWatch
        let atBottom: (Bool) -> Void
        let nearTop: (Bool) -> Void

        @ViewBuilder
        func body(content: Content) -> some View {
            if !enabled {
                content
            } else if #available(iOS 18, macOS 15, *) {
                content
            } else {
                content.background {
                    GeometryReader { g in
                        let frame = g.frame(in: .named(PlainScrollWatch.space))
                        let bottom = frame.maxY <= watch.viewportHeight + 24
                        let top = frame.minY >= -80
                        // Content that fits the scroll view never moves, so "near the top" never flips: ask for the next
                        // page when the stack appears and each time its height changes (a page was added) while it fits.
                        let fits = frame.height <= watch.viewportHeight
                        Color.clear
                            .onAppear { if fits { nearTop(true) } }
                            .onChange(of: g.size.height) { _, _ in if fits { nearTop(true) } }
                            .onChange(of: bottom) { _, value in atBottom(value) }
                            .onChange(of: top) { _, value in nearTop(value) }
                    }
                }
            }
        }
    }

    /// Scrolls to the end of the chat. A far-away row of a lazy stack is only sized by estimate the first time,
    /// so the scroll is repeated once it has been laid out. If the newest message is still not on screen after
    /// that, the list is built again: a new list starts at the end (the initial-offset anchor on iOS 18 / macOS 15+, `onAppear` before), whatever the scroll did.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        Task { @MainActor in
            ChatDebug.count(.scrollBottom)
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
            try? await Task.sleep(for: .milliseconds(200))
            ChatDebug.count(.scrollBottom)
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
            try? await Task.sleep(for: .milliseconds(400))
            let newest: String? = history.messages(newest: chat?.messages ?? []).last?.id
            // A plain stack has every row realized, so "on screen" is not known from the rows: no rebuild there.
            guard let newest, !onScreen.plain, !onScreen.rows.contains(newest), !rebuiltOnce else { return }
            rebuiltOnce = true
            ChatDebug.count(.listRebuild)
            datePill.quiet()
            listGeneration += 1
        }
    }

    /// The message list. The scroll view proxy is the one way this screen moves it; the scroll view itself only
    /// starts at the end (initial offset only on iOS 18 / macOS 15+, set on first appear before that). There is deliberately no `scrollPosition(id:)`
    /// binding and no `scrollTargetLayout()`: with them the system also tracked and kept a row at the edge of this
    /// lazy stack, a second scroll mechanism beside the proxy, and scrolling up in a group with tall rows never
    /// settled (the main thread stayed in one endless run of transactions and lazy stack placement).
    private func messages(_ chat: Chat) -> some View {
        let all = history.messages(newest: chat.messages)
        let rows = ChatTimeline.rows(messages: all, firstUnreadID: firstUnreadID, calendar: .current)
        let indexByID = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1.id, $0) })
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let newestID = all.last?.id
        ChatDebug.count(.listBody)
        let plain = rows.count <= Self.plainStackLimit
        onScreen.plain = plain
        return ScrollViewReader { proxy in
            let watch = onScreen
            let bottomChanged: (Bool) -> Void = { edgeBottomChanged($0, newestID: newestID) }
            let topChanged: (Bool) -> Void = { edgeTopChanged($0, all: all, chat: chat, proxy: proxy) }
            ScrollView {
                rowStack(plain: plain) {
                    stackContent(rows, all: all, indexByID: indexByID, byID: byID, newestID: newestID, chat: chat,
                                 lazy: !plain, proxy: proxy)
                }
                .chatScrollProbe()
                .modifier(PlainEdgeProbe(enabled: plain, watch: watch, atBottom: bottomChanged, nearTop: topChanged))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .modifier(PlainScrollWatch(enabled: plain, watch: watch, atBottom: bottomChanged, nearTop: topChanged))
            .modifier(StartAtBottom())
            .onAppear {
                // Before iOS 18 / macOS 15 there is no initial-offset anchor, so the start position is set here,
                // once for each list identity (a rebuild too). A chat with unread messages keeps the marker scroll.
                if #unavailable(iOS 18, macOS 15), startedGeneration != listGeneration {
                    startedGeneration = listGeneration
                    if firstUnreadID == nil {
                        scrollToBottom(proxy)
                    } else {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
            .id(listGeneration)
            .background(AppColor.chatWallpaper)
            .overlay {
                if all.isEmpty {
                    Text("No messages yet")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("chat.empty")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    if !tracker.atBottom, newestID != nil {
                        scrollButton(count: tracker.unseenCount(in: all)) {
                            // The button goes away when the newest row appears, not on tap, so a scroll that
                            // lands short leaves it there to try again.
                            scrollTaps += 1
                            scrollToBottom(proxy)
                        }
                        .transition(Motion.pop)
                    }
                }
                .motion(Motion.standard, value: !tracker.atBottom && newestID != nil)
            }
            .overlay(alignment: .top) {
                // Off with a plain stack: the inline headers are on screen in a short chat.
                if !plain { DatePillOverlay(state: datePill, title: dayTitle) }
            }
            #if DEBUG
            .overlay(alignment: .topLeading) {
                // Lets UI tests see that the button's action ran, and the chat counters. Not in release builds.
                ChatDebugElements(scrollTaps: scrollTaps)
            }
            #endif
            .onChange(of: typingNow) { _, typing in
                // The bubble adds a row under the newest message: stay at the end when the person is there.
                guard typing, tracker.atBottom, Date() >= onScreen.quietUntil else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(320))
                    proxy.scrollTo(Self.bottomID, anchor: .bottom)
                }
            }
            .onChange(of: newestID) { _, new in
                if tracker.messagesChanged(newestID: new), Date() >= onScreen.quietUntil {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: firstUnreadID) { _, new in
                // One plain scroll that puts the marker at the top edge, no animation, after the first layout; never repeated.
                // Nothing else scrolls in that second (typing, a new newest message), so no second scroll fights it.
                guard new != nil, !onScreen.markerScrolled else { return }
                onScreen.markerScrolled = true
                onScreen.quietUntil = Date().addingTimeInterval(1.5)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    ChatDebug.count(.scrollMarker)
                    proxy.scrollTo(ChatRow.unreadMarker.id, anchor: .top)
                }
            }
            .onChange(of: jump) { _, request in
                guard let request else { return }
                jump = nil
                if request.messageID == Self.bottomID {
                    scrollToBottom(proxy)
                } else {
                    jumpToMessage(request.messageID, chat: chat, proxy: proxy, flash: request.flash)
                }
            }
        }
    }

    /// A plain VStack for a short timeline, a LazyVStack for a long one; the contents are the same. Crossing the limit
    /// swaps the stack type, so the rows are rebuilt once per crossing (not free).
    @ViewBuilder
    private func rowStack<Content: View>(plain: Bool, @ViewBuilder content: () -> Content) -> some View {
        if plain {
            VStack(spacing: 2) { content() }
        } else {
            LazyVStack(spacing: 2) { content() }
        }
    }

    @ViewBuilder
    private func stackContent(_ rows: [ChatRow], all: [Message], indexByID: [String: Int], byID: [String: Message],
                              newestID: String?, chat: Chat, lazy: Bool, proxy: ScrollViewProxy) -> some View {
        ForEach(rows) { row in
            rowView(row, all: all, indexByID: indexByID, byID: byID, newestID: newestID, chat: chat, lazy: lazy, proxy: proxy)
                .rowHeightProbe(row.id)
                .id(row.id)
        }
        TypingBubbleRow(isTyping: typingNow)
            .rowHeightProbe("typing-row")
        // Always the last child: the one target for every "go to the bottom".
        Color.clear.frame(height: 1).rowHeightProbe("bottom-spacer").id(Self.bottomID)
    }

    /// Plain stack: the end of the chat came into reach or left it (written only when that flips).
    private func edgeBottomChanged(_ value: Bool, newestID: String?) {
        ChatDebug.count(value ? .newestAppear : .newestDisappear)
        setAtBottom(value, newestID: newestID)
        if value, history.needsTrim { history.trimIfNeeded() }
    }

    /// Plain stack: the top of the chat came into reach; loads the next older page and keeps the first row in place.
    private func edgeTopChanged(_ near: Bool, all: [Message], chat: Chat, proxy: ScrollViewProxy) {
        guard near, history.pager.shouldLoad(oldestVisibleIndex: 0), let first = all.first?.id else { return }
        loadOlder(chat: chat, keeping: first, proxy: proxy)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow, all: [Message], indexByID: [String: Int], byID: [String: Message], newestID: String?,
                         chat: Chat, lazy: Bool, proxy: ScrollViewProxy) -> some View {
        switch row {
        case .date(let day):
            Text(dayTitle(day))
                .font(.caption.weight(.medium))
                .foregroundStyle(AppColor.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(AppColor.bubbleIn, in: Capsule())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)
                .onAppear { if lazy { datePill.headerAppeared(day) } }
                .onDisappear { if lazy { datePill.headerDisappeared(day) } }
        case .unreadMarker:
            Text("Unread messages")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppColor.onAccentContainer)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(AppColor.accentContainer, in: Capsule())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chat.unreadMarker")
        case .message(let message):
            let mine = isMine(message)
            MessageBubbleView(
                message: message,
                isMine: mine,
                reply: message.replyToID.flatMap { byID[$0] },
                replySenderName: senderName,
                mediaState: MediaBubbleState(media: message.media, fileExists: model.mediaFileIsUsable),
                download: { downloading.insert(message.id); model.downloadMedia(messageID: message.id, in: chatID) },
                openMedia: { url, name, isPhoto in
                    if isPhoto || ChatMedia.isVideo(name: name ?? ""), let request = model.viewerRequest(chatID: chatID, startingAt: message.id) {
                        viewer = request
                    } else {
                        preview.open(source: url, mediaDirectory: model.mediaDirectory, name: name, isPhoto: isPhoto)
                    }
                },
                cancelUpload: { model.cancelUpload(messageID: message.id, in: chatID) },
                voice: voice,
                canDownload: !model.isSampleData,
                retry: { model.retrySend(messageID: message.id) },
                actions: MessageActions.available(for: message, isMine: mine),
                perform: { perform($0, on: message, all: all, indexByID: indexByID) },
                react: { reactTick += 1; needsOlderRefresh = true; model.react($0, to: message.id, in: chatID, followedBy: nextID(after: message.id, all: all, indexByID: indexByID)) },
                myID: model.me.id,
                votePoll: { model.votePoll($0, messageID: message.id, in: chatID) },
                isHighlighted: highlightID == message.id,
                quoteTapped: { if let id = message.replyToID { jump = JumpRequest(messageID: id) } },
                senderName: ChatID.isGroup(chatID) && GroupLines.showsSender(at: indexByID[message.id] ?? -1, in: all, me: model.me.id)
                    ? model.memberName(message.senderID) : nil,
                groupAvatarName: ChatID.isGroup(chatID) && !mine ? model.memberName(message.senderID) : nil,
                showInfo: ChatID.isGroup(chatID) && mine && message.status != .sending && message.status != .failed
                    ? { infoTarget = message } : nil,
                run: BubbleRun.at(indexByID[message.id] ?? -1, in: all),
                select: selection.isActive || !MessageSelection.canSelect(message) ? nil : { selection.begin(with: message.id) },
                commandClick: { toggleOrBeginSelection(message) }
            )
            .modifier(SelectableRowModifier(id: message.id, selecting: selection.isActive, selectable: MessageSelection.canSelect(message),
                                            isSelected: selection.contains(message.id)) { toggleSelection(message) })
            // A new run (another sender, or a pause) gets a little air; joined bubbles stay close.
            .padding(.top, BubbleRun.at(indexByID[message.id] ?? -1, in: all).joinsAbove ? 0 : 6)
            // With a plain stack every row appears at once, so appearing says nothing: the edge watchers decide.
            .onAppear {
                guard lazy else { return }
                datePill.messageAppeared(message.id, at: message.sentAt)
                rowAppeared(message.id, index: indexByID[message.id], newestID: newestID, chat: chat, proxy: proxy)
            }
            .onDisappear {
                guard lazy else { return }
                datePill.messageDisappeared(message.id)
                rowDisappeared(message.id, newestID: newestID)
            }
        }
    }

    /// A message row came on screen. View state is written only when it changes: a row that shows again in the
    /// same place redraws nothing.
    private func rowAppeared(_ id: String, index: Int?, newestID: String?, chat: Chat, proxy: ScrollViewProxy) {
        ChatDebug.count(.rowAppear)
        onScreen.rows.appeared(id)
        if id == newestID {
            ChatDebug.count(.newestAppear)
            setAtBottom(true, newestID: newestID)
            // Back at the bottom: now it is safe to drop far-away loaded pages.
            if history.needsTrim { history.trimIfNeeded() }
        }
        if let index, history.pager.shouldLoad(oldestVisibleIndex: index) {
            loadOlder(chat: chat, keeping: id, proxy: proxy)
        }
    }

    private func rowDisappeared(_ id: String, newestID: String?) {
        ChatDebug.count(.rowDisappear)
        onScreen.rows.disappeared(id)
        if id == newestID {
            ChatDebug.count(.newestDisappear)
            // Still on screen when the list was built again and its new copy of the row is already there.
            setAtBottom(onScreen.rows.contains(id), newestID: newestID)
        }
    }

    /// Records whether the newest message is on screen, storing the tracker only when that changed it.
    private func setAtBottom(_ value: Bool, newestID: String?) {
        var next: NewestTracker = tracker
        next.setAtBottom(value, newestID: newestID)
        guard next != tracker else { return }
        tracker = next
        ChatDebug.count(.atBottomChange)
    }

    private func scrollButton(count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.headline)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .background(AppColor.bubbleIn, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(AppColor.accent))
                            .offset(x: 6, y: -6)
                            .contentTransition(.numericText())
                            .transition(Motion.pop)
                    }
                }
        }
        .buttonStyle(.plain)
        .motion(Motion.spring, value: count)
        .padding(.trailing, 14)
        .padding(.bottom, 10)
        .accessibilityLabel("Scroll to newest")
        .accessibilityValue(count > 0 ? Text("\(count)") : Text(verbatim: ""))
        .accessibilityIdentifier("chat.scrollToNewest")
    }

    private func dayTitle(_ day: Date) -> String {
        switch ChatTimeline.daySpan(for: day, now: Date(), calendar: .current) {
        case .today: String(localized: "Today")
        case .yesterday: String(localized: "Yesterday")
        case .other: ChatTimeline.dateLabel(for: day, now: Date(), calendar: .current)
        }
    }

    // MARK: - History

    /// After a store change: keep messages that left the newest window, fill gaps, refresh loaded older ones.
    private func syncHistory() {
        ChatDebug.count(.syncHistory)
        guard let chat else { return }
        // Store changes in other chats (receipts and so on) cost this screen nothing.
        let changed = chat.messages != lastNewest
        guard changed || needsOlderRefresh || !downloading.isEmpty else { return }
        var next = history
        next.sync(previousNewest: lastNewest, newest: chat.messages, refreshOlder: true,
                  allowTrim: tracker.atBottom) { before, limit in
            model.olderMessages(in: chatID, before: before, limit: limit)
        }
        history = next
        lastNewest = chat.messages
        needsOlderRefresh = false
        if !downloading.isEmpty {
            let loaded = history.messages(newest: chat.messages)
            downloading = downloading.filter { id in
                switch loaded.first(where: { $0.id == id })?.media?.phase {
                case .remote, .downloading: true
                default: false
                }
            }
        }
    }

    /// Loads the next older page and keeps `anchorID` (the row that triggered it) where it was on screen.
    private func loadOlder(chat: Chat, keeping anchorID: String, proxy: ScrollViewProxy) {
        ChatDebug.count(.loadOlder)
        var next = history
        let added = next.loadPage(newest: chat.messages) { before, _ in model.olderMessages(in: chatID, before: before) }
        history = next
        if added > 0 {
            Task { @MainActor in
                ChatDebug.count(.scrollKeep)
                proxy.scrollTo(anchorID, anchor: .top)
            }
        }
    }

    /// Scrolls to a message and highlights it, loading older pages as needed. Does nothing if history ends first.
    private func jumpToMessage(_ id: String, chat: Chat, proxy: ScrollViewProxy, flash: Bool = true) {
        var trial = history
        guard trial.load(until: id, newest: chat.messages, loader: { before, _ in model.olderMessages(in: chatID, before: before) }) else { return }
        history = trial
        // We are about to scroll away from the bottom; no trimming until the person is back there.
        if !chat.messages.contains(where: { $0.id == id }) {
            setAtBottom(false, newestID: chat.messages.last?.id)
        }
        if flash { highlightID = id }
        Task { @MainActor in
            ChatDebug.count(.scrollJump)
            withAnimation { proxy.scrollTo(id, anchor: flash ? .center : .bottom) }
        }
        guard flash else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if highlightID == id { highlightID = nil }
        }
    }

    // MARK: - Actions

    private func isMine(_ message: Message) -> Bool { message.senderID == model.me.id }

    private func senderName(_ id: String) -> String {
        if id == model.me.id { return String(localized: "You") }
        return ChatID.isGroup(chatID) ? model.memberName(id) : model.contact(id: id)?.displayName ?? ""
    }

    private func nextID(after id: String, all: [Message], indexByID: [String: Int]) -> String? {
        guard let index = indexByID[id], index + 1 < all.count else { return nil }
        return all[index + 1].id
    }

    /// The ID of the message after `id` in what is loaded now, for reading `id` back from the store.
    private func nextLoadedID(after id: String) -> String? {
        let all = history.messages(newest: chat?.messages ?? [])
        guard let index = all.firstIndex(where: { $0.id == id }), index + 1 < all.count else { return nil }
        return all[index + 1].id
    }

    private func perform(_ action: MessageAction, on message: Message, all: [Message], indexByID: [String: Int]) {
        // The menu was built earlier; the message may have changed or vanished since.
        let current = model.currentMessage(id: message.id, in: chatID, followedBy: nextID(after: message.id, all: all, indexByID: indexByID))
        guard let current, MessageActions.isStillApplicable(action, current: current, isMine: isMine(current)) else { return }
        switch action {
        case .reply:
            if editing != nil { closeEditBar() }
            replyingTo = current
        case .react:
            break
        case .copy:
            if case .text(let text) = current.content { copy(text) } else if let caption = current.caption { copy(caption) }
        case .forward:
            if case .text(let text) = current.content { forwardItem = ForwardItem(text: text) }
        case .edit:
            beginEdit(current)
        case .delete:
            deleteTarget = current
        }
    }

    private func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private func beginEdit(_ message: Message) {
        let text: String
        switch message.content {
        case .text(let own): text = own
        case .photo, .file: text = message.caption ?? ""
        default: return
        }
        if editing == nil { draftBeforeEdit = draft }
        replyingTo = nil
        editing = message
        setDraftFromCode(text)
    }

    /// Puts text in the composer that the person did not type (no typing signal follows).
    private func setDraftFromCode(_ text: String) {
        editTracker.willAssign(text, current: draft)
        draft = text
    }

    private func closeEditBar() {
        guard editing != nil else { return }
        editing = nil
        setDraftFromCode(draftBeforeEdit)
        draftBeforeEdit = ""
    }

    private func cancelBar() {
        if editing != nil { closeEditBar() } else { replyingTo = nil }
    }

    /// Closes the reply or edit bar when its message was deleted, vanished, or can no longer be edited.
    private func closeBarsForChangedMessages() {
        if let editing, !stillApplicable(.edit, editing) { closeEditBar() }
        if let replyingTo, !stillApplicable(.reply, replyingTo) { self.replyingTo = nil }
    }

    private func stillApplicable(_ action: MessageAction, _ message: Message) -> Bool {
        let current = model.currentMessage(id: message.id, in: chatID, followedBy: nextLoadedID(after: message.id))
        return MessageActions.isStillApplicable(action, current: current, isMine: isMine(message))
    }

    // MARK: - Selection (multi-select delete)

    private var selectedMessages: [Message] { model.messages(ids: selection.ids, in: chatID) }

    private var selectionBar: some View {
        HStack {
            Spacer()
            Button { bulkDeleteShown = true } label: { Image(systemName: "trash").font(.title3) }
                .disabled(!selection.canDelete)
                .accessibilityLabel("Delete")
                .accessibilityIdentifier("chat.select.delete")
            Spacer()
        }
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// Mac: ⌘-click on a bubble starts selection mode with it, or toggles it when already selecting.
    private func toggleOrBeginSelection(_ message: Message) {
        guard MessageSelection.canSelect(message) else { return }
        if selection.isActive { toggleSelection(message) } else { selection.begin(with: message.id) }
    }

    private func confirmBulkDelete(forEveryone: Bool) {
        let ids = selection.ids
        selection.clear()
        needsOlderRefresh = true
        // Rules are checked again for each message here: one whose window closed meanwhile is deleted for me only.
        model.deleteSelected(ids: ids, in: chatID, forEveryone: forEveryone)
    }

    private func toggleSelection(_ message: Message) {
        selection.toggle(message.id, allowed: MessageSelection.canSelect(message))
    }

    private func confirmDelete(_ target: Message, forEveryone: Bool) {
        deleteTarget = nil
        needsOlderRefresh = true
        // If the window closed while the dialog was open, Delete for Everyone does nothing and the dialog is gone.
        model.delete(messageID: target.id, in: chatID, forEveryone: forEveryone, followedBy: nextLoadedID(after: target.id))
    }

    private func send(_ chat: Chat) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        var editsAttachment = false
        switch editing?.content {
        case .photo?, .file?: editsAttachment = true   // an empty caption removes it
        default: break
        }
        guard !text.isEmpty || editsAttachment else { return }
        if let editing {
            // If the message changed under the edit, the edit is dropped; the bar closes either way.
            needsOlderRefresh = true
            model.edit(messageID: editing.id, in: chatID, text: text, followedBy: nextLoadedID(after: editing.id))
            closeEditBar()
            return
        }
        // Your own message always scrolls into view.
        setAtBottom(true, newestID: history.messages(newest: chat.messages).last?.id)
        model.send(.text(text), in: chatID, replyTo: replyingTo?.id, preview: previews.cardToSend(for: text))
        previews.reset()
        model.composerSent(chatID: chatID)
        replyingTo = nil
        sentClear = true
        setDraftFromCode("")
    }

    private func sendSample(_ content: MessageContent) {
        model.send(content, in: chatID)
    }

    // MARK: - Search

    private func openSearchIfRequested() {
        guard model.chatSearchRequest == chatID else { return }
        model.chatSearchRequest = nil
        startSearch()
    }

    /// Opens the search bar, remembering where the chat was so closing the bar can return there.
    private func startSearch() {
        if !searching {
            let ids: [String] = history.messages(newest: chat?.messages ?? []).map(\.id)
            // The lowest message on screen; at the end of the chat there is no place to keep. A plain stack does not
            // track rows (nothing per frame), so there the place stays empty and closing returns to the newest message.
            let place: String? = tracker.atBottom || onScreen.plain ? nil : onScreen.rows.bottomMost(in: ids)
            searchAnchor = SearchAnchor(messageID: place, newestID: ids.last)
        }
        searching = true
        Task { @MainActor in searchFocused = true }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// True once the results on screen answer what is typed.
    private var searchAnswered: Bool { !trimmedQuery.isEmpty && searchedQuery == trimmedQuery }

    private func closeSearch() {
        // Back to where the person was; a message that came or went meanwhile means the newest.
        let newest = history.messages(newest: chat?.messages ?? []).last?.id
        if let anchor = searchAnchor {
            if let id = anchor.messageID, anchor.newestID == newest {
                jump = JumpRequest(messageID: id, flash: false)
            } else {
                jump = JumpRequest(messageID: Self.bottomID, flash: false)
            }
        }
        searchAnchor = nil
        searching = false
        query = ""
        hits = []
        searchedQuery = ""
        currentHit = nil
    }

    /// Reads the hits for `text` and keeps the ones whose message can be reached: the pages the jump would load
    /// are loaded here, once, after the typing pause, and a hit beyond the page cap is left out of the count.
    /// With `jumpToFirst` false (the chat changed under the open bar) the current hit stays if it still exists.
    private func runSearch(_ text: String, jumpToFirst: Bool) {
        guard let chat else { return }
        let found = model.searchMessages(text, in: chatID)
        var trial = history
        if let oldest = found.last {
            _ = trial.load(until: oldest.messageID, newest: chat.messages,
                           loader: { before, limit in model.olderMessages(in: chatID, before: before, limit: limit) })
        }
        let loaded = Set(trial.messages(newest: chat.messages).map(\.id))
        let kept = currentHit.flatMap { hits.indices.contains($0) ? hits[$0].messageID : nil }
        hits = found.filter { loaded.contains($0.messageID) }
        searchedQuery = text
        if !jumpToFirst, let kept, let same = hits.firstIndex(where: { $0.messageID == kept }) {
            currentHit = same
            return
        }
        currentHit = ChatSearch.step(hits, current: nil, direction: .next)
        if jumpToFirst, let first = currentHit { jump = JumpRequest(messageID: hits[first].messageID) }
    }

    private func moveSearch(_ direction: ChatSearch.Direction) {
        guard let next = ChatSearch.step(hits, current: currentHit, direction: direction) else { return }
        currentHit = next
        jump = JumpRequest(messageID: hits[next].messageID)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search in chat", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit { moveSearch(.next) }
                    .autocorrectionDisabled()
                    .accessibilityLabel("Search in chat")
                    .accessibilityIdentifier("chat.search.field")
                if searchAnswered {
                    if hits.isEmpty {
                        Text("No results")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("chat.search.empty")
                    } else if let currentHit {
                        Text("\(currentHit + 1) of \(hits.count)")
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("chat.search.count")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(AppColor.bubbleIn, in: RoundedRectangle(cornerRadius: 10))
            Button { moveSearch(.previous) } label: { Image(systemName: "chevron.up") }
                .disabled(hits.isEmpty || !searchAnswered)
                .accessibilityLabel("Previous result")
                .accessibilityIdentifier("chat.search.previous")
            Button { moveSearch(.next) } label: { Image(systemName: "chevron.down") }
                .disabled(hits.isEmpty || !searchAnswered)
                .accessibilityLabel("Next result")
                .accessibilityIdentifier("chat.search.next")
            Button("Cancel") { closeSearch() }
                .accessibilityIdentifier("chat.search.cancel")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .task(id: trimmedQuery) {
            // Debounced, and kept in state so typing does not search on every redraw.
            let text = trimmedQuery
            guard !text.isEmpty else {
                hits = []
                searchedQuery = ""
                currentHit = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            runSearch(text, jumpToFirst: true)
        }
    }
}

/// Pick a contact to forward a message to.
private struct ForwardPickerView: View {
    let model: AppModel
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.contacts.sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }) { person in
                Button { choose(person.id) } label: {
                    HStack(spacing: 12) {
                        Avatar(name: person.displayName, colorKey: person.id, size: 36)
                        VStack(alignment: .leading) {
                            Text(person.displayName).foregroundStyle(.primary)
                            Text("@\(person.username)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("forward.contact.\(person.id)")
            }
            .navigationTitle("Forward to…")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

/// Accept, Block, or Report a message request.
struct RequestActionsBar: View {
    let chat: Chat
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReport = false

    var body: some View {
        VStack(spacing: 10) {
            Text("Not in your contacts. Calls won't ring until you accept.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(role: .destructive) {
                    if let contactID = chat.contactID { model.block(contactID: contactID) }
                    dismiss()
                } label: { Text("Block").frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("requests.block")
                Button {
                    confirmReport = true
                } label: { Text("Report").frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("requests.report")
                Button {
                    model.accept(requestID: chat.id)
                } label: { Text("Accept").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("requests.accept")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .confirmationDialog("Report this chat?", isPresented: $confirmReport, titleVisibility: .visible) {
            Button("Report", role: .destructive) { model.report(chatID: chat.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The last 10 messages go to the server admin.")
        }
        .padding()
        .glassBackground(in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}
