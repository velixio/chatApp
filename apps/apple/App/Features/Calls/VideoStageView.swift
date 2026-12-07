import CallCore
import CallMedia
import SwiftUI
@preconcurrency import WebRTC

/// The video call picture: the other person full screen (or you, until their video arrives), you in a small tile that can be moved to any corner and
/// tapped to swap the two pictures.
/// The contact's avatar shows until their first frame arrives and whenever their video is off.
/// `session` is nil in the sample build, where the corner tile is a placeholder.
struct VideoStageView: View {
    /// The other side's video is arriving.
    let remote: Bool
    /// Your own camera is on: show the small tile.
    let local: Bool
    let avatarName: String
    /// The other person's account ID, for the tile colour.
    let colorKey: String?
    let session: WebRTCMediaSession?

    /// The pictures are swapped: you full screen, the other person in the small tile.
    @State private var swapped = false
    @State private var corner = PictureCorner.topTrailing
    @State private var drag = CGSize.zero
    /// Counts releases, so the snap animates even when the tile lands in the corner it left.
    @State private var snaps = 0
    @Environment(\.layoutDirection) private var layoutDirection

    private static let tileSize = CGSize(width: 96, height: 136)
    private static let sideInset: CGFloat = 14
    /// Clear of the status bar and the info button at the top, and of the controls at the bottom.
    private static let topInset: CGFloat = 60
    private static let bottomInset: CGFloat = 250

    /// Swapping only makes sense while your own camera is on.
    private var isSwapped: Bool { swapped && local }
    /// Only your own camera is showing (the call is still ringing): it fills the screen, with no tile.
    private var localOnly: Bool { local && !remote }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                picture(isSwapped || localOnly ? .local : .remote, tile: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if local && remote {
                    tile(in: geo.size)
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: local) { _, now in if !now { swapped = false } }
    }

    private func tile(in size: CGSize) -> some View {
        let center = tileCenter(corner, in: size)
        return picture(isSwapped ? .remote : .local, tile: true)
            .frame(width: Self.tileSize.width, height: Self.tileSize.height)
            .background(Color.black.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.3)))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .position(x: center.x + drag.width, y: center.y + drag.height)
            .motion(Motion.standard, value: snaps)
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        let end = CGPoint(x: center.x + value.translation.width, y: center.y + value.translation.height)
                        corner = PictureCorner.nearest(x: end.x, y: end.y, midX: size.width / 2,
                                                       midY: (Self.topInset + size.height - Self.bottomInset) / 2,
                                                       rightToLeft: layoutDirection == .rightToLeft)
                        drag = .zero
                        snaps += 1
                    }
            )
            .onTapGesture { swapped.toggle() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isSwapped ? Text("Video from the other person") : Text("Your video"))
            .accessibilityHint(Text("Switches the pictures"))
            .accessibilityAction { swapped.toggle() }
            .accessibilityIdentifier("call.localvideo")
    }

    private func tileCenter(_ corner: PictureCorner, in size: CGSize) -> CGPoint {
        let left = corner.isLeading != (layoutDirection == .rightToLeft)
        let x = left ? Self.sideInset + Self.tileSize.width / 2 : size.width - Self.sideInset - Self.tileSize.width / 2
        let y = corner.isTop ? Self.topInset + Self.tileSize.height / 2 : size.height - Self.bottomInset - Self.tileSize.height / 2
        return CGPoint(x: x, y: y)
    }

    /// One of the two pictures, full screen or in the tile. The renderer is always in the tree (so the first frame
    /// needs no setup) and hidden until frames arrive; the `id` makes SwiftUI build a fresh renderer when the
    /// picture moves between the big and the small place.
    @ViewBuilder private func picture(_ kind: RendererView.Kind, tile: Bool) -> some View {
        let showsVideo = kind == .local || remote
        ZStack {
            if session != nil {
                RendererView(kind: kind, session: session)
                    .id("\(kind)-\(tile)")
                    .opacity(showsVideo ? 1 : 0)
                    .accessibilityHidden(tile || !showsVideo)
                    .accessibilityLabel(kind == .remote ? Text("Video from the other person") : Text("Your video"))
            } else if kind == .local {
                LinearGradient(colors: [.gray, .blue.opacity(0.4)], startPoint: .top, endPoint: .bottom)
            }
            if !showsVideo {
                Avatar(name: avatarName, colorKey: colorKey, size: tile ? 56 : 140)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(avatarName))
                    .accessibilityHidden(tile)
            }
        }
    }
}

/// Early video: the caller's live picture behind an incoming call, full-bleed, under a scrim so that the name, status and
/// the Decline and Accept buttons stay readable on any picture. The caller's own screens decide when to show it
/// (only once frames arrive); until then today's look stays.
struct IncomingPreviewBackdrop: View {
    let session: WebRTCMediaSession?

    var body: some View {
        ZStack {
            RendererView(kind: .remote, session: session)
                .accessibilityLabel(Text("Video from the other person"))
                .accessibilityIdentifier("call.incoming.preview")
            // Darker at the top (name) and at the bottom (buttons) than in the middle, where the picture shows.
            LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.2), .black.opacity(0.65)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Hosts WebRTC's Metal video view and registers it with the call's session; removes it when the view goes away,
/// so a finished call leaves no renderer behind.
private struct RendererView {
    enum Kind: Hashable { case remote, local }
    let kind: Kind
    let session: WebRTCMediaSession?

    final class Coordinator {
        var kind: Kind = .remote
        var session: WebRTCMediaSession?

        func attach(_ view: any RTCVideoRenderer, to session: WebRTCMediaSession?, kind: Kind) {
            detach(view)
            self.session = session
            self.kind = kind
            switch kind {
            case .remote: session?.addRemoteRenderer(view)
            case .local: session?.addLocalRenderer(view)
            }
        }

        func detach(_ view: any RTCVideoRenderer) {
            switch kind {
            case .remote: session?.removeRemoteRenderer(view)
            case .local: session?.removeLocalRenderer(view)
            }
            session = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}

#if os(iOS)
extension RendererView: UIViewRepresentable {
    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFill
        view.clipsToBounds = true
        context.coordinator.attach(view, to: session, kind: kind)
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        let c = context.coordinator
        if c.session !== session || c.kind != kind { c.attach(view, to: session, kind: kind) }
    }

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) { coordinator.detach(view) }
}
#else
extension RendererView: NSViewRepresentable {
    func makeNSView(context: Context) -> RTCMTLNSVideoView {
        let view = RTCMTLNSVideoView(frame: .zero)
        context.coordinator.attach(view, to: session, kind: kind)
        return view
    }

    func updateNSView(_ view: RTCMTLNSVideoView, context: Context) {
        let c = context.coordinator
        if c.session !== session || c.kind != kind { c.attach(view, to: session, kind: kind) }
    }

    static func dismantleNSView(_ view: RTCMTLNSVideoView, coordinator: Coordinator) { coordinator.detach(view) }
}
#endif
