import SwiftUI

/// A message row in selection mode (spec F3): a check circle on the leading side, the accent tint when selected,
/// and a tap that toggles. Outside selection mode, and for rows that can't be selected, the row is shown as it is.
struct SelectableRowModifier: ViewModifier {
    let id: String
    let selecting: Bool
    let selectable: Bool
    let isSelected: Bool
    let toggle: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if selecting, selectable {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AppColor.accent : AppColor.textSecondary)
                    .accessibilityHidden(true)
                content
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 4)
            .background(isSelected ? AppColor.accentContainer.opacity(0.5) : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("chat.select.\(id)")
        } else {
            content
        }
    }
}
