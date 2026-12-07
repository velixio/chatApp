import SwiftUI

/// Six cells drawn over one hidden text field: number pad, one-time-code autofill, and a pasted six-digit code
/// fills them all. The sixth digit calls `onComplete`; there is no button.
struct CodeEntryView: View {
    @Binding var code: String
    /// Counts up for every wrong code: the row shakes once (not with Reduce Motion) and, on the phone, taps.
    let shakes: Int
    let identifier: String
    let onComplete: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingWide) private var wide
    @FocusState private var focused: Bool

    private static let length = 6

    private var cellHeight: CGFloat { wide ? 56 : 60 }
    /// Wide (Mac, iPad): fixed cells, so the row keeps its shape in a wide pane. Phone: the cells share the width.
    private var cellWidth: CGFloat? { wide ? 48 : nil }
    private static let wideSpacing: CGFloat = 10
    private var wideRowWidth: CGFloat { 48 * CGFloat(Self.length) + Self.wideSpacing * CGFloat(Self.length - 1) }

    var body: some View {
        ZStack {
            cells
            hiddenField
        }
        .modifier(ShakeEffect(shakes: reduceMotion ? 0 : shakes))
        .animation(reduceMotion ? nil : .linear(duration: 0.4), value: shakes)
        #if os(iOS)
        .sensoryFeedback(.error, trigger: shakes)
        #endif
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            focused = true
        }
    }

    private var cells: some View {
        HStack(spacing: wide ? Self.wideSpacing : 8) {
            ForEach(0..<Self.length, id: \.self) { index in
                cell(index)
            }
        }
        .frame(width: wide ? wideRowWidth : nil)
        .frame(maxWidth: wide ? nil : .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func cell(_ index: Int) -> some View {
        let digits: [Character] = Array(code)
        let text: String = index < digits.count ? String(digits[index]) : ""
        let active: Bool = focused && index == min(digits.count, Self.length - 1)
        let shape = RoundedRectangle(cornerRadius: wide ? 12 : 14, style: .continuous)
        return Text(verbatim: text)
            .font(.title.weight(.semibold).monospacedDigit())
            .frame(width: cellWidth, height: cellHeight)
            .frame(maxWidth: wide ? nil : .infinity)
            .background(AppColor.surfaceRaised, in: shape)
            // Every cell has an edge, so the row reads as six boxes on any background; the next one is accented.
            .overlay { shape.strokeBorder(active ? AppColor.accent : AppColor.divider, lineWidth: active ? 2 : 1) }
    }

    private var hiddenField: some View {
        TextField("Code", text: $code)
            .modifier(CodeFieldTraits())
            // The field is invisible: the cells are the visible part. Without these the Mac draws the field's
            // bezel and focus ring as one long box over the cells.
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .focused($focused)
            .opacity(0.011)
            .frame(width: wide ? wideRowWidth : nil)
            .frame(maxWidth: wide ? nil : .infinity)
            .frame(height: cellHeight)
            .accessibilityLabel(Text("Code"))
            .accessibilityIdentifier(identifier)
            .onChange(of: code) { _, new in
                let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(Self.length))
                if digits != new {
                    code = digits   // runs this again with the cleaned text
                } else if digits.count == Self.length {
                    onComplete()
                }
            }
    }
}

private struct CodeFieldTraits: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textContentType(.oneTimeCode)
            .autocorrectionDisabled()
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }
}

/// A short side-to-side shake each time `shakes` goes up.
struct ShakeEffect: GeometryEffect {
    var value: CGFloat
    var animatableData: CGFloat {
        get { value }
        set { value = newValue }
    }

    init(shakes: Int) { value = CGFloat(shakes) }

    func effectValue(size: CGSize) -> ProjectionTransform {
        // `animatableData` runs from n to n+1 during one shake; the sine makes three swings that end at rest.
        let progress = value - value.rounded(.down)
        let offset = 9 * sin(progress * .pi * 6)
        return ProjectionTransform(CGAffineTransform(translationX: offset, y: 0))
    }
}
