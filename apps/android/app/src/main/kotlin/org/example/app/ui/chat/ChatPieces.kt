package org.example.app.ui.chat

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import org.example.app.R
import org.example.app.core.chats.ChatTimeline
import org.example.app.core.chats.Contact
import org.example.app.core.chats.DayLabel
import org.example.app.ui.Avatar

/** The centred chip above the first message of a day: "Today", "Yesterday" or the medium date. */
@Composable
internal fun DateChip(day: LocalDate, today: LocalDate = LocalDate.now(), modifier: Modifier = Modifier) {
    val label = when (ChatTimeline.dayLabel(day, today)) {
        DayLabel.Today -> stringResource(R.string.chat_today)
        DayLabel.Yesterday -> stringResource(R.string.chat_yesterday)
        DayLabel.Date -> DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(LocalConfiguration.current.locales[0]).format(day)
    }
    SystemLine(label, modifier.padding(vertical = 2.dp))
}

/** The line above the first message that was unread when the chat opened: a centred pill in the accent colour. */
@Composable
internal fun UnreadLine(modifier: Modifier = Modifier) {
    Box(modifier.fillMaxWidth().padding(vertical = 8.dp), contentAlignment = Alignment.Center) {
        Surface(shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.primaryContainer) {
            Text(
                stringResource(R.string.chat_unread_messages), Modifier.padding(horizontal = 14.dp, vertical = 4.dp),
                style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onPrimaryContainer,
            )
        }
    }
}

/** Accept, Block and Report in place of the composer on a message request. */
@Composable
internal fun RequestBar(onAccept: () -> Unit, onBlock: () -> Unit, onReport: () -> Unit, modifier: Modifier = Modifier) {
    var confirm by rememberSaveable { mutableStateOf<String?>(null) }
    val addLabel = stringResource(R.string.request_add_label)
    val blockLabel = stringResource(R.string.request_block_label)
    val reportLabel = stringResource(R.string.request_report_label)
    Surface(modifier.fillMaxWidth().testTag("request.bar"), color = MaterialTheme.colorScheme.surfaceVariant) {
        Row(Modifier.padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(
                stringResource(R.string.request_not_in_contacts), style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f),
            )
            TextButton(onClick = onAccept, modifier = Modifier.testTag("request.add").semantics { contentDescription = addLabel }) {
                Text(stringResource(R.string.chat_request_accept))
            }
            TextButton(onClick = { confirm = "block" }, modifier = Modifier.testTag("request.block").semantics { contentDescription = blockLabel }) {
                Text(stringResource(R.string.chat_request_block))
            }
            TextButton(onClick = { confirm = "report" }, modifier = Modifier.testTag("request.report").semantics { contentDescription = reportLabel }) {
                Text(stringResource(R.string.chat_request_report))
            }
        }
    }
    when (confirm) {
        "block" -> AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(stringResource(R.string.block_title)) },
            confirmButton = { TextButton(onClick = { confirm = null; onBlock() }) { Text(stringResource(R.string.chat_request_block)) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text(stringResource(R.string.cancel)) } },
        )
        "report" -> AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(stringResource(R.string.report_title)) },
            text = { Text(stringResource(R.string.report_body)) },
            confirmButton = { TextButton(onClick = { confirm = null; onReport() }) { Text(stringResource(R.string.chat_request_report)) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

/** Contacts a text can be forwarded to. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ForwardSheet(contacts: List<Contact>, onPick: (Contact) -> Unit, onDismiss: () -> Unit) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.padding(bottom = 16.dp)) {
            Text(stringResource(R.string.chat_forward_to), Modifier.padding(horizontal = 16.dp, vertical = 8.dp), style = MaterialTheme.typography.titleMedium)
            LazyColumn {
                items(contacts, key = { it.id }) { contact ->
                    ListItem(
                        modifier = Modifier.clickable(role = Role.Button) { onPick(contact) },
                        leadingContent = { Avatar(contact.displayName, size = 40.dp, colorKey = contact.id) },
                        headlineContent = { Text(contact.displayName) },
                    )
                }
            }
        }
    }
}

/**
 * "Delete message?" (spec 2026-12-06 R6). With [everyone] it offers stacked "Delete for everyone", "Delete for me" and Cancel;
 * otherwise a body saying it is removed from this device only, and "Delete for me" and Cancel.
 */
@Composable
internal fun DeleteDialog(everyone: Boolean, onForEveryone: () -> Unit, onForMe: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.message_delete_title)) },
        text = if (everyone) null else ({ Text(stringResource(R.string.chat_delete_local_only)) }),
        confirmButton = {
            if (everyone) {
                Column(horizontalAlignment = Alignment.End) {
                    TextButton(onClick = onForEveryone) { Text(stringResource(R.string.chat_delete_for_everyone), color = MaterialTheme.colorScheme.error) }
                    TextButton(onClick = onForMe) { Text(stringResource(R.string.chat_delete_for_me), color = MaterialTheme.colorScheme.error) }
                    TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) }
                }
            } else {
                TextButton(onClick = onForMe) { Text(stringResource(R.string.chat_delete_for_me), color = MaterialTheme.colorScheme.error) }
            }
        },
        dismissButton = if (everyone) null else ({ TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }),
    )
}
