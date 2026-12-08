package org.example.app.ui.onboarding

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.expandVertically
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.material3.TextButton
import androidx.compose.runtime.produceState
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.example.app.profile.ProfilePhoto
import org.example.app.ui.settings.MAX_PICKED_BYTES
import org.example.app.ui.settings.readAtMost
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.example.app.R
import org.example.app.core.account.AccountError
import org.example.app.core.account.UsernameCheck

/**
 * Name: a live avatar letter, one field, and the username that writes itself from the name as a chip. Tapping the chip
 * (or having no suggestion) opens the username as a second field with the same live check.
 */
@Composable
fun NameScreen(
    draft: SignUpDraft,
    usernameCheck: UsernameCheck?,
    error: AccountError?,
    onName: (String) -> Unit,
    onUsername: (String) -> Unit,
    onContinue: () -> Unit,
    photoRejected: Boolean = false,
    onPhoto: (ByteArray) -> Unit = {},
    onRemovePhoto: () -> Unit = {},
) {
    val context = androidx.compose.ui.platform.LocalContext.current
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val picker = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) scope.launch {
            val bytes = withContext(Dispatchers.IO) {
                try { context.contentResolver.openInputStream(uri)?.use { readAtMost(it, MAX_PICKED_BYTES) } } catch (e: Exception) { null }
            }
            if (bytes != null && bytes.isNotEmpty()) onPhoto(bytes)
        }
    }

    val nameFocus = remember { FocusRequester() }
    val usernameFocus = remember { FocusRequester() }
    var editing by rememberSaveable { mutableStateOf(error.isUsernameFieldError() || draft.usernameEdited) }
    val noSuggestion = draft.username.isEmpty() && draft.name.trim().length >= 3
    val showField = editing || noSuggestion || error.isUsernameFieldError()
    val ready = draft.name.isNotBlank() && usernameCheck == UsernameCheck.Available
    LaunchedEffect(Unit) { if (editing || error.isUsernameFieldError()) usernameFocus.requestFocus() else nameFocus.requestFocus() }
    LaunchedEffect(error) { if (error.isUsernameFieldError()) { editing = true } }

    StepPage(
        footer = { PrimaryButton(stringResource(R.string.ob_continue), onContinue, enabled = ready) },
    ) {
        Avatar(
            draft.name, draft.photo?.small,
            onClick = { picker.launch(androidx.activity.result.PickVisualMediaRequest(androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia.ImageOnly)) },
            Modifier.align(Alignment.CenterHorizontally).padding(bottom = if (draft.photo != null || photoRejected) 4.dp else 20.dp),
        )
        if (draft.photo != null) {
            TextButton(onClick = onRemovePhoto, modifier = Modifier.align(Alignment.CenterHorizontally).padding(bottom = 8.dp)) { Text(stringResource(R.string.profile_remove_photo)) }
        }
        if (photoRejected) ErrorLine(stringResource(R.string.profile_photo_error), Modifier.align(Alignment.CenterHorizontally).padding(bottom = 12.dp))
        StepTitle(stringResource(R.string.ob_name_title), Modifier.padding(bottom = 20.dp), centered = true)
        StepField(
            value = draft.name, onValueChange = onName, label = stringResource(R.string.ob_name), focusRequester = nameFocus,
            keyboardOptions = fieldKeyboard(KeyboardType.Text, ImeAction.Done).copy(capitalization = KeyboardCapitalization.Words),
            keyboardActions = KeyboardActions(onDone = { if (ready) onContinue() }),
        )
        Column(Modifier.fillMaxWidth().animateContentSize(tween(220))) {
            AnimatedVisibility(
                visible = !showField && draft.username.isNotEmpty(),
                enter = fadeIn(tween(220)) + expandVertically(tween(220)), exit = fadeOut(tween(120)) + shrinkVertically(tween(120)),
            ) {
                UsernameChip(draft.username, usernameCheck, Modifier.padding(top = 12.dp)) { editing = true }
            }
            if (showField) {
                LaunchedEffect(Unit) { if (editing) usernameFocus.requestFocus() }
                StepField(
                    value = draft.username, onValueChange = onUsername, label = stringResource(R.string.ob_username),
                    modifier = Modifier.padding(top = 12.dp), focusRequester = usernameFocus, ltr = true,
                    isError = usernameCheck == UsernameCheck.Taken || usernameCheck == UsernameCheck.Invalid || error.isUsernameFieldError(),
                    keyboardOptions = fieldKeyboard(KeyboardType.Ascii, ImeAction.Done, autoCorrect = false).copy(capitalization = KeyboardCapitalization.None),
                    keyboardActions = KeyboardActions(onDone = { if (ready) onContinue() }),
                    trailing = {
                        Box(Modifier.padding(end = 16.dp).size(22.dp), contentAlignment = Alignment.Center) {
                            when {
                                draft.username.isEmpty() -> {}
                                usernameCheck == null -> CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                                usernameCheck == UsernameCheck.Available ->
                                    Icon(painterResource(R.drawable.ic_check), contentDescription = null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.primary)
                            }
                        }
                    },
                )
                val message = when (usernameCheck) {
                    UsernameCheck.Taken -> stringResource(R.string.ob_username_taken)
                    UsernameCheck.Invalid -> stringResource(R.string.ob_username_invalid)
                    UsernameCheck.Unknown -> stringResource(R.string.ob_username_unknown)
                    else -> error?.takeIf { it.isUsernameFieldError() }?.let { accountErrorText(it) }
                }
                if (message != null) ErrorLine(message, Modifier.padding(top = 10.dp))
            }
        }
        AccountErrorText(error.takeUnless { it.isUsernameFieldError() }, Modifier.padding(top = 10.dp))
    }
}

/**
 * The 76 dp circle: the chosen photo, else the first letter of the name as it is typed, a person outline while empty.
 * Tap to choose a photo; a small camera badge sits at its bottom trailing corner.
 */
@Composable
private fun Avatar(name: String, photo: ByteArray?, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val letter = name.trim().firstOrNull()?.uppercaseChar()?.toString()
    val image by produceState<ImageBitmap?>(null, photo) {
        value = if (photo == null) null else withContext(Dispatchers.Default) { ProfilePhoto.bitmap(photo)?.asImageBitmap() }
    }
    val label = stringResource(R.string.profile_photo_choose)
    Box(modifier.size(76.dp).clickable(onClickLabel = label, role = Role.Button, onClick = onClick).semantics { contentDescription = label }) {
        Box(
            Modifier.fillMaxSize().clip(CircleShape).background(MaterialTheme.colorScheme.primaryContainer),
            contentAlignment = Alignment.Center,
        ) {
            val shown = image
            if (shown != null) Image(shown, contentDescription = null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            else if (letter != null) Text(letter, fontSize = 32.sp, fontWeight = FontWeight.Bold, color = MaterialTheme.colorScheme.primary)
            else Icon(painterResource(R.drawable.ic_person), contentDescription = null, Modifier.size(38.dp), tint = MaterialTheme.colorScheme.primary)
        }
        Box(
            Modifier.align(Alignment.BottomEnd).size(26.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary),
            contentAlignment = Alignment.Center,
        ) {
            Icon(painterResource(R.drawable.ic_camera), contentDescription = null, tint = MaterialTheme.colorScheme.onPrimary, modifier = Modifier.size(14.dp))
        }
    }
}

/** "@maya" with its state: a small spinner while checking, a tick when free, the error colour when taken or not allowed. */
@Composable
private fun UsernameChip(username: String, check: UsernameCheck?, modifier: Modifier, onClick: () -> Unit) {
    val bad = check == UsernameCheck.Taken || check == UsernameCheck.Invalid
    val tint = if (bad) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary
    val container = if (bad) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.primaryContainer
    val handle = org.example.app.ui.usernameText(username)
    val state = when {
        check == null -> stringResource(R.string.ob_chip_checking, handle)
        bad -> stringResource(R.string.ob_chip_taken, handle)
        else -> stringResource(R.string.ob_chip_available, handle)
    }
    val edit = stringResource(R.string.ob_chip_edit)
    Row(
        modifier.clip(RoundedCornerShape(16.dp)).background(container)
            .clickable(onClickLabel = edit, role = Role.Button, onClick = onClick)
            .semantics { contentDescription = state; liveRegion = LiveRegionMode.Polite }
            .padding(horizontal = 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Text(handle, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = tint)
        when {
            check == null -> CircularProgressIndicator(Modifier.size(12.dp), strokeWidth = 1.5.dp, color = tint)
            check == UsernameCheck.Available -> Icon(painterResource(R.drawable.ic_check), contentDescription = null, Modifier.size(14.dp), tint = tint)
            else -> {}
        }
    }
}
