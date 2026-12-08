package org.example.app.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.layout.Column
import kotlinx.coroutines.launch
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.ui.res.painterResource
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import org.example.app.R
import org.example.app.core.chats.Contact
import org.example.app.ui.Avatar
import org.example.app.ui.theme.appColors
import org.example.app.ui.usernameText

/**
 * Name, username, "Sign out" and "Delete account". Both actions run on the server first and wipe this device only
 * when that worked: with no connection the screen says "No connection", nothing is removed, and the person can try
 * again. The [viewModel] runs them, so a rotation neither loses one nor leaves the rows disabled with nothing running.
 */
@Composable
fun ProfileScreen(
    me: Contact,
    viewModel: ProfileViewModel,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    /** What the account has stored as its name ("" when unknown): "Edit name" starts from it, never from the fallback "You". */
    storedName: String = me.displayName,
    /** Opens "My QR code"; null hides the row. */
    onMyQr: (() -> Unit)? = null,
) {
    var confirm by rememberSaveable { mutableStateOf<String?>(null) }
    var choosingPhoto by rememberSaveable { mutableStateOf(false) }
    val context = androidx.compose.ui.platform.LocalContext.current
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val expectReturn = org.example.app.ui.lock.LocalExpectReturn.current
    val hasPhoto = org.example.app.profile.LocalProfilePhotos.current?.collectAsStateWithLifecycle()?.value?.get(me.id)?.photo != null
    val library = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) scope.launch {
            val bytes = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                try { context.contentResolver.openInputStream(uri)?.use { readAtMost(it, MAX_PICKED_BYTES) } } catch (e: Exception) { null }
            }
            if (bytes != null && bytes.isNotEmpty()) viewModel.setPhoto(bytes)
        }
    }
    val camera = androidx.activity.compose.rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.TakePicturePreview()) { bitmap ->
        if (bitmap != null) scope.launch {
            val bytes = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 95, it) }.toByteArray()
            }
            viewModel.setPhoto(bytes)
        }
    }
    val state by viewModel.state.collectAsStateWithLifecycle()
    val busy = state.busy != null

    SettingsPage(stringResource(R.string.settings_profile), onBack, modifier) {
        item {
            Column(Modifier.fillMaxWidth().padding(vertical = 24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                val change = stringResource(R.string.profile_change_photo)
                Box(Modifier.size(128.dp).clickable(enabled = !busy, onClickLabel = change, role = Role.Button) { choosingPhoto = true }) {
                    Avatar(me.displayName, size = 128.dp, colorKey = me.id)
                    Box(Modifier.align(Alignment.BottomEnd).size(40.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary), contentAlignment = Alignment.Center) {
                        Icon(painterResource(R.drawable.ic_camera), contentDescription = null, tint = MaterialTheme.colorScheme.onPrimary, modifier = Modifier.size(22.dp))
                    }
                }
                TextButton(onClick = { choosingPhoto = true }, enabled = !busy) { Text(stringResource(R.string.profile_change_photo)) }
                if (hasPhoto) TextButton(onClick = { viewModel.removePhoto() }, enabled = !busy) { Text(stringResource(R.string.profile_remove_photo)) }
                Text(
                    stringResource(R.string.profile_photo_visible_to_operator),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                    modifier = Modifier.padding(horizontal = 24.dp),
                )
            }
        }
        cardItem {
            row {
                val editLabel = stringResource(R.string.profile_edit_name)
                SettingsItem(
                    stringResource(R.string.ob_name),
                    Modifier.clickable(enabled = !busy, onClickLabel = editLabel, role = Role.Button) { viewModel.openNameEditor() },
                    icon = R.drawable.ic_person, iconTint = MaterialTheme.colorScheme.onSurfaceVariant,
                    value = me.displayName,
                    trailing = { Icon(painterResource(R.drawable.ic_edit), contentDescription = null, tint = MaterialTheme.colorScheme.primary) },
                )
            }
            row {
                SettingsItem(
                    stringResource(R.string.ob_username),
                    icon = R.drawable.ic_key, iconTint = MaterialTheme.colorScheme.onSurfaceVariant,
                    value = usernameText(me.username),
                )
            }
            if (onMyQr != null) row {
                SettingsItem(
                    stringResource(R.string.my_qr_title),
                    Modifier.clickable(role = Role.Button, onClick = onMyQr),
                    icon = R.drawable.ic_qr_scan, iconTint = MaterialTheme.colorScheme.onSurfaceVariant, chevron = true,
                )
            }
        }
        cardItem {
            row {
                val danger = appColors().danger
                val working = stringResource(R.string.profile_signing_out)
                SettingsItem(
                    stringResource(R.string.profile_sign_out),
                    Modifier.clickable(enabled = !busy, role = Role.Button) { confirm = SIGN_OUT },
                    icon = R.drawable.ic_logout, iconTint = danger, titleColor = danger,
                    trailing = if (state.busy == ProfileAction.SigningOut) ({
                        CircularProgressIndicator(Modifier.size(24.dp).semantics { contentDescription = working }, strokeWidth = 2.dp)
                    }) else null,
                )
            }
        }
        cardItem {
            row {
                val danger = appColors().danger
                val working = stringResource(R.string.profile_deleting)
                SettingsItem(
                    stringResource(R.string.profile_delete),
                    Modifier.clickable(enabled = !busy, role = Role.Button) { confirm = DELETE },
                    icon = R.drawable.ic_delete, iconTint = danger, titleColor = danger,
                    trailing = if (state.busy == ProfileAction.Deleting) ({
                        CircularProgressIndicator(Modifier.size(24.dp).semantics { contentDescription = working }, strokeWidth = 2.dp)
                    }) else null,
                )
            }
        }
        state.error?.let { message -> item { FooterText(stringResource(message), error = true) } }
    }

    if (choosingPhoto) AlertDialog(
        onDismissRequest = { choosingPhoto = false },
        title = { Text(stringResource(R.string.profile_change_photo)) },
        text = {
            Column {
                TextButton(onClick = {
                    choosingPhoto = false; expectReturn()
                    library.launch(androidx.activity.result.PickVisualMediaRequest(androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia.ImageOnly))
                }) { Text(stringResource(R.string.profile_photo_choose)) }
                TextButton(onClick = {
                    choosingPhoto = false; expectReturn()
                    try { camera.launch(null) } catch (e: android.content.ActivityNotFoundException) { }
                }) { Text(stringResource(R.string.profile_photo_take)) }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = { choosingPhoto = false }) { Text(stringResource(R.string.cancel)) } },
    )

    if (state.editingName) EditNameDialog(storedName, onSave = viewModel::saveName, onCancel = viewModel::closeNameEditor)

    when (confirm) {
        SIGN_OUT -> AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(stringResource(R.string.profile_sign_out_title)) },
            text = { Text(stringResource(R.string.profile_sign_out_confirm)) },
            confirmButton = { TextButton(onClick = { confirm = null; viewModel.signOut() }) { Text(stringResource(R.string.profile_sign_out)) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text(stringResource(R.string.cancel)) } },
        )
        DELETE -> AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(stringResource(R.string.profile_delete_title)) },
            text = { Text(stringResource(R.string.profile_delete_confirm)) },
            confirmButton = { TextButton(onClick = { confirm = null; viewModel.deleteAccount() }) { Text(stringResource(R.string.profile_delete)) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

/** At most [limit] bytes of [input], or null when there are more (nothing larger is ever held in memory). */
internal fun readAtMost(input: java.io.InputStream, limit: Int): ByteArray? {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    var total = 0
    while (true) {
        val n = input.read(buffer)
        if (n < 0) break
        total += n
        if (total > limit) return null
        out.write(buffer, 0, n)
    }
    return out.toByteArray()
}

internal const val MAX_PICKED_BYTES = 32 * 1024 * 1024
private const val SIGN_OUT = "signOut"
private const val DELETE = "delete"
