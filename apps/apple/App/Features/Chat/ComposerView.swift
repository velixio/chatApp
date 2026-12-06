import AppCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The composer: attach, a rounded message field with the camera, and a round mic or send button.
struct ComposerView: View {
    @Binding var text: String
    let send: () -> Void
    /// Sample-data stand-in for attachments and voice recording.
    let sendSample: (MessageContent) -> Void
    /// Real attachments and voice notes. When nil, the sample stand-ins above are used.
    var sendAttachment: ((ComposerAttachment) -> Void)?
    /// Photos and videos from the preview screen, with the caption.
    var sendMedia: (([OutgoingMedia], String) -> Void)?
    /// Sends a poll made in the poll sheet.
    var sendPoll: ((Poll) -> Void)?
    /// The largest video that can be sent.
    var attachmentLimit = SendPlan.defaultLimitBytes
    /// Sample data has no photo library: Photo opens the preview with a stand-in picture.
    var sampleMedia = false
    /// The message a reply is being written to; shows the reply bar.
    var replyingTo: Message?
    /// Display name of the person `replyingTo` is from.
    var replyingToName = ""
    /// The own message being edited; shows the "Editing" bar.
    var editing: Message?
    /// Closes whichever bar is showing.
    var cancelBar: () -> Void = {}
    /// Sample data has no microphone: a stand-in recorder is used.
    var sampleMode = false
    /// True while a call is on; a recording in progress stops and is kept as a preview.
    var callActive = false
    /// Mac: files and pictures dropped on the conversation; taken and cleared here (see `receive`).
    var incoming: Binding<DropBatch>?
    /// Mac: the chat takes drops (a live chat with the composer showing); the message field takes them too.
    var dropEnabled = false

    @State private var session: VoiceSession?
    #if os(macOS)
    @State private var pasteWatcher = PasteWatcher()
    @State private var pasted: [URL] = []
    /// Files from a drop or paste are being copied (off the main thread).
    @State private var importing = false
    @State private var fileTooBig = false
    @State private var couldntAdd = false
    /// Set when the chat closes, so a copy that finishes after that is thrown away.
    @State private var importGuard = ImportGuard()
    @FocusState private var fieldFocused: Bool
    #endif
    /// The finger is down on the microphone (iPhone).
    #if os(iOS)
    @GestureState private var touching = false
    @State private var pressSent = false
    @State private var touchReleased = false
    #endif
    @State private var previewPlayer = VoicePlayer()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showPollSheet = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// Photos and videos on the preview screen; nothing is handed to the engine before Send.
    @State private var draftMedia: [DraftMedia] = []
    @State private var videoTooBig = false
    /// Counts sends from the button (the haptic itself is iPhone only).
    @State private var sentTicks = 0
    #if os(iOS)
    @State private var showCamera = false
    @State private var cameraDenied = false
    /// One of the app's own pickers or the camera is up (app lock does not count that as leaving).
    private var pickerOpen: Bool { showPhotos || showFiles || showCamera }
    #else
    private var pickerOpen: Bool { showPhotos || showFiles }
    #endif

    /// The camera button inside the field (iPhone), only while nothing is typed.
    private var cameraShown: Bool {
        #if os(iOS)
        return isEmpty && !editsAttachment && editing == nil && (sendAttachment == nil || CameraPicker.isAvailable)
        #else
        return false
        #endif
    }

    /// The Mac field has an emoji button inside it, on the trailing side.
    private var hasEmojiButton: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Editing a photo or file: an empty field is allowed, it removes the caption.
    private var editsAttachment: Bool {
        switch editing?.content {
        case .photo?, .file?: true
        default: false
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            bar
                .motion(Motion.standard, value: barKind)
            if session?.hintVisible == true {
                Text("Hold to record, release to send")
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(AppColor.bubbleIn, in: Capsule())
                    .accessibilityIdentifier("chat.voice.hint")
            }
            controls
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(AppColor.chatWallpaper, ignoresSafeAreaEdges: .bottom)
    }

    /// Which bar shows (none, reply or edit): the value that slides it in and out.
    private var barKind: Int { editing != nil ? 2 : (replyingTo != nil ? 1 : 0) }

    /// Reply or edit bar above the field.
    @ViewBuilder
    private var bar: some View {
        if editing != nil || replyingTo != nil {
            HStack(spacing: 10) {
                Image(systemName: editing != nil ? "pencil" : "arrowshape.turn.up.left")
                    .foregroundStyle(AppColor.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    if let editing {
                        Text("Editing").font(.caption.weight(.semibold)).foregroundStyle(AppColor.accent)
                        Text(editing.previewText).font(.caption).foregroundStyle(AppColor.textSecondary).lineLimit(1)
                    } else if let replyingTo {
                        Text("Replying to \(replyingToName)").font(.caption.weight(.semibold)).foregroundStyle(AppColor.accent)
                        Text(replyingTo.previewText).font(.caption).foregroundStyle(AppColor.textSecondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button(action: cancelBar) {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel")
                .accessibilityIdentifier("chat.bar.close")
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(AppColor.surfaceRaised)
            .overlay(alignment: .leading) { Rectangle().fill(AppColor.accent).frame(width: 4) }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            // Contain, so the close button keeps its own identifier instead of taking the bar's.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(editing != nil ? "chat.editbar" : "chat.replybar")
            .transition(Motion.rise)
        }
    }

    /// The bar's row with its lifecycle hooks. `controls` adds the pickers and alerts in separate, short
    /// expressions: as one chain the Mac build could not type-check it in reasonable time.
    private var controlsRow: some View {
        HStack(alignment: .bottom, spacing: 7) {
            if let session, showsVoiceBar(session) {
                voiceBar(session)
            } else {
            Menu {
                Button("Photo", systemImage: "photo") {
                    if sampleMedia {
                        draftMedia = [DraftMedia(url: nil, kind: .photo, bytes: 240_000)]
                    } else if sendAttachment == nil { sendSample(.photo(bytes: 240_000)) } else { showPhotos = true }
                }
                #if os(iOS)
                if sendAttachment == nil {
                    Button("Camera", systemImage: "camera") { sendSample(.photo(bytes: 310_000)) }
                } else if CameraPicker.isAvailable {
                    Button("Camera", systemImage: "camera") { Task { await openCamera() } }
                }
                #endif
                Button("File", systemImage: "doc") {
                    if sendAttachment == nil { sendSample(.file(name: "Notes.pdf", bytes: 180_000)) } else { showFiles = true }
                }
                if sendPoll != nil {
                    Button("Poll", systemImage: "chart.bar") { showPollSheet = true }
                        .accessibilityIdentifier("composer.poll")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.title2.weight(.regular))
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
            .accessibilityLabel("Attach")
            .expectsReturn(when: pickerOpen)
            .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: SendPlan.maxItems,
                          matching: .any(of: [.images, .videos]))
            .sheet(isPresented: $showPollSheet) {
                PollComposerView { poll in sendPoll?(poll) }
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item]) { result in
                guard case .success(let url) = result else { return }
                importFile(url)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker(
                    onPhoto: { url in showCamera = false; showPreview(of: [draft(url, .photo)]) },
                    onVideo: { url in showCamera = false; showPreview(of: [draft(url, .video)]) },
                    onCancel: { showCamera = false })
                    .ignoresSafeArea()
            }
            .alert("Camera access is off", isPresented: $cameraDenied) {
                Button("Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Turn it on in Settings.")
            }
            #endif
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                photoItems = []
                Task { await importPicked(items) }
            }

            HStack(alignment: .bottom, spacing: 0) {
                TextField("Message", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain)
                    .padding(.leading, 14)
                    .padding(.trailing, cameraShown || hasEmojiButton ? 4 : 14)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier("chat.composer.field")
                    .onSubmit(send)
                    #if os(macOS)
                    .focused($fieldFocused)
                    // A file dropped on the field itself is attached, not typed in as a path.
                    .chatDropTarget(enabled: dropEnabled, highlight: false, batch: incoming ?? .constant(DropBatch()))
                    // Return sends; Shift-Return adds a line.
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        send()
                        return .handled
                    }
                    #endif
                #if os(macOS)
                // The system emoji panel types into the message field.
                Button { NSApp.orderFrontCharacterPalette(nil) } label: {
                    Image(systemName: "face.smiling")
                        .font(.title3)
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Emoji")
                .accessibilityLabel("Emoji")
                .accessibilityIdentifier("chat.composer.emoji")
                #endif
                #if os(iOS)
                if cameraShown {
                    Button { cameraTapped() } label: {
                        Image(systemName: "camera")
                            .font(.title3)
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 42, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Camera")
                    .accessibilityIdentifier("chat.composer.camera")
                    .transition(.opacity)
                }
                #endif
            }
            .frame(minHeight: 42)
            .background(AppColor.bubbleIn, in: RoundedRectangle(cornerRadius: 21))
            }

            if let session, session.state == .locked || session.state == .preview {
                Button {
                    session.send()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(AppColor.accent))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send voice message")
                .accessibilityIdentifier("chat.voice.send")
            } else if (isEmpty && !editsAttachment) || session?.isActive == true {
                micButton
                    .transition(Motion.pop)
            } else {
                Button { sentTicks += 1; send() } label: {
                    Image(systemName: "arrow.up")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(AppColor.accent))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("chat.composer.send")
                .transition(Motion.pop)
            }
        }
        .motion(Motion.spring, value: isEmpty)
        .tickOnChange(of: sentTicks)
        .onAppear { makeSession() }
        .onDisappear { session?.interrupted(); previewPlayer.stop() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { session?.interrupted() } }
        .onChange(of: callActive) { _, active in
            previewPlayer.callStateChanged(inCall: active)
            if active { session?.interrupted() }
        }
        .onChange(of: session?.state) { old, new in voiceStateChanged(from: old, to: new) }
    }

    #if os(macOS)
    /// Paste, drop and the import alerts of the Mac composer.
    private func withFileImport(_ view: some View) -> some View {
        view
        .background { OwnWindow { pasteWatcher.ownWindow = $0 } }
        .onAppear {
            importGuard.closed = false
            pasteWatcher.start { pasted = $0 }
        }
        .onDisappear {
            importGuard.closed = true
            pasteWatcher.stop()
        }
        .onChange(of: fieldFocused) { _, focused in pasteWatcher.setFocused(focused) }
        .onChange(of: pasted) { _, urls in
            guard !urls.isEmpty else { return }
            pasted = []
            receive(urls)
        }
        .onChange(of: incoming?.wrappedValue ?? DropBatch()) { _, batch in
            guard !batch.isEmpty else { return }
            incoming?.wrappedValue = DropBatch()
            if batch.failed > 0 { couldntAdd = true }
            receive(batch.urls)
        }
        .overlay {
            if importing {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.thinMaterial)
                    .accessibilityLabel("Adding files")
                    .accessibilityIdentifier("chat.composer.importing")
            }
        }
        .alert("This file is too big to send.", isPresented: $fileTooBig) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't add this file.", isPresented: couldntAddShown) {
            Button("OK", role: .cancel) {}
        }
    }
    #else
    private func withFileImport(_ view: some View) -> some View { view }
    #endif

    private var draftShown: Binding<Bool> {
        Binding(get: { !draftMedia.isEmpty }, set: { shown in if !shown { discardDraft() } })
    }

    private var micDeniedShown: Binding<Bool> {
        Binding(get: { session?.denied ?? false }, set: { _ in session?.dismissDenied() })
    }

    private var controls: some View {
        withFileImport(controlsRow)
        .sheet(isPresented: draftShown) {
            SendPreviewView(items: draftMedia, limitBytes: attachmentLimit, send: sendDraft, cancel: discardDraft)
        }
        .alert("This video is too big to send.", isPresented: $videoTooBig) {
            Button("OK", role: .cancel) {}
        }
        .alert("Microphone access is off", isPresented: micDeniedShown) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Turn it on in Settings.")
        }
    }

    // MARK: - Voice notes

    private static let previewID = "voice-preview"

    private func makeSession() {
        guard session == nil else { return }
        let capture: VoiceCapture = sampleMode ? SampleVoiceCapture() : VoiceRecordingController()
        let made = VoiceSession(capture: capture, rtl: layoutDirection == .rightToLeft) { [sendAttachment, sendSample] url, seconds in
            if let sendAttachment {
                // The store copies the recording off the main actor, then removes it from temp itself.
                sendAttachment(.voice(url, duration: seconds))
            } else {
                try? FileManager.default.removeItem(at: url)
                sendSample(.voice(duration: seconds))
            }
        }
        previewPlayer.callActive = callActive
        session = made
    }

    /// The bar replaces the field once recording has started (not while only waiting for the hold delay).
    private func showsVoiceBar(_ session: VoiceSession) -> Bool {
        switch session.state {
        case .recording, .willCancel, .willLock, .locked, .preview: true
        default: false
        }
    }

    @ViewBuilder
    private func voiceBar(_ session: VoiceSession) -> some View {
        HStack(spacing: 8) {
            switch session.state {
            case .locked:
                voiceIconButton("trash", label: "Delete recording", id: "chat.voice.delete") { session.delete() }
                recordingStatus(session, locked: true)
                voiceIconButton("stop.fill", label: "Stop recording", id: "chat.voice.stop") { session.stop() }
            case .preview:
                voiceIconButton("trash", label: "Delete recording", id: "chat.voice.delete") { session.delete() }
                previewControls(session)
            default:
                recordingStatus(session, locked: false)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 42)
        .frame(maxWidth: .infinity)
        .background(AppColor.bubbleIn, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.voice.bar")
    }

    private func voiceIconButton(_ symbol: String, label: LocalizedStringKey, id: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// Red dot, time, level meter and, while holding, the slide hint.
    private func recordingStatus(_ session: VoiceSession, locked: Bool) -> some View {
        let toLeading = layoutDirection == .rightToLeft ? session.dragOffset.dx : -session.dragOffset.dx
        let cancelProgress = min(1, max(0, toLeading / VoiceGesture.cancelDistance))
        return HStack(spacing: 8) {
            Circle().fill(.red).frame(width: 10, height: 10)
            Text(Message.clockText(session.elapsed))
                .font(.body.monospacedDigit())
            VoiceLevelMeter(levels: session.levels)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
            if !locked {
                HStack(spacing: 2) {
                    Image(systemName: "chevron.backward")
                    Text("Slide to cancel")
                }
                .font(.footnote)
                .foregroundStyle(session.state == .willCancel ? Color.red : Color.secondary)
                .opacity(1 - cancelProgress)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(locked ? Text("Recording locked") : Text("Recording"))
        .accessibilityValue(Text(Message.clockText(session.elapsed)))
        .accessibilityIdentifier("chat.voice.status")
    }

    private func previewControls(_ session: VoiceSession) -> some View {
        let playing = previewPlayer.isPlaying(Self.previewID)
        let progress = previewPlayer.playingMessageID == Self.previewID ? previewPlayer.progress : 0
        return HStack(spacing: 8) {
            Button {
                if let url = session.previewURL { previewPlayer.toggle(messageID: Self.previewID, url: url, isMine: true) }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 42, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing ? Text("Pause") : Text("Play recording"))
            .accessibilityIdentifier("chat.voice.play")
            ProgressView(value: progress)
                .accessibilityHidden(true)
            Text(Message.clockText(session.previewDuration))
                .font(.body.monospacedDigit())
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.voice.preview")
    }

    @ScaledMetric(relativeTo: .title3) private var micSize: CGFloat = 42

    @ViewBuilder
    private var micButton: some View {
        let state = session?.state ?? .idle
        let holding = state == .recording || state == .willLock || state == .willCancel
        let lockProgress = min(1, max(0, -(session?.dragOffset.dy ?? 0) / VoiceGesture.lockDistance))
        let icon = Image(systemName: holding ? "mic.fill" : "mic")
            .font(.title3)
            .foregroundStyle(Color.white)
            .frame(width: micSize, height: micSize)
            .background(Circle().fill(holding ? AppColor.danger : AppColor.accent))
            .scaleEffect(holding ? 1.25 : 1)
            .overlay(alignment: .top) {
                if holding {
                    Image(systemName: state == .willLock ? "lock.fill" : "lock")
                        .font(.footnote)
                        .padding(8)
                        .background(AppColor.bubbleIn, in: Circle())
                        .opacity(0.4 + 0.6 * lockProgress)
                        .offset(y: -(VoiceGesture.lockDistance + 14))
                        .accessibilityHidden(true)
                }
            }
        #if os(iOS)
        icon
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    // A GestureState goes back to false when the system cancels the touch (a permission alert,
                    // a call, the scene going inactive), which `onEnded` never reports.
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { value in
                        if !pressSent { pressSent = true; session?.press() }
                        session?.drag(dx: value.translation.width, dy: value.translation.height)
                    }
                    .onEnded { _ in
                        touchReleased = true
                        session?.release()
                    })
            .onChange(of: touching) { _, down in
                guard !down else { return }
                // Let `onEnded` of the same touch run first, then treat a touch that never released as interrupted.
                Task { @MainActor in
                    if !touchReleased { session?.touchEndedWithoutRelease() }
                    touchReleased = false
                    pressSent = false
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Record voice message")
            .accessibilityAddTraits(.isButton)
            // VoiceOver and Switch Control cannot hold or drag: activating starts a locked recording.
            .accessibilityAction { Task { await session?.activateAccessible() } }
            .accessibilityIdentifier("chat.composer.mic")
        #else
        // The Mac never uses hold: a click starts a locked recording.
        Button { Task { await session?.activateAccessible() } } label: { icon }
            .buttonStyle(.plain)
            .accessibilityLabel("Record voice message")
            .accessibilityIdentifier("chat.composer.mic")
        #endif
    }

    private func voiceStateChanged(from old: VoiceGesture.State?, to new: VoiceGesture.State?) {
        if new == .locked { AccessibilityNotification.Announcement(String(localized: "Recording locked")).post() }
        if old == .preview && new == .idle { previewPlayer.stop() }
        #if os(iOS)
        switch (old, new) {
        case (_, .recording?):
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case (_, .willCancel?), (_, .willLock?), (_, .locked?):
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case (.willCancel?, .idle?):
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        default: break
        }
        #endif
    }

    // MARK: - Importing

    #if os(iOS)
    private func cameraTapped() {
        if sendAttachment == nil { sendSample(.photo(bytes: 310_000)) } else { Task { await openCamera() } }
    }

    private func openCamera() async {
        switch await CameraPicker.requestAccess() {
        case .allowed: showCamera = true
        case .denied: cameraDenied = true
        }
    }
    #endif

    #if os(macOS)
    /// The "Couldn't add this file." alert, shown only when nothing else is presented: it waits for the preview
    /// sheet and the too-big alerts to go. A property of its own, so the body stays quick to type-check.
    private var couldntAddShown: Binding<Bool> {
        Binding(
            get: {
                guard couldntAdd, draftMedia.isEmpty else { return false }
                return !videoTooBig && !fileTooBig
            },
            set: { shown in
                if !shown { couldntAdd = false }
            }
        )
    }

    /// Files dropped on the conversation or pasted into the field: the same hand-off as Attach > Photo or File.
    /// Photos and videos open the preview; other files are sent as files. Anything over the size limit refuses the
    /// whole drop before a byte is copied. Only a live chat takes them, one batch at a time; the copying runs off the
    /// main thread behind a busy indicator.
    private func receive(_ dropped: [URL]) {
        guard sendAttachment != nil, editing == nil, !importing else {
            Self.discardStaged(dropped)
            return
        }
        let urls = dropped.filter { !$0.hasDirectoryPath }
        var items: [DropImport.Item] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            items.append(DropImport.Item(kind: DropImport.kind(forExtension: url.pathExtension), bytes: Self.fileSize(url)))
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let plan = DropImport.plan(items, limitBytes: attachmentLimit)
        if let big = plan.oversize {
            if big == .video { videoTooBig = true } else { fileTooBig = true }
            Self.discardStaged(dropped)
            return
        }
        let jobs = plan.media.map { ImportJob(url: urls[$0], isMedia: true, isVideo: items[$0].kind == .video) }
            + plan.files.map { ImportJob(url: urls[$0], isMedia: false, isVideo: false) }
        guard !jobs.isEmpty else {
            Self.discardStaged(dropped)
            return
        }
        importing = true
        let closeGuard = importGuard
        Task {
            let copies = await Task.detached { Self.copyAll(jobs) }.value
            if closeGuard.closed {
                // The chat closed while this ran: nothing is attached, and the copies and staged pictures are removed.
                for url in copies.compactMap(\.url) {
                    let folder = url.deletingLastPathComponent()
                    if MediaPathGuard.isInside(folder, directory: MediaPreview.stagingFolder) {
                        try? FileManager.default.removeItem(at: folder)
                    }
                }
                Self.discardStaged(dropped)
                importing = false
                return
            }
            var drafts: [DraftMedia] = []
            var failed = false
            for copy in copies {
                guard let url = copy.url else { failed = true; continue }
                if copy.isMedia {
                    drafts.append(draft(url, copy.isVideo ? .video : .photo))
                } else {
                    sendAttachment?(.file(url))
                }
            }
            // Pictures that had no file (pasted, or dragged from a web page) were staged by the reader; the copies replace them.
            Self.discardStaged(dropped)
            importing = false
            if failed { couldntAdd = true }
            showPreview(of: drafts)
        }
    }

    private struct ImportJob: Sendable {
        let url: URL
        let isMedia: Bool
        let isVideo: Bool
    }

    private struct ImportCopy: Sendable {
        let url: URL?
        let isMedia: Bool
        let isVideo: Bool
    }

    /// Copies each file into the staging folder (the same layout as `copyToTemp`), in order. Runs off the main thread.
    private nonisolated static func copyAll(_ jobs: [ImportJob]) -> [ImportCopy] {
        jobs.map { job in
            let scoped = job.url.startAccessingSecurityScopedResource()
            defer { if scoped { job.url.stopAccessingSecurityScopedResource() } }
            let dir = MediaPreview.stagingFolder.appendingPathComponent(UUID().uuidString.lowercased())
            let dest = dir.appendingPathComponent(job.url.lastPathComponent)
            var copied: URL?
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: job.url, to: dest)
                copied = dest
            } catch {}
            return ImportCopy(url: copied, isMedia: job.isMedia, isVideo: job.isVideo)
        }
    }

    /// Removes the files the reader wrote into the staging folder for a drop or paste that was not used.
    private static func discardStaged(_ urls: [URL]) {
        for url in urls where MediaPathGuard.isInside(url, directory: MediaPreview.stagingFolder) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    #endif

    private func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let copy = copyToTemp(url, name: url.lastPathComponent) else { return }
        sendAttachment?(.file(copy))
    }

    /// Loads what the person picked (photos and videos) into the staging folder and opens the preview. A video over
    /// the limit is refused here, before anything is kept.
    private func importPicked(_ items: [PhotosPickerItem]) async {
        var added: [DraftMedia] = []
        for item in items.prefix(SendPlan.maxItems) {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else { continue }
                let bytes = Self.fileSize(movie.url)
                if bytes > attachmentLimit {
                    try? FileManager.default.removeItem(at: movie.url)
                    videoTooBig = true
                    continue
                }
                added.append(DraftMedia(url: movie.url, kind: .video, bytes: bytes))
            } else {
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let folder = MediaPreview.stagingFolder
                let url = folder.appendingPathComponent("photo-\(UUID().uuidString.lowercased())")
                guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                      (try? data.write(to: url, options: .completeFileProtection)) != nil else { continue }
                added.append(DraftMedia(url: url, kind: .photo, bytes: Int64(data.count)))
            }
        }
        showPreview(of: added)
    }

    private func draft(_ url: URL, _ kind: PickedMedia.Kind) -> DraftMedia {
        DraftMedia(url: url, kind: kind, bytes: Self.fileSize(url))
    }

    private static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func showPreview(of items: [DraftMedia]) {
        guard !items.isEmpty else { return }
        if let big = items.first(where: { $0.kind == .video && $0.bytes > attachmentLimit }) {
            if let url = big.url { try? FileManager.default.removeItem(at: url) }
            videoTooBig = true
            return
        }
        draftMedia = items
    }

    /// Send on the preview: the plan was accepted there, so the items go to the engine in order with the caption.
    private func sendDraft(caption: String) {
        let items = draftMedia.map { OutgoingMedia(url: $0.url ?? URL(fileURLWithPath: "/sample/Photo.jpg"), kind: $0.kind == .video ? .video : .photo, deleteAfterStaging: $0.url != nil) }
        draftMedia = []
        sendMedia?(items, caption)
    }

    /// Cancel on the preview: the picked copies are removed.
    private func discardDraft() {
        for item in draftMedia {
            if let url = item.url, MediaPathGuard.isInside(url, directory: MediaPreview.stagingFolder) { try? FileManager.default.removeItem(at: url) }
        }
        draftMedia = []
    }

    private func copyToTemp(_ url: URL, name: String) -> URL? {
        let dir = MediaPreview.stagingFolder.appendingPathComponent(UUID().uuidString.lowercased())
        let dest = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: dest)
            return dest
        } catch { return nil }
    }
}
