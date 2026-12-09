import AppCore
import SwiftUI

struct LinkedDevicesView: View {
    @Bindable var model: AppModel
    @State private var showingScanner = false
    @State private var deviceToRemove: DeviceInfo?
    @State private var removeError: AccountError?

    var body: some View {
        List {
            Section {
                ForEach(model.linkedDevices) { device in
                    HStack(spacing: 12) {
                        Image(systemName: device.platform.symbolName)
                            .font(.title2)
                            .foregroundStyle(AppColor.onAccentContainer)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(AppColor.accentContainer))
                            .accessibilityLabel(device.platform.displayName)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            if device.isThisDevice {
                                Text("This device · Active now").font(.caption).foregroundStyle(AppColor.textSecondary)
                            } else {
                                Text(device.lastActive, style: .relative).font(.caption).foregroundStyle(AppColor.textSecondary)
                            }
                        }
                        Spacer(minLength: 8)
                        if !device.isThisDevice {
                            Button("Remove", systemImage: "trash", role: .destructive) { deviceToRemove = device }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .foregroundStyle(AppColor.danger)
                                .accessibilityLabel(Text("Remove \(device.name)"))
                                .accessibilityIdentifier("devices.remove.\(device.id)")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    #if os(iOS)
                    .swipeActions {
                        if !device.isThisDevice {
                            Button("Remove", role: .destructive) { deviceToRemove = device }
                        }
                    }
                    #endif
                }
            } header: {
                Text("Devices that can read your messages")
            }
            #if os(iOS)
            Section {
                Button("Link a device", systemImage: "qrcode.viewfinder") { showingScanner = true }
                    .formRowButton()
                    .accessibilityIdentifier("devices.link")
            } footer: {
                Text("On the new device, choose “I have an account”.")
            }
            #endif
        }
        .navigationTitle("Linked devices")
        .task { await model.refreshDevices() }
        .refreshable { await model.refreshDevices() }
        .sheet(isPresented: $showingScanner) {
            ScanLinkCodeView(model: model)
        }
        .confirmationDialog(
            Text("Remove \(deviceToRemove?.name ?? "")?"),
            isPresented: Binding(get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }),
            titleVisibility: .visible,
            presenting: deviceToRemove
        ) { device in
            Button("Remove", role: .destructive) { Task { removeError = await model.removeDevice(id: device.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It's signed out and gets no new messages.")
        }
        .alert(removeError?.message ?? "", isPresented: Binding(get: { removeError == .suspended }, set: { if !$0 { removeError = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

/// Scan the new device's code, show who is asking, then approve.
private struct ScanLinkCodeView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var request: LinkRequest?
    @State private var error: AccountError?
    /// Bumped after a rejected code so the camera scans again.
    @State private var attempt = 0
    /// Approved, but the contact list was too large to send.
    @State private var snapshotNotSent = false

    var body: some View {
        NavigationStack {
            Group {
                if let request {
                    LinkApprovalView(request: request, approve: { await approve(request) }, cancel: { dismiss() })
                } else {
                    VStack(spacing: 12) {
                        QRScannerView(onCode: { text in
                            Task { await read(text) }
                        }, attempt: attempt)
                        Text("Scan the code on your new device")
                            .multilineTextAlignment(.center)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        AccountErrorText(error: error)
                    }
                    .padding()
                }
            }
            .navigationTitle("Link a device")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("Device linked", isPresented: $snapshotNotSent) {
                Button("OK", role: .cancel) { dismiss() }
            } message: {
                Text("The new device starts without its contacts.")
            }
        }
    }

    private func read(_ text: String) async {
        do throws(AccountError) {
            request = try await model.account.linkRequest(qrText: text)
            error = nil
        } catch {
            self.error = error
            // The scanner stops after one code: give the person a moment to see the message, then scan again.
            try? await Task.sleep(for: .seconds(1.5))
            attempt += 1
        }
    }

    /// Returns the error to show, or `nil` on success. On success it dismisses, or first says the new
    /// device starts without its contacts when they were too large to send.
    private func approve(_ request: LinkRequest) async -> AccountError? {
        let approval: LinkApproval
        do throws(AccountError) {
            approval = try await model.account.approveLink(request)
        } catch {
            return error == .cancelled ? nil : error
        }
        await model.refreshDevices()
        if approval.snapshotSent {
            dismiss()
        } else {
            snapshotNotSent = true
        }
        return nil
    }
}
