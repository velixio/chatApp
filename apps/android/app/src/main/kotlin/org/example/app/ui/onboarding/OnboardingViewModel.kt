package org.example.app.ui.onboarding

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import org.example.app.core.account.AccountError
import org.example.app.core.account.AccountService
import org.example.app.core.account.DevicePlatform
import org.example.app.core.account.InviteInput
import org.example.app.core.account.InviteLink
import org.example.app.core.account.Latinizer
import org.example.app.core.account.LinkCode
import org.example.app.core.account.LinkRequest
import org.example.app.core.account.OnboardingFlow
import org.example.app.core.account.OnboardingStep
import org.example.app.core.account.ServerAddress
import org.example.app.core.account.ServerChoice
import org.example.app.core.account.SignUpProgress
import org.example.app.core.account.UsernameSuggestion
import org.example.app.core.account.UsernameCheck
import java.time.Instant

/** Longest scanned or pasted text read at all (a QR code holds about 3 KB). */
private const val MAX_INPUT_LENGTH = 2048

/** Random-digit tries when the suggested username is taken. */
private const val MAX_SUGGESTION_RETRIES = 3

data class OnboardingUiState(
    val step: OnboardingStep = OnboardingStep.Welcome,
    val canCreateAccount: Boolean = true,
    val serverHost: String = "",
    /** The server in use is not the default one: Sign in then shows "Server" with Change. */
    val customServer: Boolean = false,
    val supportsPasskeys: Boolean = true,
    val busy: Boolean = false,
    val error: AccountError? = null,
    val usernameCheck: UsernameCheck? = null,
    val linkCode: LinkCode? = null,
    val linkExpired: Boolean = false,
    /** Linked, but no contact list arrived: the screen says "Contacts weren't copied". */
    val contactsNotCopied: Boolean = false,
    val recoveryCodeSent: Boolean = false,
    /** Sign in without the old device: the email field (and then the code) is showing instead of the two choices. */
    val emailEntry: Boolean = false,
    /** Typed on Name and Email; shown again after Back or "Start again". */
    val draft: SignUpDraft = SignUpDraft(),
    /** Where this step sits on the sign-up path (for the bar beside Back); null on other steps. */
    val progress: SignUpProgress? = null,
    /** True when the last step change went back, so the screens slide the other way. */
    val backward: Boolean = false,
    /** A server typed on Invite that needs an invite: shown as a chip above the field. */
    val inviteServer: String? = null,
    /** The Invite field held something that looks like a link but is not an invite link. */
    val notInviteLink: Boolean = false,
    /** Counts failed server calls; the code screens clear and shake on each one, even two of the same kind in a row. */
    val failures: Int = 0,
    /** The picture chosen on Name could not be used: the screen says so. */
    val photoRejected: Boolean = false,
)

/** The optional profile photo chosen on Name: the small JPEG shown and uploaded to the server, and the full-size copy (null when none could be made). */
class SignUpPhoto(val small: ByteArray, val full: ByteArray?)

/**
 * What was typed on Name and Email. [usernameEdited] is true once the person typed in the username field themselves:
 * from then on the name no longer rewrites it.
 */
data class SignUpDraft(
    val name: String = "",
    val username: String = "",
    val email: String = "",
    val usernameEdited: Boolean = false,
    val photo: SignUpPhoto? = null,
)

/**
 * Drives the welcome, sign-up, linking and lost-device screens over [AccountService] and [OnboardingFlow].
 * [saved] keeps the link code on screen across a recreated view model.
 */
class OnboardingViewModel(
    private val service: AccountService,
    platform: DevicePlatform = DevicePlatform.Android,
    private val saved: SavedStateHandle = SavedStateHandle(),
    /** The phone's transliterator, for the username suggestion; none by default. */
    private val latinizer: Latinizer = Latinizer.None,
    /** How long typing pauses before the username is looked at; tests use 0. */
    private val debounceMs: Long = 300,
    /** Makes the chosen picture into the profile photo copies; the Settings photo rules by default. Runs off the main thread. */
    private val photoPreparer: (ByteArray) -> SignUpPhoto? = ::prepareSignUpPhoto,
) : ViewModel() {
    private val flow = OnboardingFlow(platform)
    private val _state = MutableStateFlow(snapshot().copy(linkCode = restoreLinkCode()))
    val state: StateFlow<OnboardingUiState> = _state.asStateFlow()
    private var linkJob: Job? = null
    private var usernameJob: Job? = null
    private var lastDepth = 0

    private fun restoreLinkCode(): LinkCode? {
        val text = saved.get<String>(KEY_LINK_TEXT) ?: return null
        val until = saved.get<Long>(KEY_LINK_UNTIL) ?: return null
        return LinkCode(text, Instant.ofEpochSecond(until))
    }

    private fun saveLinkCode(code: LinkCode?) {
        saved[KEY_LINK_TEXT] = code?.qrText
        saved[KEY_LINK_UNTIL] = code?.expiresAt?.epochSecond
    }

    private fun snapshot() = OnboardingUiState(
        step = flow.step,
        canCreateAccount = flow.canCreateAccount,
        serverHost = (service.currentServer ?: service.defaultServer).host,
        customServer = isCustomServer(),
        supportsPasskeys = service.supportsPasskeys,
        progress = flow.progress(service.supportsPasskeys),
    )

    private fun isCustomServer() = service.currentServer?.let { it.host != service.defaultServer.host } ?: false

    private fun publish(change: (OnboardingUiState) -> OnboardingUiState = { it }) {
        val backward = flow.depth < lastDepth
        lastDepth = flow.depth
        _state.update {
            change(
                it.copy(
                    step = flow.step, serverHost = (service.currentServer ?: service.defaultServer).host, customServer = isCustomServer(),
                    supportsPasskeys = service.supportsPasskeys, busy = false,
                    progress = flow.progress(service.supportsPasskeys), backward = backward,
                ),
            )
        }
        ensureUsernameCheck()
    }

    /**
     * The username on Name has no answer (the server changed, or the person came back to the step): ask again. An answer is
     * only ever for the server it came from.
     */
    private fun ensureUsernameCheck() {
        val s = _state.value
        val name = s.draft.username
        if (s.step != OnboardingStep.Name || name.isEmpty() || s.usernameCheck != null || usernameJob?.isActive == true) return
        usernameJob = viewModelScope.launch {
            val result = lookUp(name)
            if (_state.value.draft.username != name) return@launch
            _state.update { it.copy(usernameCheck = result) }
        }
    }

    /** The service is now on another server: an earlier answer about a username does not apply to it. */
    private fun serverChanged() {
        usernameJob?.cancel()
        _state.update { it.copy(usernameCheck = null) }
    }

    /** Runs [block] with the busy flag set; an [AccountError] becomes the error shown on the step. */
    private fun run(block: suspend () -> Unit) {
        _state.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            try {
                block()
                publish()
            } catch (e: CancellationException) {
                throw e
            } catch (e: AccountError) {
                publish { it.copy(error = e, failures = it.failures + 1) }
            }
        }
    }

    /**
     * "Get started": reads the default server's policy (the button shows its busy state) to know whether Invite comes first.
     * An invite link that was already opened skips both.
     */
    fun getStarted() {
        if (flow.server is ServerChoice.Invite) { flow.getStarted(requiresInvite = false); publish { it.copy(error = null) }; return }
        run {
            val policy = service.connect(service.defaultServer.host)
            flow.getStarted(policy.requiresInvite)
        }
    }

    /** "Other server" on Welcome: the address screen. */
    fun otherServer() { flow.otherServer(); publish { it.copy(error = null, notInviteLink = false, inviteServer = null) } }

    /**
     * The field on "Other server": a server address (a link, or an invite code once the server's chip shows, also work).
     * A bare word such as "myserver" is read as an address here, not as a code.
     */
    fun submitOtherServer(text: String): Boolean {
        if (_state.value.inviteServer == null && !text.contains("/invite/")) {
            val address = ServerAddress.parse(text)
            if (address == null) { _state.update { it.copy(error = AccountError.InvalidServerAddress) }; return false }
            connectServer(address)
            return true
        }
        return submitInvite(text)
    }

    /** Asks the server for its policy: one that needs an invite shows its chip and waits for a code; one that does not goes on. */
    private fun connectServer(address: ServerAddress) = run {
        val host = address.connectText
        val policy = service.connect(host)
        serverChanged()
        flow.serverChosen(host, policy.requiresInvite)
        _state.update { it.copy(inviteServer = if (policy.requiresInvite) address.hostPort else null, notInviteLink = false) }
    }

    fun alreadyHaveAccount() {
        // After an abandoned "Other server" the link code must be made on the default server.
        if (isCustomServer()) {
            run {
                service.connect(service.defaultServer.host)
                serverChanged()
                flow.alreadyHaveAccount()
            }
            return
        }
        flow.alreadyHaveAccount()
        publish { it.copy(error = null) }
    }
    fun noOldDevice() { linkJob?.cancel(); flow.noOldDevice(); publish { it.copy(error = null) } }

    fun back() {
        // Inside "Sign in" without the old device, Back first undoes the code, then the email field.
        if (flow.step == OnboardingStep.LostDevice) {
            val s = _state.value
            if (s.recoveryCodeSent) { _state.update { it.copy(recoveryCodeSent = false, error = null) }; return }
            if (s.emailEntry && s.supportsPasskeys) { _state.update { it.copy(emailEntry = false, error = null) }; return }
        }
        linkJob?.cancel()
        flow.back()
        val toWelcome = flow.step == OnboardingStep.Welcome
        if (toWelcome) usernameJob?.cancel()
        // The server is not reconnected here: Get started and I have an account connect to the default themselves, and a
        // connect left running in the background could finish after a later "Other server" and undo it.
        publish {
            it.copy(
                error = null, recoveryCodeSent = false, emailEntry = false, notInviteLink = false,
                // Back on Invite the chip shows whatever other server the phone is connected to: a typed code goes to that one.
                inviteServer = when (flow.step) {
                    OnboardingStep.Invite -> if (isCustomServer()) service.currentServer?.host else null
                    OnboardingStep.OtherServer -> it.inviteServer
                    else -> null
                },
                // Welcome is the start: nothing typed before it, and no answer about a username, is kept.
                draft = if (toWelcome) SignUpDraft() else it.draft,
                usernameCheck = if (toWelcome) null else it.usernameCheck,
            )
        }
    }

    /** Clears the error shown on the step, once the person edits what it was about. */
    fun clearError() = _state.update { it.copy(error = null, notInviteLink = false) }

    /** The one field on Invite: a code, an invite link or a server address. False when there was nothing to read. */
    fun submitInvite(text: String): Boolean {
        if (text.length > MAX_INPUT_LENGTH) { _state.update { it.copy(notInviteLink = true) }; return false }
        when (val input = InviteInput.parse(text)) {
            InviteInput.Empty -> return false
            InviteInput.NotAnInviteLink -> _state.update { it.copy(notInviteLink = true, error = null) }
            InviteInput.BadAddress -> _state.update { it.copy(error = AccountError.InvalidServerAddress, notInviteLink = false) }
            is InviteInput.Link -> run {
                val link = input.link
                val host = ServerAddress.parse(link.host!!)?.connectText ?: throw AccountError.InvalidServerAddress
                service.connect(host)
                serverChanged()
                service.redeemInvite(link.code)
                flow.inviteLinkOpened(link)
                _state.update { it.copy(notInviteLink = false) }
            }
            is InviteInput.Server -> connectServer(input.address)
            is InviteInput.Code -> run {
                service.redeemInvite(input.code)
                flow.inviteAccepted()
            }
        }
        return true
    }

    /** The server chip on Invite: its remove button goes back to the default server. */
    fun clearInviteServer() = run {
        service.connect(service.defaultServer.host)
        serverChanged()
        flow.serverCleared()
        _state.update { it.copy(inviteServer = null) }
    }

    /** A typed server address, or null (and an error on the step) when it breaks [ServerAddress]'s rules. */
    private fun validAddress(text: String): String? {
        val address = ServerAddress.parse(text)
        if (address == null) _state.update { it.copy(error = AccountError.InvalidServerAddress, busy = false) }
        return address?.connectText
    }

    fun nameChanged(name: String) {
        _state.update { it.copy(draft = it.draft.copy(name = name), error = null) }
        if (_state.value.draft.usernameEdited) return
        usernameJob?.cancel()
        val base = UsernameSuggestion.from(name, latinizer)
        if (base == null) {
            _state.update { it.copy(draft = it.draft.copy(username = ""), usernameCheck = null) }
            return
        }
        _state.update { it.copy(draft = it.draft.copy(username = base), usernameCheck = null) }
        usernameJob = viewModelScope.launch {
            delay(debounceMs)
            var candidate: String = base
            // Taken: the name with two random digits, up to three times.
            for (attempt in 0..MAX_SUGGESTION_RETRIES) {
                // Never overwrite what the person typed: look again after every suspension.
                if (usernameTyped()) return@launch
                val result = lookUp(candidate)
                if (usernameTyped() || _state.value.draft.username != candidate) return@launch
                if (result != UsernameCheck.Taken || attempt == MAX_SUGGESTION_RETRIES) {
                    _state.update { it.copy(usernameCheck = result) }
                    return@launch
                }
                candidate = UsernameSuggestion.withDigits(base)
                _state.update { it.copy(draft = it.draft.copy(username = candidate), usernameCheck = null) }
            }
        }
    }

    /** A picture was chosen on Name: it is made into the profile photo off the main thread; one that cannot be used shows an error. */
    fun photoPicked(source: ByteArray) {
        viewModelScope.launch(kotlinx.coroutines.Dispatchers.Default) {
            val photo = photoPreparer(source)
            _state.update { it.copy(draft = if (photo != null) it.draft.copy(photo = photo) else it.draft, photoRejected = photo == null) }
        }
    }

    fun removePhoto() = _state.update { it.copy(draft = it.draft.copy(photo = null), photoRejected = false) }

    /**
     * Saves the chosen photo once the signed-in services are open, through [sink] (the Settings photo flow: small copy to
     * the server, full copy kept). Runs once; a failure is dropped, the photo can be set again in Settings.
     */
    suspend fun savePhoto(sink: suspend (small: ByteArray, full: ByteArray?) -> Unit) {
        val photo = _state.value.draft.photo ?: return
        _state.update { it.copy(draft = it.draft.copy(photo = null)) }
        try { sink(photo.small, photo.full) } catch (e: CancellationException) { throw e } catch (e: Exception) { }
    }

    private fun usernameTyped() = _state.value.draft.usernameEdited

    /** The username field was typed in: the check follows after a short pause; an invalid one is flagged at once. */
    fun usernameChanged(text: String) {
        val username = text.lowercase().filter { !it.isWhitespace() }
        usernameJob?.cancel()
        _state.update { it.copy(draft = it.draft.copy(username = username, usernameEdited = true), error = null) }
        when {
            username.isEmpty() -> _state.update { it.copy(usernameCheck = null) }
            !UsernameCheck.isValid(username) -> _state.update { it.copy(usernameCheck = UsernameCheck.Invalid) }
            else -> {
                _state.update { it.copy(usernameCheck = null) }
                usernameJob = viewModelScope.launch {
                    delay(debounceMs)
                    val result = lookUp(username)
                    // A later edit has already replaced this one: its result is stale.
                    if (_state.value.draft.username != username) return@launch
                    _state.update { it.copy(usernameCheck = result) }
                }
            }
        }
    }

    private suspend fun lookUp(name: String): UsernameCheck =
        if (!UsernameCheck.isValid(name)) UsernameCheck.Invalid
        else try { service.checkUsername(name) } catch (e: CancellationException) { throw e } catch (e: AccountError) { UsernameCheck.Unknown }

    fun emailChanged(email: String) = _state.update { it.copy(draft = it.draft.copy(email = email), error = null) }

    /** Name's Continue: needs a name and an available username. */
    fun submitName() {
        val s = _state.value
        if (s.draft.name.isBlank() || s.usernameCheck != UsernameCheck.Available) return
        flow.nameEntered()
        publish { it.copy(error = null) }
    }

    /**
     * Email's Continue: the same sign-up call as before, with name, username and email. A username that was taken or is
     * not allowed (someone was quicker) goes back to Name with the username open and the error under it.
     */
    fun submitEmail() {
        if (_state.value.busy) return
        val d = _state.value.draft
        _state.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            try {
                service.startSignUp(d.name.trim(), d.username, d.email.trim())
                flow.accountSubmitted()
                publish()
            } catch (e: CancellationException) {
                throw e
            } catch (e: AccountError) {
                if (e == AccountError.UsernameTaken || e == AccountError.InvalidUsername) {
                    flow.usernameRejected()
                    publish {
                        it.copy(
                            error = e, draft = it.draft.copy(usernameEdited = true),
                            usernameCheck = if (e == AccountError.UsernameTaken) UsernameCheck.Taken else UsernameCheck.Invalid,
                        )
                    }
                } else {
                    publish { it.copy(error = e) }
                }
            }
        }
    }

    fun verifyEmail(code: String) {
        // Two events in one frame must not send the code twice.
        if (_state.value.busy) return
        run {
            service.verifyEmail(code)
            flow.emailVerified()
            // No passkey for this server or phone: the email code is the sign-in, so the passkey step never shows.
            if (!service.supportsPasskeys) {
                service.finishSignUpWithEmailCode()
                flow.passkeySkipped()
            }
        }
    }

    /** "Start again" after [AccountError.SignupExpired]: back to Email with the typed details kept. */
    fun startAgain() {
        flow.restartSignUp()
        publish { it.copy(error = null) }
    }

    fun createPasskey() = run {
        service.finishSignUp()
        flow.passkeyCreated()
    }

    /** "Use email codes instead" and the no-passkey Continue: finishes sign-up without registering a passkey. */
    fun useEmailCodeInstead() = run {
        service.finishSignUpWithEmailCode()
        flow.passkeySkipped()
    }

    /**
     * Shows a link code when the linking screen opens, but only if none is on screen or being
     * waited for: opening the screen again (rotation) must not replace the code the other phone
     * may already be scanning. A code restored from [saved] is waited on, not remade.
     */
    fun ensureLinking() {
        if (linkJob?.isActive == true) return
        val restored = _state.value.linkCode
        if (restored == null || !restored.expiresAt.isAfter(Instant.now()) || _state.value.linkExpired) { startLinking(); return }
        linkJob = viewModelScope.launch { awaitLinkApproval() }
    }

    private suspend fun awaitLinkApproval() {
        try {
            val result = service.waitForLinkApproval()
            saveLinkCode(null)
            flow.linked()
            publish { it.copy(contactsNotCopied = !result.contactsCopied) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: AccountError) {
            publish { it.copy(error = if (e == AccountError.LinkExpired) null else e, linkExpired = e == AccountError.LinkExpired) }
        }
    }

    /** New device: show the code and wait for the other phone to approve it. */
    fun startLinking() {
        linkJob?.cancel()
        saveLinkCode(null)
        _state.update { it.copy(busy = true, error = null, linkExpired = false, linkCode = null) }
        linkJob = viewModelScope.launch {
            try {
                val code = service.makeLinkCode()
                saveLinkCode(code)
                _state.update { it.copy(linkCode = code, busy = false) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: AccountError) {
                publish { it.copy(error = e) }
                return@launch
            }
            awaitLinkApproval()
        }
    }

    fun changeLinkServer(text: String) {
        val host = validAddress(text) ?: return
        run {
            service.connect(host)
            startLinking()
        }
    }

    /** "Use email code" on the lost-device screen: shows the email field. */
    fun useEmailCode() = _state.update { it.copy(emailEntry = true, error = null) }

    /** "Change" under the code cells: back to the email field. */
    fun changeRecoveryEmail() = _state.update { it.copy(recoveryCodeSent = false, error = null) }

    fun signInWithPasskey() = run {
        service.signInWithPasskey()
        flow.recovered()
    }

    fun sendRecoveryCode(email: String) = run {
        service.sendRecoveryCode(email.trim())
        _state.update { it.copy(recoveryCodeSent = true) }
    }

    fun recover(email: String, code: String) = run {
        service.recover(email.trim(), code)
        flow.recovered()
    }

    override fun onCleared() { linkJob?.cancel() }

    private companion object {
        const val KEY_LINK_TEXT = "linkText"
        const val KEY_LINK_UNTIL = "linkUntil"
    }
}

data class LinkApprovalUiState(
    val request: LinkRequest? = null,
    val busy: Boolean = false,
    val error: AccountError? = null,
    val approved: Boolean = false,
    /** Approved, but the snapshot was too large to send: the screen says the new device starts without its contacts. */
    val snapshotNotSent: Boolean = false,
    /** Counts rejected scans; the screen re-creates its scanner on each, so it reads again. */
    val rejections: Int = 0,
)

/**
 * The approving phone: read the scanned code, show who is asking, then approve. The service runs the one
 * strong-biometric check inside `approveLink`; this view model has no prompt of its own, so the person is asked
 * once. Nothing is sent if the host is wrong or the check fails.
 */
class LinkApprovalViewModel(
    private val service: AccountService,
    private val nowMillis: () -> Long = System::currentTimeMillis,
) : ViewModel() {
    private val _state = MutableStateFlow(LinkApprovalUiState())
    val state: StateFlow<LinkApprovalUiState> = _state.asStateFlow()
    private var lastRejected: String? = null
    private var lastRejectedAt = 0L

    /** Called with the text of a scanned QR code; the service refuses other servers and expired codes. */
    fun scanned(text: String) {
        if (_state.value.busy || _state.value.request != null) return
        // The same wrong picture arrives in every frame; read it again only after a pause.
        if (text == lastRejected && nowMillis() - lastRejectedAt < REPEAT_IGNORE_MS) return
        if (text.length > MAX_INPUT_LENGTH) { reject(text, AccountError.LinkExpired); return }
        _state.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            try {
                val request = service.linkRequest(text)
                _state.update { it.copy(request = request, busy = false) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: AccountError) {
                reject(text, e)
            }
        }
    }

    private fun reject(text: String, error: AccountError) {
        lastRejected = text.take(MAX_INPUT_LENGTH)
        lastRejectedAt = nowMillis()
        _state.update { it.copy(error = error, busy = false, rejections = it.rejections + 1) }
    }

    fun approve() {
        val request = _state.value.request ?: return
        if (_state.value.busy) return
        _state.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            try {
                val result = service.approveLink(request)
                _state.update { it.copy(approved = true, busy = false, snapshotNotSent = !result.snapshotSent) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: AccountError) {
                // A cancelled check is not an error to show.
                _state.update { it.copy(error = if (e == AccountError.Cancelled) null else e, busy = false) }
            }
        }
    }

    /** Forget the scanned code so the person can scan again. */
    fun reset() { _state.value = LinkApprovalUiState(rejections = _state.value.rejections) }

    private companion object {
        const val REPEAT_IGNORE_MS = 2_000L
    }
}

private fun prepareSignUpPhoto(source: ByteArray): SignUpPhoto? =
    org.example.app.profile.ProfilePhoto.prepare(source)?.let { SignUpPhoto(it, org.example.app.profile.ProfilePhoto.prepareFull(source)) }
