import AppCore
import ImageIO
import PhotosUI
import SwiftUI

/// One question: "What's your name?". The username writes itself from the name, checks itself, and can be
/// changed by tapping its chip.
struct NameView: View {
    let model: AppModel
    @Bindable var draft: SignUpDraft
    @Environment(\.onboardingWide) private var wide
    /// `nil` while a check runs (or nothing is typed yet).
    @State private var check: UsernameCheck?
    @State private var showPicker = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var photoFailed = false

    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespaces) }

    /// The sign-up call refused this username as taken.
    private var refused: Bool { draft.refusedUsername == draft.username && !draft.username.isEmpty }

    private var effectiveCheck: UsernameCheck? { refused ? .taken : check }

    private var canContinue: Bool { !trimmedName.isEmpty && effectiveCheck == .available }

    var body: some View {
        OnboardingStepLayout(title: "What's your name?", centered: true, header: avatarHeader) {
            VStack(spacing: 16) {
                nameField
                usernameArea
            }
            .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
        } primary: {
            OnboardingPrimaryButton(title: "Continue", enabled: canContinue, identifier: "name.continue") { next() }
        }
        .task(id: draft.name) { await suggest() }
        .task(id: draft.username) { await verifyTyped() }
    }

    // MARK: Pieces

    /// Above the title: the avatar, which opens the photo picker (the photo is optional).
    private var avatarHeader: AnyView? { AnyView(avatarButton) }

    private var avatarButton: some View {
        VStack(alignment: wide ? .leading : .center, spacing: 6) {
            Button { showPicker = true } label: { avatar }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Change photo"))
                .accessibilityIdentifier("name.photo")
            if draft.photo != nil {
                Button("Remove photo", role: .destructive) { draft.photo = nil; photoFailed = false }
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(AppColor.danger)
                    .accessibilityIdentifier("name.photo.remove")
                Text("Your profile photo is visible to the server operator.")
                    .font(.footnote)
                    .foregroundStyle(AppColor.textSecondary)
            }
            if photoFailed {
                Text("Couldn't use that photo. Try another.")
                    .font(.footnote)
                    .foregroundStyle(AppColor.danger)
                    .accessibilityIdentifier("name.photo.error")
            }
        }
        .photosPicker(isPresented: $showPicker, selection: $pickedItem, matching: .images)
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            pickedItem = nil
            Task { await use(item) }
        }
    }

    private var avatar: some View {
        ZStack {
            Circle().fill(AppColor.accentContainer)
            if let image = photoImage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if let letter = trimmedName.first {
                Text(verbatim: String(letter).uppercased())
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(AppColor.accent)
            } else {
                Image(systemName: "person")
                    .font(.largeTitle)
                    .foregroundStyle(AppColor.accent)
            }
        }
        .frame(width: 76, height: 76)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "camera.fill")
                .font(.caption2)
                .foregroundStyle(AppColor.accent)
                .frame(width: 24, height: 24)
                .background(.background, in: Circle())
                .overlay(Circle().strokeBorder(AppColor.divider))
        }
    }

    private var photoImage: CGImage? {
        guard let data = draft.photo?.small, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Makes the small and the full-size JPEG off the main thread, as Settings does.
    private func use(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { photoFailed = true; return }
        let (small, full) = await Task.detached(priority: .userInitiated) {
            (ProfilePhotoEncoder.jpeg(from: data), ProfilePhotoEncoder.fullJPEG(from: data))
        }.value
        guard let small, ProfilePhotoRule.isAcceptable(small) else { photoFailed = true; return }
        photoFailed = false
        draft.photo = SignUpPhoto(small: small, full: full)
    }

    private var nameField: some View {
        OnboardingTextField("Name", text: $draft.name, kind: .name, identifier: "account.name",
                            onSubmit: { if canContinue { next() } })
    }

    @ViewBuilder private var usernameArea: some View {
        if showsEditor {
            usernameEditor
        } else if !draft.username.isEmpty {
            chip
        }
    }

    /// No suggestion is possible (the name has no letters we can use) once something is typed: show the field.
    private var showsEditor: Bool {
        draft.editingUsername || (draft.username.isEmpty && UsernameSuggestion.from(draft.name) == nil && !trimmedName.isEmpty)
    }

    private var chip: some View {
        Button {
            draft.usernameEdited = true
            draft.editingUsername = true
        } label: {
            chipLabel
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "@\(draft.username)"))
        .accessibilityValue(chipValue)
        .accessibilityHint(Text("Change username"))
        .accessibilityIdentifier("name.chip")
    }

    private var chipLabel: some View {
        HStack(spacing: 6) {
            Text(verbatim: "@\(draft.username)").font(.subheadline.weight(.semibold))
            chipStatus
        }
        .foregroundStyle(chipColour)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(chipBackground, in: Capsule())
    }

    @ViewBuilder private var chipStatus: some View {
        switch effectiveCheck {
        case nil: ProgressView().controlSize(.mini)
        case .available: Image(systemName: "checkmark").font(.footnote.weight(.bold))
        default: Image(systemName: "exclamationmark.circle.fill").font(.footnote)
        }
    }

    private var chipColour: Color {
        switch effectiveCheck {
        case nil, .available: AppColor.onAccentContainer
        default: AppColor.danger
        }
    }

    private var chipBackground: Color {
        switch effectiveCheck {
        case nil, .available: AppColor.accentContainer
        default: AppColor.danger.opacity(0.12)
        }
    }

    private var chipValue: Text {
        switch effectiveCheck {
        case nil: Text("Checking")
        case .available: Text("Available")
        case .taken: Text("Taken")
        case .invalid: Text("3–32 letters, numbers or _")
        case .unknown: Text("Couldn't check")
        }
    }

    private var usernameEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Username")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppColor.textSecondary)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            OnboardingTextField("Username", text: usernameBinding, kind: .username, identifier: "account.username",
                                autofocus: draft.editingUsername, onSubmit: { if canContinue { next() } })
            editorMessage
        }
    }

    /// Typing here is the person's own choice: the suggestion stops.
    private var usernameBinding: Binding<String> {
        Binding(
            get: { draft.username },
            set: { value in
                draft.usernameEdited = true
                draft.username = value.lowercased()
                check = nil
            })
    }

    @ViewBuilder private var editorMessage: some View {
        switch effectiveCheck {
        case .taken:
            message("Taken")
        case .invalid:
            message("3–32 letters, numbers or _")
        case .unknown:
            message("Couldn't check")
        case .available:
            Label("Available", systemImage: "checkmark")
                .font(.footnote)
                .foregroundStyle(AppColor.accent)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("account.username.status")
        case nil:
            EmptyView()
        }
    }

    private func message(_ key: LocalizedStringKey) -> some View {
        Label(key, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(AppColor.danger)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("account.username.status")
    }

    // MARK: Logic

    private func next() {
        guard canContinue else { return }
        draft.name = trimmedName
        AppModel.pendingSignUpPhoto = draft.photo
        model.onboarding.nameConfirmed()
    }

    /// The name changed: write the username from it (until the person edits it themselves).
    private func suggest() async {
        guard !draft.usernameEdited else { return }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled, !draft.usernameEdited else { return }
        guard let base = UsernameSuggestion.from(draft.name) else {
            draft.username = ""
            check = nil
            return
        }
        check = nil
        guard !draft.usernameEdited else { return }
        draft.username = base
        var candidate = base
        var result = await model.account.checkUsername(candidate)
        guard !Task.isCancelled, !draft.usernameEdited else { return }
        var tries = 0
        while result == .taken, tries < 3 {
            tries += 1
            candidate = UsernameSuggestion.withDigits(base, Int.random(in: 10...99))
            result = await model.account.checkUsername(candidate)
            guard !Task.isCancelled, !draft.usernameEdited else { return }
        }
        draft.username = candidate
        check = result
    }

    /// The person typed in the username field: check it.
    private func verifyTyped() async {
        guard draft.usernameEdited else { return }
        guard !draft.username.isEmpty else { check = nil; return }
        check = nil
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        let result = await model.account.checkUsername(draft.username)
        guard !Task.isCancelled else { return }
        check = result
    }
}
