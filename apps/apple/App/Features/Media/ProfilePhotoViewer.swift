import AppCore
import ImageIO
import SwiftUI

/// A profile photo to show large, with the person's or group's name as the title.
struct ProfilePhotoRequest: Identifiable {
    let id = UUID()
    let name: String
    let photo: Data
    /// Where the full-size copy is, when the person has one.
    var full: FullPhotoAccess?
}

/// The full-size photo of one person: which version, where it is on the server, and the cache and download.
struct FullPhotoAccess {
    let source: FullPhotoSource
    let loader: FullPhotoLoader
}

extension View {
    /// Makes this view (an avatar) open its photo full screen (a sheet on the Mac) when tapped. Does nothing when
    /// there is no photo, so the initials circle stays plain.
    @ViewBuilder
    func opensProfilePhoto(_ photo: Data?, name: String, identifier: String, full: FullPhotoAccess? = nil) -> some View {
        if let photo {
            ProfilePhotoTapTarget(photo: photo, name: name, identifier: identifier, full: full) { self }
        } else {
            self
        }
    }
}

private struct ProfilePhotoTapTarget<Content: View>: View {
    let photo: Data
    let name: String
    let identifier: String
    var full: FullPhotoAccess?
    @ViewBuilder let content: () -> Content
    @State private var request: ProfilePhotoRequest?

    var body: some View {
        Button { request = ProfilePhotoRequest(name: name, photo: photo, full: full) } label: { content() }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Profile photo")
            .accessibilityHint("Opens the photo full screen")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier(identifier)
            #if os(iOS)
            .fullScreenCover(item: $request) { ProfilePhotoViewer(request: $0) }
            #else
            .sheet(item: $request) { ProfilePhotoViewer(request: $0) }
            #endif
            .expectsReturn(when: request != nil)
    }
}

/// Full-screen profile photo on black: pinch and double-tap to zoom, drag while zoomed, swipe down to close (iPhone).
struct ProfilePhotoViewer: View {
    let request: ProfilePhotoRequest
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var fullImage: Image?
    @State private var loading = false
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            Group {
                if let fullImage {
                    zoomable(fullImage)
                } else {
                    ProfilePhotoImage(data: request.photo) { zoomable($0) } fallback: { ProgressView() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { if loading { ProgressView().controlSize(.large).tint(.white).accessibilityLabel(Text("Loading the full photo")) } }
            .overlay(alignment: .bottom) { if failed { failureBar } }
            .task(id: attempt) { await loadFull() }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(request.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("profilephoto.close")
                }
            }
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 560, minHeight: 460, idealHeight: 600)
        #endif
        .accessibilityIdentifier("profilephoto.viewer")
    }

    private var failureBar: some View {
        VStack(spacing: 8) {
            Text("Couldn't load the full photo").font(.subheadline)
            Button("Try again") { failed = false; attempt += 1 }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("profilephoto.retry")
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("profilephoto.failed")
    }

    /// The cached full photo at once; otherwise the small photo stays on screen with a spinner while it downloads.
    private func loadFull() async {
        guard let access = request.full, fullImage == nil else { return }
        loading = true
        defer { loading = false }
        let data = await access.loader.load(access.source)
        let ref = access.source.ref
        // Pixel size is checked before any decode: a small file can expand to a huge bitmap.
        let decoded = await Task.detached(priority: .userInitiated) {
            data.flatMap { FullPhotoPixels.isAcceptable($0, ref: ref) ? Self.decode($0) : nil }
        }.value
        if let decoded { fullImage = Image(decorative: decoded.cgImage, scale: 1) } else if !Task.isCancelled { failed = true }
    }

    /// A bounded ImageIO decode (at most 2,048 pixels on the long side, orientation applied).
    private nonisolated static func decode(_ data: Data) -> DecodedImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2_048,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(DecodedImage.init)
    }

    private func zoomable(_ image: Image) -> some View {
        image
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { scale = min(max(baseScale * $0.magnification, 1), 6) }
                            .onEnded { _ in
                                baseScale = scale
                                if scale <= 1 { resetZoom() }
                            })
                    .gesture(
                        DragGesture()
                            .onChanged { drag in
                                if scale > 1 {
                                    offset = CGSize(width: baseOffset.width + drag.translation.width,
                                                    height: baseOffset.height + drag.translation.height)
                                } else {
                                    offset = CGSize(width: 0, height: max(drag.translation.height, 0))
                                }
                            }
                            .onEnded { drag in
                                if scale > 1 {
                                    baseOffset = offset
                                } else if drag.translation.height > 120 {
                                    dismiss()
                                } else {
                                    withAnimation(Motion.standard) { offset = .zero }
                                }
                            })
                    .onTapGesture(count: 2) {
                        withAnimation(Motion.standard) {
                            if scale > 1 { resetZoom() } else { scale = 2.5; baseScale = 2.5 }
                        }
                    }
                    .accessibilityLabel(Text(request.name))
                    .accessibilityAddTraits(.isImage)
                    .accessibilityHint(Text("Double-tap to zoom"))
    }

    private func resetZoom() {
        withAnimation(Motion.standard) {
            scale = 1
            baseScale = 1
            offset = .zero
            baseOffset = .zero
        }
    }
}
