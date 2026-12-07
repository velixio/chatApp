import SwiftUI

extension View {
    /// Mac: a sheet's content at a fixed size (a sheet takes its content's ideal size, and a list has none, so
    /// without this it collapses). iPhone: unchanged.
    @ViewBuilder func macSheetSize(width: CGFloat = 420, height: CGFloat = 560) -> some View {
        #if os(macOS)
        self.frame(width: width, height: height)
        #else
        self
        #endif
    }
}

#if os(macOS)
/// A Mac sheet: the title centred at the top, a round close button at the top trailing corner, a fixed size,
/// and Escape closes it. The content scrolls itself.
struct MacSheet<Content: View>: View {
    let title: LocalizedStringKey
    let closeID: String
    let content: Content
    @Environment(\.dismiss) private var dismiss

    init(_ title: LocalizedStringKey, closeID: String = "macsheet.close", @ViewBuilder content: () -> Content) {
        self.title = title
        self.closeID = closeID
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .frame(width: 420, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        ZStack {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            HStack {
                Spacer()
                closeButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppColor.textSecondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(AppColor.surfaceRaised))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Close")
        .accessibilityIdentifier(closeID)
    }
}
#endif
