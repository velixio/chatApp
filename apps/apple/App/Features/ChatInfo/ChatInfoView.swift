import AppCore
import SwiftUI

/// The only place that shows a chat's encryption type (UI design §5).
struct ChatInfoView: View {
    let chatID: String
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingVerify = false
    @State private var confirmBlock = false
    @State private var confirmReport = false

    private var chat: Chat? { model.chat(id: chatID) }
    private var contact: Contact? { chat.flatMap { model.contact(id: $0.contactID) } }

    var body: some View {
        Group {
            if ChatID.isGroup(chatID) {
                GroupInfoView(chatID: chatID, model: model)
            } else {
                directBody
            }
        }
        .inspectorWidth()
    }

    private var directBody: some View {
        Form {
            if let chat, let contact {
                Section {
                    VStack(spacing: 8) {
                        Avatar(name: contact.displayName, colorKey: contact.id, size: 96)
                            .opensProfilePhoto(model.profilePhoto(for: contact.id), name: contact.displayName, identifier: "chatinfo.photo",
                                           full: model.fullPhotoAccess(for: contact.id))
                        Text(contact.displayName).font(.title.weight(.semibold)).multilineTextAlignment(.center)
                        if let handle = contact.handle {
                            Text(verbatim: handle).foregroundStyle(AppColor.textSecondary)
                        }
                        HStack(spacing: 10) {
                            action("Audio", "phone") { model.startCall(contactID: contact.id, video: false) }
                            action("Video", "video") { model.startCall(contactID: contact.id, video: true) }
                            action(chat.muted ? "Unmute" : "Mute", chat.muted ? "bell.slash.fill" : "bell.slash") {
                                model.setMuted(chatID, !chat.muted)
                            }
                            .accessibilityIdentifier("chatinfo.mute")
                            action("Search", "magnifyingglass") {
                                // Back to the chat, which opens its own search field.
                                model.chatSearchRequest = chatID
                                dismiss()
                            }
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    NavigationLink {
                        MediaGalleryView(chatID: chatID, model: model)
                    } label: {
                        LabeledContent("Media and files", value: "\(mediaCount(chat))")
                    }
                    .accessibilityIdentifier("chatinfo.media")
                    Toggle(isOn: Binding(get: { chat.muted }, set: { model.setMuted(chatID, $0) })) {
                        Label("Mute", systemImage: "bell.slash")
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("chatinfo.mutetoggle")
                    DisappearingMessagesRow(chatID: chatID, model: model)
                }

                Section {
                    if chat.modeMismatch {
                        // Sending is paused; this replaces the encryption line (Messaging Design 18).
                        Label("Sending paused: the server changed this chat's settings.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppColor.danger)
                            .accessibilityIdentifier("chatinfo.mismatch")
                    } else {
                        Label(chat.encryption.infoText, systemImage: chat.encryption == .endToEnd ? "lock" : "server.rack")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(chat.encryption.infoText))
                            .accessibilityIdentifier("chatinfo.encryption")
                        if model.supportsSafetyNumbers, model.safetyNumber(for: chatID)?.isVerified == true {
                            Label("Verified", systemImage: "checkmark.seal")
                                .accessibilityIdentifier("chatinfo.verified")
                        }
                    }
                    if model.supportsSafetyNumbers, model.membersUnreadable(for: chatID) {
                        Label("Safety number hidden. Can't check devices now.",
                              systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("chatinfo.membersUnreadable")
                    } else if model.supportsSafetyNumbers {
                        Button("Verify", systemImage: "checkmark.shield") { showingVerify = true }
                            .formRowButton()
                    }
                }

                Section {
                    Button("Block \(contact.displayName)", systemImage: "hand.raised", role: .destructive) { confirmBlock = true }
                        .formRowButton()
                        .foregroundStyle(AppColor.danger)
                        .accessibilityIdentifier("chatinfo.block")
                    Button("Report", systemImage: "exclamationmark.bubble", role: .destructive) { confirmReport = true }
                        .formRowButton()
                        .foregroundStyle(AppColor.danger)
                        .accessibilityIdentifier("chatinfo.report")
                }
            }
        }
        .groupedColumn()
        #if os(macOS)
        .navigationTitle("")  // inside the inspector, a title would go to the window toolbar
        #else
        .navigationTitle("Info")
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $showingVerify) {
            VerifyView(model: model, chatID: chatID, name: contact?.displayName ?? "")
        }
        .confirmationDialog("Report this chat?", isPresented: $confirmReport, titleVisibility: .visible) {
            Button("Report", role: .destructive) { model.report(chatID: chatID) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The last 10 messages go to the server admin.")
        }
        .confirmationDialog("Block this person?", isPresented: $confirmBlock, titleVisibility: .visible) {
            Button("Block", role: .destructive) {
                if let id = chat?.contactID { model.block(contactID: id) }
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They can't message or call you.")
        }
    }

    private func action(_ title: LocalizedStringKey, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption)
            }
            .frame(minWidth: 64, minHeight: 52)
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .background(RoundedRectangle(cornerRadius: 14).fill(AppColor.surfaceRaised))
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppColor.accent)
    }

    /// Counts the chat's photos, videos and files that this device has loaded.
    private func mediaCount(_ chat: Chat) -> Int { ChatMedia.count(chat.messages) }
}

/// Safety number to compare in person or over a call (Messaging Design 20). It is the same on both phones.
private struct VerifyView: View {
    let model: AppModel
    let chatID: String
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let number = model.safetyNumber(for: chatID) {
                    Text("Compare these numbers with \(name) in person or on a call.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 12) {
                        ForEach(Array(number.groups.enumerated()), id: \.offset) { index, group in
                            Text(group)
                                .font(.title3.monospacedDigit())
                                .accessibilityIdentifier("verify.group.\(index)")
                        }
                    }
                    .padding()
                    .background(Color.secondaryBackground, in: RoundedRectangle(cornerRadius: 16))
                    Toggle("Marked as verified", isOn: Binding(
                        get: { number.isVerified },
                        set: { model.setVerified($0, chatID: chatID) }))
                        .accessibilityIdentifier("verify.toggle")
                } else {
                    Text("Send a message first to see the safety number.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("verify.empty")
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Verify")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

extension View {
    /// On the Mac the info page is an inspector-width column, not a stretched phone screen.
    @ViewBuilder func inspectorWidth() -> some View {
        #if os(macOS)
        self.frame(maxWidth: 520).frame(maxWidth: .infinity)  // the inspector column (320 max) narrows it
        #else
        self
        #endif
    }
}
