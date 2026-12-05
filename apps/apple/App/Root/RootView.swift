import SwiftUI

/// Onboarding until the account is ready, then the main app.
struct RootView: View {
    @Bindable var model: AppModel
    @AppStorage("appearance") private var appearance = AppearanceChoice.system.rawValue
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        Group {
            if model.lock.coversContent {
                // Locked: only the cover. No chat view exists in the hierarchy (the call screen below is separate).
                LockCoverView(lock: model.lock)
            } else if model.hasBrokenSetup {
                // Blocking: a build without its shared groups can neither sign in nor show sample chats.
                ContentUnavailableView {
                    Label("App isn't set up right", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Reinstall the app.")
                }
                .accessibilityIdentifier("setup.broken")
            } else if model.onboarding.step == .done {
                signedInRoot
                    .task { await model.askForNotificationsOnFirstList() }
            } else {
                OnboardingView(model: model)
            }
        }
        .environment(\.expectReturn, { [lock = model.lock] in lock.expectReturn() })
        .environment(\.profilePhoto, { [model] id in model.profilePhoto(for: id) })
        .environment(\.cancelExpectReturn,{ [lock = model.lock] in lock.cancelExpectedReturn() })
        .preferredColorScheme(AppearanceChoice(rawValue: appearance)?.colorScheme)
        .linkHandling(model)
        .alert("This device was removed from your account.", isPresented: $model.deviceRemovedAlert) {
            Button("OK", role: .cancel) {}
        }
        .alert("Calls aren't available on this server.", isPresented: $model.callsOffAlert) {
            Button("OK", role: .cancel) {}
        }
        .alert("Account suspended. Contact the server owner.", isPresented: $model.callsSuspendedAlert) {
            Button("OK", role: .cancel) {}
        }
        .alert("Your chats couldn't be opened", isPresented: $model.liveStoreUnavailable) {
            Button("Try again") { Task { await model.retryLiveStore() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Try again. If it keeps happening, quit and reopen the app.")
        }
        #if os(iOS)
        .fullScreenCover(isPresented: isCallPresented) {
            CallView(model: model)
        }
        #else
        .onChange(of: model.activeCall != nil) { _, hasCall in
            if hasCall { openWindow(id: "call") }
        }
        #endif
    }

    @ViewBuilder private var signedInRoot: some View {
        #if os(macOS)
        MacRootView(model: model)
        #else
        MainTabView(model: model)
        #endif
    }

    private var isCallPresented: Binding<Bool> {
        Binding(
            get: { model.activeCall != nil },
            set: { presented in
                if !presented {
                    if model.activeCall?.isEnded == false { model.calls.end() }
                    model.dismissEndedCall()
                }
            }
        )
    }
}
