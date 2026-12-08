import AppCore
import SwiftUI

/// Pick a contact to start a chat with.
struct NewChatView: View {
    let model: AppModel
    /// A link taken in Add contact; the presenter closes this sheet too, then calls `model.handle(url:)`.
    let onLink: (URL) -> Void
    let start: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showingAdd = false
    @State private var linkFromAdd: URL?
    @State private var showingNewGroup = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var people: [Contact] { ContactSearch.matches(model.contacts, query: query) }

    // The platform layout is `content`; the two sheets it can open are shared.
    var body: some View {
        content
            .sheet(isPresented: $showingAdd, onDismiss: {
                if let url = linkFromAdd { linkFromAdd = nil; onLink(url) }
            }) {
                AddContactView(model: model, onLink: { linkFromAdd = $0 })
            }
            .sheet(isPresented: $showingNewGroup) { newGroupSheet }
    }

    /// A created group opens like a chat made from a contact: `start` takes the chat ID, which for a group is its own.
    private var newGroupSheet: some View {
        NewGroupView(model: model) { chatID in
            showingNewGroup = false
            start(chatID)
        }
    }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        macContent
        #else
        phoneContent
        #endif
    }

    private func personLabel(_ person: Contact) -> some View {
        HStack(spacing: 12) {
            Avatar(name: person.displayName, colorKey: person.id, size: 36)
            VStack(alignment: .leading) {
                Text(person.displayName).foregroundStyle(.primary)
                Text("@\(person.username)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: iPhone

    #if os(iOS)
    private var phoneContent: some View {
        NavigationStack {
            phoneList
                .overlay { if model.contacts.isEmpty { emptyState } }
                .navigationTitle("New chat")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.accessibilityIdentifier("newchat.cancel") }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingAdd = true } label: { Label("Add contact", systemImage: "person.badge.plus") }
                            .accessibilityIdentifier("newchat.addtoolbar")
                    }
                }
        }
    }

    private var phoneList: some View {
        List {
            Button { showingNewGroup = true } label: {
                Label("New group", systemImage: "person.3")
            }
            .accessibilityIdentifier("newchat.newgroup")
            ForEach(people) { person in
                Button { start(person.id) } label: { personLabel(person) }
            }
        }
    }
    #endif

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No contacts yet", systemImage: "person.2")
        } actions: {
            Button("Add contact") { showingAdd = true }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("newchat.add")
        }
    }

    // MARK: Mac

    #if os(macOS)
    private var macContent: some View {
        MacSheet("New chat", closeID: "newchat.close") {
            VStack(spacing: 0) {
                searchField
                macBody
            }
        }
        .onAppear { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(AppColor.textSecondary).accessibilityHidden(true)
            TextField("Name or @username", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("newchat.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(AppColor.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Capsule().fill(AppColor.surfaceRaised))
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var macBody: some View {
        if model.contacts.isEmpty {
            emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    actionBlock
                    contactRows
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    private var actionBlock: some View {
        VStack(spacing: 0) {
            actionRow("New group", icon: "person.3", id: "newchat.newgroup") { showingNewGroup = true }
            Divider().padding(.leading, 52)
            actionRow("New contact", icon: "person.badge.plus", id: "newchat.newcontact") { showingAdd = true }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColor.surfaceRaised))
    }

    private func actionRow(_ title: LocalizedStringKey, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(AppColor.accent))
                    .accessibilityHidden(true)
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var contactRows: some View {
        if people.isEmpty {
            Text("No results")
                .foregroundStyle(AppColor.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
                .accessibilityIdentifier("newchat.noresults")
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(people) { person in contactRow(person) }
            }
        }
    }

    private func contactRow(_ person: Contact) -> some View {
        Button { start(person.id) } label: {
            personLabel(person)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(person.displayName), @\(person.username)"))
        .accessibilityIdentifier("newchat.person.\(person.id)")
    }
    #endif
}
