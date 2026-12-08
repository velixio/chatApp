import AppCore
import SwiftUI

// Shared pieces of the onboarding screens: environment values, the step layout (phone column or Mac pane),
// buttons, fields and the progress bar. Mockup: docs/superpowers/specs/mockups/12-onboarding-v2.html.

// MARK: - Environment

private struct OnboardingWideKey: EnvironmentKey { static var defaultValue: Bool { false } }
private struct OnboardingBackKey: EnvironmentKey { static var defaultValue: @MainActor () -> Void { {} } }
private struct OnboardingProgressKey: EnvironmentKey { static var defaultValue: Double? { nil } }

extension EnvironmentValues {
    /// Two panes (Mac, iPad width): Mac-sized controls, Back at the bottom trailing corner.
    var onboardingWide: Bool {
        get { self[OnboardingWideKey.self] }
        set { self[OnboardingWideKey.self] = newValue }
    }
    var onboardingBack: @MainActor () -> Void {
        get { self[OnboardingBackKey.self] }
        set { self[OnboardingBackKey.self] = newValue }
    }
    var onboardingProgress: Double? {
        get { self[OnboardingProgressKey.self] }
        set { self[OnboardingProgressKey.self] = newValue }
    }
}

/// A profile photo prepared on the Name step, saved after sign-up through the same path as Settings.
struct SignUpPhoto: Equatable, Sendable {
    let small: Data
    let full: Data?
}

/// What the person typed. Kept here so Back, "Start again" and "Username taken" return with the fields filled.
@MainActor @Observable final class SignUpDraft {
    var inviteText = ""
    var name = ""
    var username = ""
    var email = ""
    /// The person chose the username themselves (or the server refused the suggestion): stop suggesting.
    var usernameEdited = false
    /// The username field is open (instead of the chip).
    var editingUsername = false
    /// A username the sign-up call refused as taken; the Name step shows "Taken" for it.
    var refusedUsername: String?
    /// The optional profile photo picked on the Name step: the small one and the full-size one.
    var photo: SignUpPhoto?
}

// MARK: - Colours

enum OnboardingPalette {
    /// Text on the accent fill: white in light mode, the dark green of the mockup in dark mode.
    static func onAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.024, green: 0.141, blue: 0.102) : Color.white
    }
}

// MARK: - Step layout

/// Title, content, and the actions. Phone: back arrow and progress bar on top, the primary button pinned
/// above the keyboard. Wide: the question in the trailing pane, Back and the primary button at the bottom
/// trailing corner.
struct OnboardingStepLayout<Content: View, Primary: View, Secondary: View>: View {
    @Environment(\.onboardingWide) private var wide
    @Environment(\.onboardingBack) private var back
    @Environment(\.onboardingProgress) private var progress
    let title: LocalizedStringKey
    var centered = false
    var showsBar = true
    let header: AnyView?
    let content: Content
    let primary: Primary
    let secondary: Secondary

    init(title: LocalizedStringKey, centered: Bool = false, showsBar: Bool = true, header: AnyView? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder primary: () -> Primary,
         @ViewBuilder secondary: () -> Secondary) {
        self.title = title
        self.centered = centered
        self.showsBar = showsBar
        self.header = header
        self.content = content()
        self.primary = primary()
        self.secondary = secondary()
    }

    var body: some View {
        if wide { widePane } else { phoneColumn }
    }

    // Phone

    private var phoneColumn: some View {
        VStack(spacing: 0) {
            if showsBar { phoneBar }
            ScrollView {
                phoneBody
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { phoneActions }
        .background(.background)
        #if os(iOS)
        .simultaneousGesture(edgeSwipeBack)
        #endif
    }

    #if os(iOS)
    /// A swipe from the leading edge does what the Back button does on this screen.
    private var edgeSwipeBack: some Gesture {
        DragGesture(minimumDistance: 20)
            .onEnded { value in
                guard value.startLocation.x < 24, value.translation.width > 80 else { return }
                back()
            }
    }
    #endif

    private var phoneBody: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 20) {
            if let header { header }
            Text(title)
                .font(.title.weight(.bold))
                .multilineTextAlignment(centered ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .padding(.horizontal, 22)
        .padding(.top, 22)
        .padding(.bottom, 16)
    }

    private var phoneBar: some View {
        HStack(spacing: 14) {
            Button(action: { back() }) {
                Image(systemName: "chevron.backward")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel(Text("Back"))
            .accessibilityIdentifier("onboarding.back")
            if let progress { OnboardingProgressBar(fraction: progress) }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, 22)
        .frame(height: 52)
    }

    private var phoneActions: some View {
        VStack(spacing: 4) {
            primary
            secondary
        }
        .padding(.horizontal, 22)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    // Wide

    private var widePane: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let header { header }
            Text(title)
                .font(.title.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            content
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 56)
        .padding(.top, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .safeAreaInset(edge: .bottom, spacing: 0) { wideBar }
    }

    /// The native bottom bar: a thin progress bar, Back and the primary button (Return) at the trailing corner.
    private var wideBar: some View {
        HStack(spacing: 12) {
            secondary
            Spacer(minLength: 0)
            if showsBar, let progress { OnboardingProgressBar(fraction: progress).frame(width: 120) }
            Button(action: { back() }) { Text("Back") }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("onboarding.back")
            primary
        }
        .controlSize(.large)
        .padding(.horizontal, 56)
        .padding(.top, 12)
        .padding(.bottom, 20)
    }
}

extension OnboardingStepLayout where Secondary == EmptyView {
    init(title: LocalizedStringKey, centered: Bool = false, showsBar: Bool = true, header: AnyView? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder primary: () -> Primary) {
        self.init(title: title, centered: centered, showsBar: showsBar, header: header, content: content,
                  primary: primary, secondary: { EmptyView() })
    }
}

/// A thin track with the fraction filled in accent.
struct OnboardingProgressBar: View {
    let fraction: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColor.divider)
                Capsule()
                    .fill(AppColor.accent)
                    .frame(width: proxy.size.width * CGFloat(min(max(fraction, 0), 1)))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: fraction)
            }
        }
        .frame(height: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Progress"))
        .accessibilityValue(Text(verbatim: "\(Int((fraction * 100).rounded()))%"))
    }
}

// MARK: - Buttons

/// Primary action: a 52 pt pill on the phone, the standard prominent button in the Mac pane.
struct OnboardingPrimaryButton: View {
    @Environment(\.onboardingWide) private var wide
    let title: LocalizedStringKey
    var busy = false
    var enabled = true
    let identifier: String
    let action: () -> Void

    var body: some View {
        if wide { wideButton } else { phoneButton }
    }

    private var phoneButton: some View {
        Button(action: action) { BusyLabel(title: title, busy: busy) }
            .buttonStyle(OnboardingPillStyle())
            .disabled(!enabled || busy)
            .accessibilityIdentifier(identifier)
    }

    private var wideButton: some View {
        Button(action: action) { BusyLabel(title: title, busy: busy) }
            .buttonStyle(.borderedProminent)
            .tint(AppColor.accent)
            .keyboardShortcut(.defaultAction)
            .disabled(!enabled || busy)
            .accessibilityIdentifier(identifier)
    }
}

struct OnboardingPillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let pressed: Bool = configuration.isPressed
        return configuration.label
            .font(.headline)
            .foregroundStyle(OnboardingPalette.onAccent(colorScheme))
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(AppColor.accent, in: Capsule())
            .opacity(isEnabled ? (pressed ? 0.85 : 1) : 0.35)
            .contentShape(Capsule())
    }
}

/// A text button under the primary one (phone) or beside Back (Mac).
struct OnboardingTextButton: View {
    @Environment(\.onboardingWide) private var wide
    let title: LocalizedStringKey
    var enabled = true
    let identifier: String
    let action: () -> Void

    private var labelWidth: CGFloat? { wide ? nil : CGFloat.infinity }
    private var labelHeight: CGFloat { wide ? 0 : 46 }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(AppColor.accent)
                .frame(maxWidth: labelWidth, minHeight: labelHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(identifier)
    }
}

/// A primary button label that shows a progress indicator while a request runs. Disable the button too.
struct BusyLabel: View {
    let title: LocalizedStringKey
    let busy: Bool

    var body: some View {
        ZStack {
            Text(title).opacity(busy ? 0 : 1)
            if busy { ProgressView() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}

// MARK: - Fields

enum OnboardingFieldKind {
    case name, email, code, username, invite
}

private struct FieldTraits: ViewModifier {
    let kind: OnboardingFieldKind

    @ViewBuilder func body(content: Content) -> some View {
        switch kind {
        case .name:
            content.textContentType(.name).submitLabel(.continue)
        case .email:
            emailField(content)
        case .code:
            codeField(content)
        case .username:
            usernameField(content)
        case .invite:
            inviteField(content)
        }
    }

    private func emailField(_ content: Content) -> some View {
        content
            .textContentType(.emailAddress)
            .autocorrectionDisabled()
            #if os(iOS)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            #endif
            .submitLabel(.continue)
    }

    private func codeField(_ content: Content) -> some View {
        content
            .textContentType(.oneTimeCode)
            .autocorrectionDisabled()
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }

    private func usernameField(_ content: Content) -> some View {
        content
            .textContentType(.username)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .submitLabel(.continue)
    }

    private func inviteField(_ content: Content) -> some View {
        content
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .submitLabel(.continue)
    }
}

/// One text field in the onboarding style: 58 pt filled field with an accent outline when focused on the
/// phone, the standard rounded field (320 wide) in the Mac pane. Takes focus when it appears, so the keyboard
/// stays up from one step to the next.
struct OnboardingTextField<Trailing: View>: View {
    @Environment(\.onboardingWide) private var wide
    @FocusState private var focused: Bool
    let placeholder: LocalizedStringKey
    @Binding var text: String
    let kind: OnboardingFieldKind
    let identifier: String
    var autofocus = true
    let onSubmit: () -> Void
    let trailing: Trailing

    init(_ placeholder: LocalizedStringKey, text: Binding<String>, kind: OnboardingFieldKind, identifier: String,
         autofocus: Bool = true, onSubmit: @escaping () -> Void = {}, @ViewBuilder trailing: () -> Trailing) {
        self.placeholder = placeholder
        self._text = text
        self.kind = kind
        self.identifier = identifier
        self.autofocus = autofocus
        self.onSubmit = onSubmit
        self.trailing = trailing()
    }

    var body: some View {
        if wide { wideField } else { phoneField }
    }

    private var field: some View {
        TextField(placeholder, text: $text)
            .modifier(FieldTraits(kind: kind))
            .focused($focused)
            .onSubmit(onSubmit)
            .accessibilityIdentifier(identifier)
            .task {
                guard autofocus else { return }
                try? await Task.sleep(for: .milliseconds(250))
                focused = true
            }
    }

    private var phoneField: some View {
        HStack(spacing: 10) {
            field.font(.title3)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 58)
        .background(AppColor.surfaceRaised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppColor.accent, lineWidth: focused ? 2 : 0)
        }
    }

    private var wideField: some View {
        HStack(spacing: 8) {
            field.textFieldStyle(.roundedBorder).controlSize(.large)
            trailing
        }
        .frame(width: 320)
    }
}

extension OnboardingTextField where Trailing == EmptyView {
    init(_ placeholder: LocalizedStringKey, text: Binding<String>, kind: OnboardingFieldKind, identifier: String,
         autofocus: Bool = true, onSubmit: @escaping () -> Void = {}) {
        self.init(placeholder, text: text, kind: kind, identifier: identifier, autofocus: autofocus,
                  onSubmit: onSubmit, trailing: { EmptyView() })
    }
}

/// A line under a field: help text, with an optional link at its end.
struct OnboardingHelpLine: View {
    let text: LocalizedStringKey
    var linkTitle: LocalizedStringKey?
    var linkIdentifier = ""
    var linkAction: () -> Void = {}

    var body: some View {
        HStack(spacing: 4) {
            Text(text).foregroundStyle(AppColor.textSecondary)
            if let linkTitle {
                Button(action: linkAction) {
                    Text(linkTitle).fontWeight(.semibold).foregroundStyle(AppColor.accent)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(linkIdentifier)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 4)
    }
}

// MARK: - Direction of the step slide

extension AnyTransition {
    /// Steps slide horizontally: forward from the trailing edge, back from the leading edge.
    static func onboardingSlide(forward: Bool) -> AnyTransition {
        .asymmetric(insertion: .move(edge: forward ? .trailing : .leading),
                    removal: .move(edge: forward ? .leading : .trailing))
    }
}
