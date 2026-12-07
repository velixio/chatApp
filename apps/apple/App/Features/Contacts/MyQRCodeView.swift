import AppCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// "My QR code": the code for `https://<host>/u/<username>`, the username under it, and Share.
struct MyQRCodeView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let url = model.myProfileLinkURL {
                    VStack(spacing: 14) {
                        QRCodeView(text: url.absoluteString)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                            .frame(maxWidth: 260)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("My QR code")
                            .accessibilityAddTraits(.isImage)
                            .accessibilityIdentifier("myqr.code")
                        Text(model.me.displayName)
                            .font(.title3.weight(.semibold))
                        Text("@\(model.me.username)")
                            .foregroundStyle(AppColor.textSecondary)
                            .accessibilityIdentifier("myqr.username")
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 24).fill(AppColor.surfaceRaised))
                    Text("Anyone who scans this can add you.")
                        .font(.footnote)
                        .foregroundStyle(AppColor.textSecondary)
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("myqr.share")
                    Button {
                        copy(url.absoluteString)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("myqr.copy")
                } else if model.me.username.isEmpty {
                    ProgressView().accessibilityIdentifier("myqr.loading")
                } else {
                    ContentUnavailableView("Your code isn't ready", systemImage: "qrcode")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("My QR code")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 440)
        #endif
    }
}

/// A row for the profile page that opens "My QR code".
struct MyQRCodeRow: View {
    let model: AppModel
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("My QR code", systemImage: "qrcode")
        }
        .foregroundStyle(.primary)
        .formRowButton(accent: false)
        .accessibilityIdentifier("profile.qr")
        .sheet(isPresented: $showing) { MyQRCodeView(model: model) }
    }
}
