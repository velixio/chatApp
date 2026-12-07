import SwiftUI

/// A profile photo to show large, with the person's or group's name as the title.
struct ProfilePhotoRequest: Identifiable {
    let id = UUID()
    let name: String
    let photo: Data
}

extension View {
    /// Makes this view (an avatar) open its photo full screen (a sheet on the Mac) when tapped. Does nothing when
    /// there is no photo, so the initials circle stays plain.
    @ViewBuilder
    func opensProfilePhoto(_ photo: Data?, name: String, identifier: String) -> some View {
        if let photo {
            ProfilePhotoTapTarget(photo: photo, name: name, identifier: identifier) { self }
        } else {
            self
        }
    }
}

private struct ProfilePhotoTapTarget<Content: View>: View {
    let photo: Data
    let name: String
    let identifier: String
    @ViewBuilder let content: () -> Content
    @State private var request: ProfilePhotoRequest?

    var body: some View {
        Button { request = ProfilePhotoRequest(name: name, photo: photo) } label: { content() }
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

    var body: some View {
        NavigationStack {
            ProfilePhotoImage(data: request.photo) { image in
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
            } fallback: {
                ProgressView()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func resetZoom() {
        withAnimation(Motion.standard) {
            scale = 1
            baseScale = 1
            offset = .zero
            baseOffset = .zero
        }
    }
}
