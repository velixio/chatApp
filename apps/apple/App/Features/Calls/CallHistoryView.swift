import AppCore
import SwiftUI

struct CallRecord: Identifiable {
    let id: String
    let contactID: String
    let name: String
    let summary: CallSummary
    let date: Date
    let isOutgoing: Bool

    var isMissed: Bool {
        switch summary {
        case .missedAudio, .missedVideo: true
        default: false
        }
    }

    var isVideo: Bool {
        switch summary {
        case .missedVideo, .video: true
        default: false
        }
    }
}

extension AppModel {
    /// Calls recorded in chats, newest first.
    var callHistory: [CallRecord] {
        everyChat
            .flatMap { chat in
                chat.messages.compactMap { message -> CallRecord? in
                    guard let contactID = chat.contactID, case .call(let summary) = message.content else { return nil }
                    return CallRecord(id: message.id, contactID: contactID,
                                      name: contact(id: contactID)?.displayName ?? "",
                                      summary: summary, date: message.sentAt,
                                      isOutgoing: message.senderID == chatStore.me.id)
                }
            }
            .sorted { $0.date > $1.date }
    }
}

/// The Calls tab.
struct CallHistoryView: View {
    @Bindable var model: AppModel
    @State private var missedOnly = false
    @State private var showingNewCall = false

    var body: some View {
        NavigationStack {
            CallHistoryContent(model: model, missedOnly: $missedOnly, newCall: { showingNewCall = true })
                .navigationTitle("Calls")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingNewCall = true } label: { Label("New call", systemImage: "phone.badge.plus") }
                            .accessibilityIdentifier("calls.new")
                    }
                }
        }
        .sheet(isPresented: $showingNewCall) { NewCallView(model: model) }
    }
}

/// Shared by the Calls tab and the Mac list column. Looks right in a narrow column.
struct CallHistoryContent: View {
    @Bindable var model: AppModel
    @Binding var missedOnly: Bool
    /// Shows the "new call" picker; the Mac list column passes its own.
    var newCall: (() -> Void)?

    var body: some View {
        List {
            HStack(spacing: 8) {
                chip("All", selected: !missedOnly, id: "calls.chip.all") { missedOnly = false }
                chip("Missed", selected: missedOnly, id: "calls.chip.missed") { missedOnly = true }
                Spacer(minLength: 0)
            }
            .listRowSeparator(.hidden)
            .accessibilityElement(children: .contain)
            let records = model.callHistory.filter { !missedOnly || $0.isMissed }
            if records.isEmpty {
                ContentUnavailableView {
                    Label(missedOnly ? "No missed calls" : "No calls", systemImage: missedOnly ? "phone.arrow.down.left" : "phone")
                } actions: {
                    if let newCall {
                        Button("New call", action: newCall)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("calls.empty.new")
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("calls.empty")
            }
            ForEach(records) { record in
                row(record)
            }
        }
        .listStyle(.plain)
    }

    private func row(_ record: CallRecord) -> some View {
        HStack(spacing: 12) {
            Avatar(name: record.name, colorKey: record.contactID, size: 50)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.name).font(.headline)
                    .foregroundStyle(record.isMissed ? AppColor.danger : Color.primary).lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: directionSymbol(record))
                        .imageScale(.small)
                        .foregroundStyle(record.isMissed ? AppColor.danger : AppColor.textSecondary)
                        .accessibilityHidden(true)
                    Text(directionText(record) + " · " + TimeLabel.format(record.date))
                        .lineLimit(1)
                }
                .font(.subheadline).foregroundStyle(AppColor.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                model.startCall(contactID: record.contactID, video: record.isVideo)
            } label: {
                Image(systemName: record.isVideo ? "video" : "phone")
                    .font(.title3)
                    .foregroundStyle(AppColor.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(record.isVideo ? "Video call \(record.name)" : "Call \(record.name)"))
            .accessibilityIdentifier("calls.callback.\(record.id)")
        }
        .frame(minHeight: 60)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calls.row.\(record.id)")
    }

    private func directionSymbol(_ record: CallRecord) -> String {
        if record.isMissed { return "phone.arrow.down.left" }
        return record.isOutgoing ? "phone.arrow.up.right" : "phone.arrow.down.left"
    }

    private func directionText(_ record: CallRecord) -> String {
        if record.isMissed { return String(localized: "Missed") }
        return record.isOutgoing ? String(localized: "Outgoing") : String(localized: "Incoming")
    }

    private func chip(_ title: LocalizedStringKey, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .foregroundStyle(selected ? AppColor.onAccentContainer : Color.primary)
                .background(Capsule().fill(selected ? AppColor.accentContainer : AppColor.surfaceRaised))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// "New call": pick a contact, then call by voice or video.
struct NewCallView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var people: [Contact] {
        model.contacts
            .filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
            .sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                if model.contacts.isEmpty {
                    ContentUnavailableView("No contacts yet", systemImage: "person.2")
                        .frame(maxWidth: .infinity).listRowSeparator(.hidden)
                } else if people.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity).listRowSeparator(.hidden)
                }
                ForEach(people) { person in
                    HStack(spacing: 12) {
                        Avatar(name: person.displayName, colorKey: person.id, size: 44)
                        Text(person.displayName).lineLimit(1)
                        Spacer(minLength: 4)
                        callButton(person, video: false)
                        callButton(person, video: true)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("newcall.row.\(person.id)")
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "Search")
            .navigationTitle("New call")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 420)
        #endif
    }

    private func callButton(_ person: Contact, video: Bool) -> some View {
        Button {
            dismiss()
            model.startCall(contactID: person.id, video: video)
        } label: {
            Image(systemName: video ? "video" : "phone")
                .font(.title3)
                .foregroundStyle(AppColor.accent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(video ? "Video call \(person.displayName)" : "Call \(person.displayName)"))
        .accessibilityIdentifier("newcall.\(video ? "video" : "audio").\(person.id)")
    }
}
