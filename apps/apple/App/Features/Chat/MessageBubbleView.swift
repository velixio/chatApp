import AppCore
import SwiftUI

/// A message bubble's outline: rounded, with a small tail at the top corner on the first bubble of a run.
/// The tail points out of the frame by a few points (rows have a 10 pt margin). `tailOnRight` is absolute, not leading/trailing.
struct BubbleShape: Shape {
    var tail: Bool
    var tailOnRight: Bool
    var radius: CGFloat = 17

    func path(in rect: CGRect) -> Path {
        let body = RoundedRectangle(cornerRadius: min(radius, rect.height / 2), style: .continuous).path(in: rect)
        guard tail else { return body }
        // A squared corner and a small triangle beside it.
        var extra = Path()
        if tailOnRight {
            extra.addRect(CGRect(x: rect.maxX - 10, y: rect.minY, width: 10, height: 10))
            extra.move(to: CGPoint(x: rect.maxX - 1, y: rect.minY))
            extra.addLine(to: CGPoint(x: rect.maxX + 6, y: rect.minY))
            extra.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.minY + 10))
            extra.closeSubpath()
        } else {
            extra.addRect(CGRect(x: rect.minX, y: rect.minY, width: 10, height: 10))
            extra.move(to: CGPoint(x: rect.minX + 1, y: rect.minY))
            extra.addLine(to: CGPoint(x: rect.minX - 6, y: rect.minY))
            extra.addLine(to: CGPoint(x: rect.minX + 1, y: rect.minY + 10))
            extra.closeSubpath()
        }
        return body.union(extra)
    }
}

/// Gives its one child at most `fraction` of the width offered and puts it at the left or right edge.
private struct BubbleWidthLimit: Layout {
    let fraction: CGFloat
    let onRight: Bool
    /// The message, for the debug trace of layout calls (`ChatDebug`).
    var traceID: String = ""

    /// The child's size for an offered width. The height proposal is never passed on: a bubble's height follows from
    /// its width alone, so `sizeThatFits` (nil or 32.3 high) and `placeSubviews` always agree. A zero width (the
    /// stack's minimum-size probe) would wrap a text one letter to a line, so it is measured at the ideal width
    /// instead and keeps the one-line height.
    private func measure(_ child: LayoutSubview, width: CGFloat?) -> CGSize {
        child.sizeThatFits(childProposal(width: width))
    }

    /// The one proposal the child is ever given, for measuring and for placing, so both always give one answer.
    private func childProposal(width: CGFloat?) -> ProposedViewSize {
        guard let width, width.isFinite, width > 0 else { return .unspecified }
        return ProposedViewSize(width: width * fraction, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = measure(child, width: proposal.width)
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let answer = CGSize(width: offered ?? size.width, height: size.height)
        ChatDebug.layout(.layoutSize, id: traceID, offered: proposal, answer: answer)
        return answer
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = measure(child, width: bounds.width)
        ChatDebug.layout(.layoutPlace, id: traceID, offered: ProposedViewSize(width: bounds.width, height: nil), answer: size)
        let x = onRight ? bounds.maxX - size.width : bounds.minX
        // The same proposal as the measure: re-offering the measured width (or height) could lay a text out
        // again with another wrap, so the row's height would differ from what was answered.
        child.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: childProposal(width: bounds.width))
    }
}

struct MessageBubbleView: View {
    let message: Message
    let isMine: Bool
    let reply: Message?
    let replySenderName: (String) -> String
    /// What the photo, file or voice message shows (from `message.media`).
    let mediaState: MediaBubbleState
    let download: () -> Void
    /// Opens a downloaded photo or file: the file, its received name (nil for photos) and whether it is a photo.
    var openMedia: (URL, String?, Bool) -> Void = { _, _, _ in }
    /// Stops an upload that is still running and removes its message.
    var cancelUpload: () -> Void = {}
    var voice: VoicePlayer?
    /// False with sample data: there is nothing to fetch, so the bubble shows a plain placeholder, not a Download button.
    var canDownload = true
    /// Sends a message that is marked "Not sent" again.
    var retry: () -> Void = {}
    /// Context menu items for this message, from `MessageActions.available`.
    var actions: [MessageAction] = []
    var perform: (MessageAction) -> Void = { _ in }
    var react: (String) -> Void = { _ in }
    /// My account ID, to find my own answer in a poll.
    var myID = ""
    /// Sets my answer to this message's poll.
    var votePoll: ([String]) -> Void = { _ in }
    /// Briefly true after a jump to this message.
    var isHighlighted = false
    /// Jumps to the quoted message.
    var quoteTapped: () -> Void = {}
    /// A group chat: the sender's name, when this bubble starts a run of incoming bubbles. It shows above the bubble.
    var senderName: String?
    /// A group chat, incoming message: the sender's name for the avatar beside the last bubble of a run.
    var groupAvatarName: String?
    /// A group chat, my message: opens Message info.
    var showInfo: (() -> Void)?
    /// Where this bubble sits in a run from one sender: joined bubbles sit closer and only the first keeps the tail.
    var run = BubbleRun(joinsAbove: false, joinsBelow: false)
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    /// A blocked member's message is collapsed until the person shows it (this device, this screen only).
    @State private var revealed = false
    #if os(macOS)
    /// The Mac pointer is over the bubble.
    @State private var hovered = false
    #endif

    private static let avatarSize: CGFloat = 28

    /// Bubbles take at most this much of the row: 80% on iPhone, 65% on the Mac.
    private var widthFraction: CGFloat {
        #if os(macOS)
        0.65
        #else
        0.8
        #endif
    }

    /// The bubble sits at the right edge (mine in left-to-right text, theirs in right-to-left).
    private var onRight: Bool { isMine != (layoutDirection == .rightToLeft) }

    var body: some View {
        if case .system(let event) = message.content {
            SystemEventText(event: event)
                .font(.footnote)
                .foregroundStyle(AppColor.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(AppColor.bubbleIn, in: Capsule())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if let senderName, !isMine { senderHeader(senderName) }
                HStack(alignment: .bottom, spacing: 6) {
                    if !isMine, groupAvatarName != nil { avatarSlot }
                    BubbleWidthLimit(fraction: widthFraction, onRight: onRight, traceID: message.id) {
                        if message.fromBlockedSender, !isMine, !revealed { collapsedBubble } else { bubbleColumn }
                    }
                }
            }
            .arrival(sentAt: message.sentAt, fromMe: isMine)
        }
    }

    /// The avatar beside the last bubble of a run; the other bubbles keep the space so the column lines up.
    @ViewBuilder
    private var avatarSlot: some View {
        if !run.joinsBelow, let name = groupAvatarName {
            Avatar(name: name, colorKey: message.senderID, size: Self.avatarSize)
        } else {
            Color.clear.frame(width: Self.avatarSize, height: Self.avatarSize).accessibilityHidden(true)
        }
    }

    /// The coloured name above the first bubble of a run (group chats).
    private func senderHeader(_ name: String) -> some View {
        Text(name).font(.caption.weight(.semibold))
            .foregroundStyle(Color.avatarTile(for: message.senderID, dark: colorScheme == .dark)).lineLimit(1)
            .padding(.leading, 12 + (groupAvatarName != nil ? Self.avatarSize + 6 : 0))
            .padding(.top, 2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat.sender.\(message.id)")
    }

    /// What a blocked member's message shows: nothing of it, and a control to show it.
    private var collapsedBubble: some View {
        HStack(spacing: 8) {
            Text("Message from a blocked contact").font(.footnote).foregroundStyle(AppColor.textSecondary)
            Button("Show") { revealed = true }
                .buttonStyle(.borderless)
                .font(.footnote.weight(.semibold))
                .accessibilityLabel(Text("Show message"))
                .accessibilityIdentifier("chat.blocked.show.\(message.id)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppColor.bubbleIn, in: bubbleShape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.blocked.\(message.id)")
    }

    // MARK: - Layout of one bubble

    private var hasCaption: Bool { !(message.caption ?? "").isEmpty }
    private var hasQuote: Bool { reply != nil || message.replyToID != nil }

    /// A photo or a video: the picture fills the bubble edge to edge.
    private var isVisualMedia: Bool {
        switch message.content {
        case .photo: true
        case .file(let name, _): ChatMedia.isVideo(name: MediaFileName.clean(name))
        default: false
        }
    }

    /// True when the time and ticks are drawn by the content itself (on the last text line or over the picture).
    private var metaInContent: Bool {
        let settled = message.status != .failed && message.status != .sending
        switch message.content {
        case .text: return message.linkPreview == nil && settled
        case .deleted: return true
        case .photo, .file: return isVisualMedia || (hasCaption && settled)
        default: return false
        }
    }

    private var isDeleted: Bool {
        if case .deleted = message.content { return true }
        return false
    }

    #if os(macOS)
    /// The pointer is over the bubble: React and Reply buttons, then a menu with the same actions as the context menu.
    @ViewBuilder private var hoverMenu: some View {
        if hovered, !isDeleted, !actions.isEmpty {
            HStack(spacing: 2) {
                if actions.contains(.react) {
                    Menu {
                        ForEach(MessageActions.reactionEmoji, id: \.self) { emoji in
                            Button(emoji) { react(emoji) }
                                .accessibilityLabel(Text("React \(emoji)"))
                        }
                    } label: {
                        Image(systemName: "face.smiling").foregroundStyle(AppColor.textSecondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(Text("React"))
                    .accessibilityIdentifier("chat.hoverReact.\(message.id)")
                }
                if actions.contains(.reply) {
                    Button { perform(.reply) } label: {
                        Image(systemName: "arrowshape.turn.up.left").foregroundStyle(AppColor.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Reply"))
                    .accessibilityIdentifier("chat.hoverReply.\(message.id)")
                }
                Menu { menu } label: {
                    Image(systemName: "chevron.down.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(AppColor.textSecondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("Message actions"))
                .accessibilityIdentifier("chat.hoverMenu.\(message.id)")
            }
            .font(.body)
            .padding(3)
            .transition(.opacity)
        }
    }
    #endif

    private var bubbleShape: BubbleShape {
        BubbleShape(tail: !run.joinsAbove, tailOnRight: onRight)
    }

    private var bubbleColumn: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 0) {
            bubbleBody
            if !message.reactions.isEmpty {
                reactionPills
                    .padding(.top, -8)
                    .padding(.horizontal, 8)
            }
        }
    }

    private var bubbleBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            if hasQuote {
                quote.padding(isVisualMedia ? 6 : 0)
            }
            content
            if !metaInContent {
                MetaLine(message: message, isMine: isMine, onMedia: false, retry: retry)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(isVisualMedia ? EdgeInsets() : EdgeInsets(top: 7, leading: 10, bottom: 5, trailing: 10))
        .foregroundStyle(Color.primary)
        .background(isMine ? AppColor.bubbleOut : AppColor.bubbleIn, in: bubbleShape)
        .overlay {
            bubbleShape.stroke(AppColor.accent, lineWidth: 3).opacity(isHighlighted ? 1 : 0)
        }
        .motion(Motion.standard, value: isHighlighted)
        // A message deleted for everyone shrinks to the "deleted" bubble instead of jumping.
        .motion(Motion.standard, value: isDeleted)
        .contentShape(bubbleShape)
        #if os(macOS)
        .overlay(alignment: onRight ? .topLeading : .topTrailing) { hoverMenu }
        .onHover { hovered = $0 }
        .motion(Motion.quick, value: hovered)
        #endif
        .contextMenu { menu }
        .swipeToReply(enabled: actions.contains(.reply)) { perform(.reply) }
    }

    /// Reactions as pills attached under the bubble: one per emoji, with a count when several people used it.
    private var reactionPills: some View {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for emoji in message.reactions {
            if counts[emoji] == nil { order.append(emoji) }
            counts[emoji, default: 0] += 1
        }
        return HStack(spacing: 4) {
            ForEach(order, id: \.self) { emoji in
                let count = counts[emoji] ?? 1
                Text(verbatim: count > 1 ? "\(emoji) \(count)" : emoji)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(AppColor.surfaceRaised, in: Capsule())
                    .overlay(Capsule().stroke(AppColor.chatWallpaper, lineWidth: 2))
                    .contentTransition(.numericText())
                    .transition(Motion.pop)
                    .accessibilityLabel(Text("Reaction \(emoji)"))
            }
        }
        .motion(Motion.spring, value: message.reactions)
    }

    /// Detected links, underlined so they look like links on both bubble colours.
    private static func underlinedLinks(_ text: String) -> AttributedString {
        // Formatting is display only: `MessageFormat` styles the spans and keeps links outside monospace.
        var attributed = MessageFormat.attributed(text)
        for run in attributed.runs where run.link != nil {
            attributed[run.range].swiftUI.underlineStyle = .single
        }
        return attributed
    }

    /// The quoted message; tapping it jumps to the original. When the original is not loaded the quote still shows.
    private var quote: some View {
        Button(action: quoteTapped) {
            VStack(alignment: .leading, spacing: 1) {
                    if let reply {
                        Text(replySenderName(reply.senderID)).font(.caption.weight(.semibold)).foregroundStyle(AppColor.accent)
                        Text(reply.previewText).font(.caption).foregroundStyle(AppColor.textSecondary).lineLimit(2)
                    } else {
                        Text("Earlier message").font(.caption.weight(.semibold)).foregroundStyle(AppColor.accent)
                        // Keeps the height of a loaded quote's one-line preview, so loading the original later moves nothing.
                        Text(verbatim: "\u{00A0}").font(.caption).accessibilityHidden(true)
                    }
                }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.07))
            .overlay(alignment: .leading) { Rectangle().fill(AppColor.accent).frame(width: 4) }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the original message")
        .accessibilityIdentifier("chat.quote.\(message.id)")
    }

    @ViewBuilder
    private var menu: some View {
        if actions.contains(.react) {
            ControlGroup {
                ForEach(MessageActions.reactionEmoji, id: \.self) { emoji in
                    Button(emoji) { react(emoji) }
                        .accessibilityLabel(Text("React \(emoji)"))
                }
            }
            .controlGroupStyle(.palette)
        }
        if actions.contains(.reply) {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { perform(.reply) }
        }
        if actions.contains(.copy) {
            Button("Copy", systemImage: "doc.on.doc") { perform(.copy) }
        }
        if actions.contains(.forward) {
            Button("Forward", systemImage: "arrowshape.turn.up.right") { perform(.forward) }
        }
        if actions.contains(.edit) {
            Button("Edit", systemImage: "pencil") { perform(.edit) }
        }
        if let showInfo {
            Button("Message info", systemImage: "info.circle", action: showInfo)
        }
        if actions.contains(.delete) {
            Button("Delete", systemImage: "trash", role: .destructive) { perform(.delete) }
        }
    }

    // MARK: - Content

    /// A text with the time and ticks on its last line: a transparent gap as wide as the meta is appended to the
    /// text, and the meta is drawn over it at the bottom trailing corner. It wraps to its own line only when the last
    /// line is full.
    private func textWithMeta(_ text: AttributedString) -> some View {
        // The gap is set in the meta's own font and holds the same words, so the time never covers the text.
        var filler = "\u{00A0}\u{00A0}"
        if message.editedAt != nil { filler += "edited\u{00A0}" }
        if message.disappears { filler += "\u{00A0}\u{00A0}\u{00A0}" }
        filler += message.sentAt.formatted(.dateTime.hour().minute())
        if isMine { filler += "\u{00A0}\u{2713}\u{2713}" }
        var spacer = AttributedString(filler)
        spacer.swiftUI.font = .caption2
        spacer.swiftUI.foregroundColor = Color.clear
        return Text(text + spacer)
            .font(.body)
            .tint(AppColor.accent)
            // VoiceOver and UI tests get exactly the message text, not the filler that makes room for the time.
            .accessibilityLabel(Text(verbatim: String(text.characters)))
            .overlay(alignment: .bottomTrailing) {
                MetaLine(message: message, isMine: isMine, onMedia: false, retry: retry)
            }
            .readingDirection(of: String(text.characters))
    }

    /// "This message was deleted", italic and grey, so the bubble is as wide as the words and the time sits on the same line.
    private static var deletedText: AttributedString {
        var text = AttributedString(String(localized: "This message was deleted"))
        text.swiftUI.font = .body.italic()
        text.swiftUI.foregroundColor = AppColor.textSecondary
        return text
    }

    /// The caption of a photo or file, formatted like a text, with the meta when this bubble draws it inline.
    @ViewBuilder
    private var captionText: some View {
        if let caption = message.caption, !caption.isEmpty {
            Group {
                if metaInContent {
                    textWithMeta(Self.underlinedLinks(caption))
                } else {
                    Text(Self.underlinedLinks(caption)).font(.body).tint(AppColor.accent)
                }
            }
            .accessibilityIdentifier("chat.caption.\(message.id)")
        }
    }

    /// A picture edge to edge: the time sits on a dark gradient in its corner unless a caption carries it.
    private func visualBlock<Media: View>(_ media: Media) -> some View {
        let topRadius: CGFloat = hasQuote ? 6 : 17
        let bottomRadius: CGFloat = hasCaption ? 0 : 17
        return VStack(alignment: .leading, spacing: 0) {
            media
                .overlay(alignment: .bottom) {
                    if !hasCaption {
                        LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 40)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !hasCaption {
                        MetaLine(message: message, isMine: isMine, onMedia: true, retry: retry)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 5)
                    }
                }
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: topRadius, bottomLeadingRadius: bottomRadius,
                                                  bottomTrailingRadius: bottomRadius, topTrailingRadius: topRadius))
            if hasCaption {
                captionText
                    .padding(EdgeInsets(top: 6, leading: 10, bottom: 5, trailing: 10))
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch message.content {
        case .text(let text):
            VStack(alignment: .leading, spacing: 6) {
                if metaInContent {
                    textWithMeta(Self.underlinedLinks(text))
                } else {
                    Text(Self.underlinedLinks(text)).font(.body).tint(AppColor.accent)
                }
                if let card = message.linkPreview { LinkPreviewCardView(card: card, isMine: isMine) }
            }
        case .voice(let duration):
            VoiceMessageView(messageID: message.id, duration: duration, isMine: isMine, state: mediaState, player: voice,
                             canDownload: canDownload, download: download)
        case .photo(let bytes):
            visualBlock(
                MediaBubbleView(isPhoto: true, uploadProgress: isMine ? message.uploadProgress : nil, cancelUpload: cancelUpload,
                                name: nil, bytes: bytes, state: mediaState, messageID: message.id,
                                canDownload: canDownload, download: download, open: { openMedia($0, nil, true) }))
        case .file(let name, let bytes):
            let cleaned = MediaFileName.clean(name)
            let media = MediaBubbleView(isPhoto: false, isVideo: ChatMedia.isVideo(name: cleaned),
                                        uploadProgress: isMine ? message.uploadProgress : nil, cancelUpload: cancelUpload,
                                        name: cleaned, bytes: bytes, state: mediaState, messageID: message.id,
                                        canDownload: canDownload, download: download, open: { openMedia($0, cleaned, false) })
            if isVisualMedia {
                visualBlock(media)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    media
                    captionText
                }
            }
        case .poll(let poll):
            PollBubbleView(messageID: message.id, content: poll, isMine: isMine, myID: myID, name: replySenderName, vote: votePoll)
        case .call:
            Label(message.previewText, systemImage: "phone")
        case .deleted:
            textWithMeta(Self.deletedText)
        case .unsupported:
            Text("Update \(AppBrand.name) to see this message").font(.body)
        case .system:
            EmptyView()
        }
    }
}

/// The chat line for a device or safety change. Wording lives in the String Catalog.
struct SystemEventText: View {
    let event: SystemEvent

    var body: some View {
        switch event {
        case .deviceAdded(let name?): Text("\(name) added a new device")
        case .deviceAdded(nil): Text("You added a new device")
        case .deviceRemoved(let name?): Text("\(name) removed a device")
        case .deviceRemoved(nil): Text("You removed a device")
        case .safetyNumberChanged: Text("Safety number changed")
        case .messagesPaused: Text("Messages paused. See chat info.")
        case .timer: TimerLineText(event: event)
        case .addedYou(let name?): Text("\(name) added you")
        case .addedYou(nil): Text("You were added")
        case .group(let line): GroupLineText(line: line)
        }
    }
}

/// "%@ added %@", "You were removed" and the other lines about a group's people, name and photo.
struct GroupLineText: View {
    let line: GroupSystemLine

    var body: some View {
        switch line {
        case .added(let by?, let who): Text("\(by) added \(who)")
        case .added(nil, let who): Text("\(who) was added")
        case .removed(let by?, let who): Text("\(by) removed \(who)")
        case .removed(nil, let who): Text("\(who) was removed")
        case .left(let who): Text("\(who) left")
        case .youWereRemoved: Text("You were removed")
        case .madeAdmin(let who): Text("\(who) is now an admin")
        case .noLongerAdmin(let who): Text("\(who) is no longer an admin")
        case .nameChanged(let by?, let name): Text("\(by) changed the group name to “\(name)”")
        case .nameChanged(nil, let name): Text("The group name was changed to “\(name)”")
        case .photoChanged(let by?): Text("\(by) changed the group photo")
        case .photoChanged(nil): Text("The group photo was changed")
        case .youAdded(let who): Text("You added \(who)")
        case .youRemoved(let who): Text("You removed \(who)")
        case .youLeft: Text("You left")
        case .youChangedName(let name): Text("You changed the group name to “\(name)”")
        case .youChangedPhoto: Text("You changed the group photo")
        }
    }
}

/// "You set messages to disappear after 7 days", "Ana set …", or "… turned off disappearing messages".
/// Each duration is its own catalog string so every language can word the plural itself.
struct TimerLineText: View {
    let event: SystemEvent

    var body: some View {
        if let line = event.timerLine {
            if let name = line.name { other(line.choice, name) } else { own(line.choice) }
        } else {
            Text(verbatim: event.text)
        }
    }

    @ViewBuilder
    private func own(_ choice: TimerChoice) -> some View {
        switch choice {
        case .off: Text("You turned off disappearing messages")
        case .day: Text("You set messages to disappear after 1 day")
        case .week: Text("You set messages to disappear after 7 days")
        case .quarter: Text("You set messages to disappear after 90 days")
        }
    }

    @ViewBuilder
    private func other(_ choice: TimerChoice, _ name: String) -> some View {
        switch choice {
        case .off: Text("\(name) turned off disappearing messages")
        case .day: Text("\(name) set messages to disappear after 1 day")
        case .week: Text("\(name) set messages to disappear after 7 days")
        case .quarter: Text("\(name) set messages to disappear after 90 days")
        }
    }
}

/// Time, "Edited", the disappearing timer and the ticks of one message, in caption size.
private struct MetaLine: View {
    let message: Message
    let isMine: Bool
    /// Drawn over a picture: white on the dark gradient.
    let onMedia: Bool
    let retry: () -> Void

    private var ink: Color { onMedia ? .white : AppColor.textSecondary }

    var body: some View {
        HStack(spacing: 3) {
            if isMine, message.status == .failed {
                Label(failedText, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(AppColor.danger)
                    .accessibilityIdentifier("chat.failed.\(message.id)")
                Button("Try again", action: retry)
                    .buttonStyle(.borderless)
                    .underline()
                    .accessibilityLabel(Text("Try again"))
                    .accessibilityHint(Text("Sends this message again"))
                    .accessibilityIdentifier("chat.retry.\(message.id)")
            }
            if isMine, message.status == .sending { Text("Sending…") }
            if message.editedAt != nil { Text("edited") }
            if message.disappears {
                Image(systemName: "timer")
                    .accessibilityLabel(Text("Disappearing message"))
                    .accessibilityIdentifier("chat.timer.\(message.id)")
            }
            Text(message.sentAt, format: .dateTime.hour().minute())
            if isMine, message.status != .failed {
                statusMark
                    .transition(.opacity)
                    .motion(Motion.quick, value: message.status)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(statusLabel)
            }
        }
        .font(.caption2)
        .foregroundStyle(ink)
        .fixedSize()
    }

    /// "Not sent", or why a failed attachment will not go as it is.
    private var failedText: LocalizedStringKey {
        guard message.sendFailure == .tooBig else { return "Not sent" }
        if case .file(let name, _) = message.content, ChatMedia.isVideo(name: name) { return "This video is too big to send." }
        return "This file is too big to send."
    }

    /// Sent: one check. Delivered: two checks. Read: two checks in the read colour (spec 6.2).
    @ViewBuilder
    private var statusMark: some View {
        switch message.status {
        case .sending:
            Image(systemName: "clock")
        case .sent, .failed:
            Image(systemName: "checkmark")
        case .delivered:
            HStack(spacing: -7) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
        case .read:
            HStack(spacing: -7) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
            .fontWeight(.semibold)
            .foregroundStyle(AppColor.tickRead)
        }
    }

    private var statusLabel: Text {
        switch message.status {
        case .sending: Text("Sending…")
        case .sent: Text("Sent")
        case .delivered: Text("Delivered")
        case .read: Text("Read")
        case .failed: Text("Not sent")
        }
    }
}

extension Message {
    /// "0:14"
    static func clockText(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return "\(s / 60):" + (s % 60 < 10 ? "0" : "") + "\(s % 60)"
    }
}

/// A message that was sent a moment ago rises into place when its row first appears: a sent one starts 12 pt
/// lower at 98% size, an incoming one 8 pt lower. It only moves drawing (opacity, offset, scale), never layout,
/// and an older message that scrolls into view stays still. Off under UI tests; Reduce Motion gets a fade only.
private struct ArrivalRise: ViewModifier {
    let fromMe: Bool
    @State private var risen: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(sentAt: Date, fromMe: Bool) {
        self.fromMe = fromMe
        let fresh = !Motion.isUITesting && abs(Date().timeIntervalSince(sentAt)) < 2
        _risen = State(initialValue: !fresh)
    }

    func body(content: Content) -> some View {
        content
            .opacity(risen ? 1 : 0)
            .offset(y: risen || reduceMotion ? 0 : (fromMe ? 12 : 8))
            .scaleEffect(risen || reduceMotion || !fromMe ? 1 : 0.98)
            .onAppear {
                guard !risen else { return }
                withAnimation(Motion.standard) { risen = true }
            }
    }
}

private extension View {
    func arrival(sentAt: Date, fromMe: Bool) -> some View {
        modifier(ArrivalRise(sentAt: sentAt, fromMe: fromMe))
    }
}
