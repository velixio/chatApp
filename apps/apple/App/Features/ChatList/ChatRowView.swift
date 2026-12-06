import AppCore
import SwiftUI

struct ChatRowView: View {
    let chat: Chat
    let name: String
    /// The other person is typing: "typing…" takes the place of the preview.
    var isTyping = false
    /// A group's own typing line ("Ana is typing…"); `nil` gives "typing…".
    var typingText: String?
    /// The name in front of a group's last message ("You", or a member's name); `nil` for none.
    var previewSender: String?
    /// My own account ID: a status tick shows in front of the preview when the last message is mine.
    var myID: String?
    #if os(macOS)
    private static let avatarSize: CGFloat = 48
    #else
    private static let avatarSize: CGFloat = 52
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledAvatar: CGFloat = 52
    /// The photo grows a little with the text size (at most 72) so it keeps pace with the rows.
    private var avatarSize: CGFloat { min(max(Self.avatarSize, scaledAvatar * Self.avatarSize / 52), 72) }
    @Environment(\.colorScheme) private var colorScheme

    private var time: String { chat.lastMessage.map { TimeLabel.format($0.sentAt) } ?? "" }
    private var preview: String { chat.lastMessage?.previewText ?? "" }
    private var draftLine: String? { ChatListOrder.draftPreview(chat.draft) }
    private var unreadAccent: Bool { chat.unreadCount > 0 && !chat.muted }
    private var ownStatus: DeliveryStatus? {
        guard let myID, let last = chat.lastMessage, last.senderID == myID else { return nil }
        return last.status
    }

    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            Avatar(name: name, colorKey: chat.contactID ?? chat.id, size: avatarSize)
            VStack(alignment: .leading, spacing: 3) {
                if typeSize.isAccessibilitySize {
                    Text(name)
                        .font(.headline.weight(.semibold))
                        .lineLimit(2)
                    previewLine
                    HStack(spacing: 8) {
                        timeLabel
                        Spacer(minLength: 6)
                        indicators
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(name)
                            .font(.headline.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        timeLabel
                    }
                    HStack(alignment: .center, spacing: 4) {
                        previewLine
                        Spacer(minLength: 6)
                        indicators
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 72)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var timeLabel: some View {
        Text(time)
            .font(.caption)
            .foregroundStyle(unreadAccent ? AppColor.accent : AppColor.textSecondary)
            .fixedSize()
    }

    @ViewBuilder private var previewLine: some View {
        HStack(alignment: .center, spacing: 4) {
            if isTyping {
                Group {
                    if let typingText { Text(verbatim: typingText) } else { Text("typing…") }
                }
                .font(.subheadline).foregroundStyle(AppColor.accent)
                .lineLimit(1)
            } else if let draftLine {
                HStack(spacing: 4) {
                    Text("Draft:").foregroundStyle(AppColor.danger)
                    Text(draftLine).foregroundStyle(AppColor.textSecondary)
                }
                .font(.subheadline)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            } else {
                if let ownStatus { DeliveryTick(status: ownStatus) }
                PreviewText(message: chat.lastMessage, sender: previewSender)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
        }
        .motion(Motion.standard, value: isTyping)
    }

    private var indicators: some View {
        HStack(spacing: 6) {
            if chat.muted {
                Image(systemName: "bell.slash.fill").font(.caption)
            }
            if chat.pinnedAt != nil {
                Image(systemName: "pin.fill").font(.caption)
            }
            if chat.unreadCount > 0 {
                Text("\(chat.unreadCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(colorScheme == .dark ? Color(hex: 0x06231A) : Color.white)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Capsule().fill(chat.muted ? AppColor.textSecondary : AppColor.accent))
                    .fixedSize()
                    .contentTransition(.numericText())
                    .transition(Motion.pop)
            }
        }
        .motion(Motion.spring, value: chat.unreadCount)
        .foregroundStyle(AppColor.textSecondary)
    }

    private var accessibilityText: Text {
        var parts = [name]
        if chat.pinnedAt != nil { parts.append(String(localized: "Pinned")) }
        if chat.muted { parts.append(String(localized: "Muted")) }
        if isTyping { parts.append(typingText ?? String(localized: "typing…")) } else if let draftLine { parts.append(String(localized: "Draft:") + " " + draftLine) } else {
            parts.append(chat.lastMessage?.fromBlockedSender == true ? String(localized: "Message from a blocked contact")
                         : previewSender.map { String(localized: "\($0):") + " " + preview } ?? preview)
        }
        parts.append(time)
        if chat.unreadCount > 0 { parts.append(String(localized: "\(chat.unreadCount) unread")) }
        return Text(parts.filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

/// The status tick in front of a chat's preview when the last message is mine: a clock while sending, one tick sent,
/// two ticks delivered, two blue ticks read, a red mark when it failed. Hidden from VoiceOver (the row reads it).
private struct DeliveryTick: View {
    let status: DeliveryStatus

    var body: some View {
        Group {
            switch status {
            case .sending:
                Image(systemName: "clock")
            case .sent:
                Image(systemName: "checkmark")
            case .delivered, .read:
                ZStack {
                    Image(systemName: "checkmark").offset(x: -3)
                    Image(systemName: "checkmark").offset(x: 3)
                }
                .frame(width: 20)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .motion(Motion.quick, value: status)
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch status {
        case .read: AppColor.tickRead
        case .failed: AppColor.danger
        default: AppColor.textSecondary
        }
    }
}

/// Last-message preview with an SF Symbol for voice, media, files, and calls.
struct PreviewText: View {
    let message: Message?
    /// A group chat's sender name, shown before the text ("Ana: Lunch?"); `nil` for none.
    var sender: String?

    var body: some View {
        Group {
            if message?.fromBlockedSender == true {
                // Nothing of a blocked member's message shows in the list.
                Text("Message from a blocked contact")
            } else if case .system(let event)? = message?.content {
                HStack(spacing: 4) {
                    if let sender { Text("\(sender):") }
                    SystemEventText(event: event)
                }
            } else {
                // One run of text, so the sender's name never separates from the words and wraps with them.
                inlineText.readingDirection(of: message?.previewText ?? "")
            }
        }
        .font(.subheadline)
        .foregroundStyle(AppColor.textSecondary)
    }

    private var inlineText: Text {
        var out = Text(verbatim: "")
        if let sender { out = out + Text("\(sender): ") }
        if let symbol {
            out = out + Text(Image(systemName: symbol.name)).foregroundColor(symbol.color) + Text(verbatim: " ")
        }
        return out + previewLabel
    }

    /// Localized text for the content kinds that carry fixed wording; everything else uses `previewText`.
    private var previewLabel: Text {
        switch message?.content {
        case .deleted: Text("This message was deleted").italic()
        case .unsupported: Text("Update \(AppBrand.name) to see this message")
        default: Text(message?.previewText ?? "")
        }
    }

    private var symbol: (name: String, color: Color)? {
        switch message?.content {
        case .voice: ("mic.fill", AppColor.textSecondary)
        case .poll: ("chart.bar", AppColor.textSecondary)
        case .photo: ("camera.fill", AppColor.textSecondary)
        case .file: ("doc.fill", AppColor.textSecondary)
        case .call(.missedAudio), .call(.missedVideo): ("phone.arrow.down.left", AppColor.danger)
        case .call(.audio): ("phone.fill", AppColor.textSecondary)
        case .call(.video): ("video.fill", AppColor.textSecondary)
        case .text, .deleted, .unsupported, .system, nil: nil
        }
    }
}
