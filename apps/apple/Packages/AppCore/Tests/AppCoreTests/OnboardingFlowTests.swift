import Foundation
import Testing
@testable import AppCore

private let betaLink = InviteLink(host: "chat.example.org", code: "BETA-2026")

@Test func iPhoneDefaultServerPathWithInvite() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    #expect(f.step == .invite)
    f.acceptInvite(.defaultServer)
    #expect(f.step == .name)
    f.nameConfirmed()
    #expect(f.step == .email)
    f.accountSubmitted()
    #expect(f.step == .verifyEmail)
    f.emailVerified()
    #expect(f.step == .createPasskey)
    f.passkeyCreated()
    #expect(f.step == .done)
}

@Test func openServerSkipsInvite() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    #expect(f.step == .name)
}

@Test func defaultServerWithoutInvitesNeverReachesTheInviteStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified()
    f.passkeyCreated()
    #expect(f.step == .done)
    var g = OnboardingFlow(platform: .mac)
    g.getStarted(requiresInvite: false)
    g.nameConfirmed()
    g.back()
    g.back()
    #expect(g.step == .welcome)   // no invite step in the history either
}

@Test func otherServerWithoutInviteGoesToName() {
    var f = OnboardingFlow(platform: .iPhone)
    f.chooseOtherServer()
    #expect(f.step == .otherServer)
    f.acceptInvite(.address("chat.example.org"))
    #expect(f.step == .name)
    #expect(f.server == .address("chat.example.org"))
    f.back()
    #expect(f.step == .otherServer)
    f.back()
    #expect(f.step == .welcome)
}

@Test func otherServerThatNeedsAnInviteStaysUntilTheCodeIsAccepted() {
    var f = OnboardingFlow(platform: .iPhone)
    f.chooseOtherServer()
    // The view keeps the screen (server chip, "Invite code") until the code is accepted.
    #expect(f.step == .otherServer)
    f.acceptInvite(.address("chat.example.org"))
    #expect(f.step == .name)
    #expect(f.progress(passkeysSupported: true) == 0.4)
}

@Test func otherServerOnlyFromWelcome() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.chooseOtherServer()
    #expect(f.step == .name)
    var a = OnboardingFlow(platform: .android)
    a.chooseOtherServer()
    #expect(a.step == .welcome)
}


@Test func inviteLinkSkipsInviteStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.acceptInvite(.invite(betaLink))
    #expect(f.step == .name)
    #expect(f.server == .invite(betaLink))
}

@Test func backToWelcomeForgetsTheInviteLink() {
    // The link was checked on the welcome screen's "Get started"; coming back to Welcome forgets it.
    var f = OnboardingFlow(platform: .iPhone)
    f.acceptInvite(.invite(betaLink))
    #expect(f.step == .name)
    f.back()
    #expect(f.step == .welcome)
    #expect(f.server == nil)   // back at Welcome forgets the abandoned invite
    f.getStarted(requiresInvite: true)
    #expect(f.step == .invite)   // the default server's own policy decides
}

@Test func addressThatNeedsAnInviteStaysOnInviteThenContinues() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    #expect(f.step == .invite)
    // The view stays on the screen while the typed server wants a code; only the accepted code moves on.
    f.acceptInvite(.address("chat.example.org"))
    #expect(f.step == .name)
    #expect(f.server == .address("chat.example.org"))
}

@Test func addressWithoutInviteGoesStraightOn() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    f.acceptInvite(.address("chat.example.org"))
    #expect(f.step == .name)
}

@Test func acceptInviteOutsideWelcomeOrInviteDoesNothing() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.acceptInvite(.defaultServer)
    #expect(f.step == .name)
    #expect(f.server == nil)
}

@Test func androidCannotCreateAccount() {
    var f = OnboardingFlow(platform: .android)
    f.getStarted(requiresInvite: false)
    #expect(f.step == .welcome)
    f.acceptInvite(.invite(betaLink))
    #expect(f.step == .welcome)
}

@Test func macCanCreateAccount() {
    var f = OnboardingFlow(platform: .mac)
    #expect(f.canCreateAccount)
    f.getStarted(requiresInvite: false)
    #expect(f.step == .name)
}

@Test func macCanStillLink() {
    var f = OnboardingFlow(platform: .mac)
    f.alreadyHaveAccount()
    #expect(f.step == .linkDevice)
}

@Test func lostDevice() {
    var f = OnboardingFlow(platform: .iPhone)
    f.alreadyHaveAccount()
    f.noOldDevice()
    #expect(f.step == .lostDevice)
    f.linked()
    #expect(f.step == .done)
}

@Test func lostDeviceRecovered() {
    var f = OnboardingFlow(platform: .iPhone)
    f.alreadyHaveAccount()
    f.noOldDevice()
    f.recovered()
    #expect(f.step == .done)
}

@Test func noPasskeySkipsPasskeyStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified(passkeysSupported: false)
    #expect(f.step == .done)
}

@Test func passkeySupportedGoesToPasskeyStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified(passkeysSupported: true)
    #expect(f.step == .createPasskey)
}

@Test func usernameTakenAtSignUpReturnsToName() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    f.acceptInvite(.defaultServer)
    f.nameConfirmed()
    #expect(f.step == .email)
    f.usernameTaken()
    #expect(f.step == .name)
    // Back from the name still goes to the invite step, not to the email.
    f.back()
    #expect(f.step == .invite)
}

@Test func usernameTakenAfterTheCodeStepAlsoReturnsToName() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.usernameTaken()
    #expect(f.step == .name)
}

@Test func usernameTakenElsewhereDoesNothing() {
    var f = OnboardingFlow(platform: .iPhone)
    f.usernameTaken()
    #expect(f.step == .welcome)
}

@Test func changeEmailReturnsToEmail() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.changeEmail()
    #expect(f.step == .email)
    f.back()
    #expect(f.step == .name)
}

@Test func startAgainReturnsToEmailFromCodeAndFromPasskey() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    f.acceptInvite(.defaultServer)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified()
    #expect(f.step == .createPasskey)
    f.startSignUpAgain()
    #expect(f.step == .email)
    f.back()
    #expect(f.step == .name)

    var g = OnboardingFlow(platform: .iPhone)
    g.getStarted(requiresInvite: false)
    g.nameConfirmed()
    g.accountSubmitted()
    g.startSignUpAgain()
    #expect(g.step == .email)
}

@Test func startAgainOutsideSignUpDoesNothing() {
    var f = OnboardingFlow(platform: .iPhone)
    f.startSignUpAgain()
    #expect(f.step == .welcome)
}

@Test func backFromEveryStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: true)
    f.acceptInvite(.defaultServer)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified()
    #expect(f.step == .createPasskey)
    f.back(); #expect(f.step == .email)   // not the code step: the code was used up
    f.back(); #expect(f.step == .name)
    f.back(); #expect(f.step == .invite)
    f.back(); #expect(f.step == .welcome)
    f.back(); #expect(f.step == .welcome)
}

@Test func backFromSignInScreens() {
    var f = OnboardingFlow(platform: .iPhone)
    f.alreadyHaveAccount()
    f.noOldDevice()
    f.back(); #expect(f.step == .linkDevice)
    f.back(); #expect(f.step == .welcome)
}

@Test func backDoesNothingWhenDone() {
    var f = OnboardingFlow(platform: .iPhone)
    f.alreadyHaveAccount()
    f.linked()
    f.back()
    #expect(f.step == .done)
}

@Test func progressCountsOnlyThePersonsPath() {
    var f = OnboardingFlow(platform: .iPhone)
    #expect(f.progress(passkeysSupported: true) == nil)
    f.getStarted(requiresInvite: true)
    #expect(f.progress(passkeysSupported: true) == 0.2)
    f.acceptInvite(.defaultServer)
    #expect(f.progress(passkeysSupported: true) == 0.4)
    f.nameConfirmed()
    f.accountSubmitted()
    #expect(f.progress(passkeysSupported: true) == 0.8)
    #expect(f.progress(passkeysSupported: false) == 1.0)

    var g = OnboardingFlow(platform: .iPhone)
    g.getStarted(requiresInvite: false)
    #expect(g.progress(passkeysSupported: true) == 0.25)
    g.nameConfirmed()
    g.accountSubmitted()
    g.emailVerified()
    #expect(g.progress(passkeysSupported: true) == 1.0)
}

@Test func parseInvite() {
    #expect(InviteLink.parse(URL(string: "https://chat.example.org/invite/BETA-2026")!) == .init(host: "chat.example.org", code: "BETA-2026"))
    #expect(InviteLink.parse(URL(string: "https://chat.example.org:443/invite/BETA-2026")!) == .init(host: "chat.example.org", code: "BETA-2026"))
    #expect(InviteLink.parse(URL(string: "https://chat.example.org:8443/invite/BETA-2026")!) == .init(host: "chat.example.org:8443", code: "BETA-2026"))
    #expect(InviteLink.parse(URL(string: "https://chat.example.org/other/x")!) == nil)
    #expect(InviteLink.parse(URL(string: "http://chat.example.org/invite/BETA-2026")!) == nil)
    #expect(InviteLink.parse(URL(string: "https://chat.example.org/invite/abc")!) == nil)
}

@Test func inviteInputShapes() {
    #expect(InviteInput.parse("") == .empty)
    #expect(InviteInput.parse("   ") == .empty)
    #expect(InviteInput.parse(" BETA-2026 ") == .code("BETA-2026"))
    #expect(InviteInput.parse("https://chat.example.org/invite/BETA-2026") == .link(betaLink))
    #expect(InviteInput.parse("chat.example.org/invite/BETA-2026") == .link(betaLink))
    #expect(InviteInput.parse("https://chat.example.org/other") == .invalidLink)
    #expect(InviteInput.parse("http://chat.example.org/invite/BETA-2026") == .invalidLink)
    #expect(InviteInput.parse("https://chat.example.org/invite/abc") == .invalidLink)
    #expect(InviteInput.parse("chat.example.org") == .server("chat.example.org"))
    #expect(InviteInput.parse("chat.example.org:8443") == .server("chat.example.org:8443"))
    #expect(InviteInput.parse("localhost") == .server("localhost"))
    #expect(InviteInput.parse("LocalHost") == .server("LocalHost"))
}

@Test func usernameSuggestions() {
    #expect(UsernameSuggestion.from("Maya") == "maya")
    #expect(UsernameSuggestion.from("Maya Hasan") == "mayahasan")
    #expect(UsernameSuggestion.from("  Ana-Maria  ") == "anamaria")
    #expect(UsernameSuggestion.from("José Ångström") == "joseangstrom")
    #expect(UsernameSuggestion.from("3rd Eye_1") == "rdeye_1")
    #expect(UsernameSuggestion.from("") == nil)
    #expect(UsernameSuggestion.from("12 34") == nil)
    #expect(UsernameSuggestion.from("Al") == nil)
    #expect(UsernameSuggestion.from("😀😀😀") == nil)
    let long = String(repeating: "a", count: 50)
    #expect(UsernameSuggestion.from(long)?.count == 32)
}

#if canImport(Darwin)
/// The system transliterator is only available on Apple platforms (see `UsernameSuggestion`).
@Test func usernameSuggestionsTransliterate() {
    #expect(UsernameSuggestion.from("Дмитрий") == "dmitrij")
    #expect(UsernameSuggestion.from("মায়া") != nil)
}
#endif

@Test func usernameWithDigits() {
    #expect(UsernameSuggestion.withDigits("maya", 7) == "maya07")
    #expect(UsernameSuggestion.withDigits("maya", 42) == "maya42")
    #expect(UsernameSuggestion.withDigits("maya", 142) == "maya42")
    #expect(UsernameSuggestion.withDigits(String(repeating: "a", count: 32), 5).count == 32)
}

@MainActor @Test func usernames() async {
    let a = SampleAccountService()
    #expect(await a.checkUsername("yourname") == .available)
    #expect(await a.checkUsername("riya") == .taken)
    #expect(await a.checkUsername("1abc") == .invalid)
    #expect(await a.checkUsername("ab") == .invalid)
    #expect(await a.checkUsername("Upper") == .invalid)
}

@Test func backFromCodeStepGoesToEmail() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    #expect(f.step == .verifyEmail)
    f.back()
    #expect(f.step == .email)
}

@Test func backFromPasskeyNeverLandsOnTheCodeStep() {
    var f = OnboardingFlow(platform: .iPhone)
    f.getStarted(requiresInvite: false)
    f.nameConfirmed()
    f.accountSubmitted()
    f.emailVerified()
    f.back()
    #expect(f.step == .email)
    f.accountSubmitted()
    #expect(f.step == .verifyEmail)
}

@Test func backToWelcomeForgetsOtherServer() {
    var f = OnboardingFlow(platform: .iPhone)
    f.chooseOtherServer()
    f.acceptInvite(.address("chat.example.org"))
    f.back()
    f.back()
    #expect(f.step == .welcome)
    #expect(f.server == nil)
}
