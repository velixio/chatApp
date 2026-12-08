import Foundation
import UserNotifications

extension AppModel {
    /// The photo picked on the Name step, waiting for the account to exist. Cleared when it is saved.
    @MainActor static var pendingSignUpPhoto: SignUpPhoto?

    /// Saves the photo picked during sign-up through the Settings path (`setMyPhoto(_:fullJPEG:)`: the full-size
    /// upload, the profile and the server-visible small copy). Waits (up to 20 s) for the own name to be stored,
    /// which is when the profile has a version and the live store is in place. Silent on failure: the photo can be
    /// set again in Settings.
    func savePendingSignUpPhoto() async {
        guard let photo = Self.pendingSignUpPhoto else { return }
        for _ in 0..<40 {
            if !chatStore.myStoredName.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard Self.pendingSignUpPhoto == photo else { return }
        Self.pendingSignUpPhoto = nil
        _ = await setMyPhoto(photo.small, fullJPEG: photo.full)
    }
}

extension AppModel {
    /// The chat list has appeared for the first time after sign-up (or after linking): ask for notifications
    /// with the system prompt. It asks only while the answer is still undecided, so it is once for good. When
    /// notifications are allowed the app then registers for push.
    func askForNotificationsOnFirstList() async {
        Task { await savePendingSignUpPhoto() }
        guard !isUITesting else { return }
        let center = UNUserNotificationCenter.current()
        let current = await center.notificationSettings()
        if current.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        await registerForPushIfAllowed()
    }
}
