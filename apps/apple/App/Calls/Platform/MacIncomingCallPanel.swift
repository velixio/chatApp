#if os(macOS)
import AppKit
import SwiftUI

/// Shows and hides the floating incoming-call panel. A protocol so the ringer can be tested with a fake.
@MainActor
protocol IncomingCallPresenting: AnyObject {
    func show(callerName: String, colorKey: String, photo: Data?, video: Bool, onAnswer: @escaping () -> Void, onDecline: @escaping () -> Void)
    func hide()
}

/// A non-activating floating panel above every app and Space, so a call is seen without taking focus.
final class MacIncomingCallPanel: NSPanel {
    static let inset: CGFloat = 12
    static let size = NSSize(width: 340, height: 76)

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        level = .statusBar   // above floating windows and full-screen apps
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }

    /// Top-right of the screen the mouse is on.
    func positionTopRight() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: area.maxX - frame.width - Self.inset, y: area.maxY - frame.height - Self.inset))
    }
}

@MainActor
final class MacIncomingCallPresenter: IncomingCallPresenting {
    private var panel: MacIncomingCallPanel?

    func show(callerName: String, colorKey: String, photo: Data?, video: Bool, onAnswer: @escaping () -> Void, onDecline: @escaping () -> Void) {
        hide()   // one panel at a time
        let panel = MacIncomingCallPanel()
        panel.contentView = FirstMouseHostingView(rootView: IncomingCallPanelView(
            callerName: callerName, colorKey: colorKey, video: video, onAnswer: onAnswer, onDecline: onDecline)
            .environment(\.profilePhoto, { _ in photo }))
        panel.positionTopRight()
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

/// Buttons react to the first click even though the panel never becomes key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct IncomingCallPanelView: View {
    let callerName: String
    let colorKey: String
    let video: Bool
    let onAnswer: () -> Void
    let onDecline: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: callerName, colorKey: colorKey, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(callerName).font(.headline).lineLimit(1).truncationMode(.tail)
                Text(video ? "Incoming video call" : "Incoming call")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button(action: onDecline) {
                Image(systemName: "phone.down.fill").foregroundStyle(.white).frame(width: 40, height: 40)
                    .background(Circle().fill(.red))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Decline"))
            Button(action: onAnswer) {
                Image(systemName: video ? "video.fill" : "phone.fill").foregroundStyle(.white).frame(width: 40, height: 40)
                    .background(Circle().fill(.green))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Answer"))
        }
        .padding(12)
        .frame(width: MacIncomingCallPanel.size.width, height: MacIncomingCallPanel.size.height)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
#endif
