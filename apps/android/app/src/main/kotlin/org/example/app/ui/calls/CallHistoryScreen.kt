package org.example.app.ui.calls

import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Button
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.clickable
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import org.example.app.R
import org.example.app.core.chats.CallSummary
import org.example.app.core.chats.Chat
import org.example.app.core.chats.ChatStore
import org.example.app.core.chats.MessageContent
import org.example.app.core.chats.Contact
import org.example.app.ui.Avatar
import org.example.app.ui.relativeTimeText

/** One line of call history, taken from the call messages in chats. */
data class CallRecord(
    val id: String,
    val contactId: String,
    val name: String,
    val summary: CallSummary,
    val at: Instant,
    val isOutgoing: Boolean,
) {
    val isMissed: Boolean get() = summary == CallSummary.MissedAudio || summary == CallSummary.MissedVideo
    val isVideo: Boolean get() = summary == CallSummary.MissedVideo || summary is CallSummary.Video
}

class CallHistoryViewModel(private val store: ChatStore) : ViewModel() {
    private val _missedOnly = MutableStateFlow(false)
    val missedOnly: StateFlow<Boolean> = _missedOnly

    /** Calls recorded in chats and message requests, newest first. */
    val records: StateFlow<List<CallRecord>> =
        store.chats.map { read(it) }
            .stateIn(viewModelScope, SharingStarted.Eagerly, read(store.chats.value))

    fun setMissedOnly(value: Boolean) { _missedOnly.value = value }

    /** The people "New call" offers. */
    val contacts: StateFlow<List<Contact>> = store.contacts

    private fun read(chats: List<Chat>): List<CallRecord> =
        chats.flatMap { chat ->
            // A group chat has no calls: it has no one person to call back.
            val contactId = chat.contactId ?: return@flatMap emptyList()
            val name = store.contact(contactId)?.displayName ?: contactId
            chat.messages.mapNotNull { message ->
                val content = message.content as? MessageContent.Call ?: return@mapNotNull null
                CallRecord(message.id, contactId, name, content.summary, message.sentAt, message.senderId == store.me.id)
            }
        }.sortedByDescending { it.at }
}

/** The Calls tab: history with All and Missed chips, and a call-back button on each row. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CallHistoryScreen(
    viewModel: CallHistoryViewModel,
    onCall: (contactId: String, video: Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val records by viewModel.records.collectAsStateWithLifecycle()
    val missedOnly by viewModel.missedOnly.collectAsStateWithLifecycle()
    val shown = if (missedOnly) records.filter { it.isMissed } else records
    val scroll = TopAppBarDefaults.enterAlwaysScrollBehavior()
    var picking by rememberSaveable { mutableStateOf(false) }
    val people = viewModel.contacts.collectAsStateWithLifecycle().value.sortedBy { it.displayName.lowercase() }
    if (picking) NewCallSheet(people, onDismiss = { picking = false }, onCall = { id, video -> picking = false; onCall(id, video) })
    Scaffold(
        modifier.nestedScroll(scroll.nestedScrollConnection),
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        topBar = { TopAppBar(title = { Text(stringResource(R.string.tab_calls), fontWeight = FontWeight.SemiBold) }, scrollBehavior = scroll) },
        floatingActionButton = {
            FloatingActionButton(onClick = { picking = true }, containerColor = MaterialTheme.colorScheme.primary, contentColor = MaterialTheme.colorScheme.onPrimary) {
                Icon(painterResource(R.drawable.ic_call), contentDescription = stringResource(R.string.calls_new))
            }
        },
    ) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(bottom = 88.dp)) {
            item(key = "chips") {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = !missedOnly, onClick = { viewModel.setMissedOnly(false) }, label = { Text(stringResource(R.string.calls_filter_all)) })
                    FilterChip(selected = missedOnly, onClick = { viewModel.setMissedOnly(true) }, label = { Text(stringResource(R.string.calls_filter_missed)) })
                }
            }
            if (shown.isEmpty()) {
                item(key = "empty") {
                    Column(Modifier.fillMaxWidth().padding(horizontal = 48.dp, vertical = 64.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Box(Modifier.size(88.dp).background(MaterialTheme.colorScheme.primaryContainer, CircleShape), contentAlignment = Alignment.Center) {
                            Icon(painterResource(R.drawable.ic_call), contentDescription = null, Modifier.size(40.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer)
                        }
                        Text(stringResource(if (missedOnly) R.string.calls_empty_missed else R.string.calls_empty), style = MaterialTheme.typography.titleMedium)
                        if (!missedOnly) Button(onClick = { picking = true }) { Text(stringResource(R.string.calls_new)) }
                    }
                }
            }
            items(shown, key = { it.id }) { record -> CallRow(record, onCall) }
        }
    }
}

@Composable
private fun CallRow(record: CallRecord, onCall: (String, Boolean) -> Unit) {
    val color = if (record.isMissed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface
    val direction = when {
        record.summary == CallSummary.MissedAudio -> stringResource(R.string.preview_missed_audio_call)
        record.summary == CallSummary.MissedVideo -> stringResource(R.string.preview_missed_video_call)
        record.isOutgoing -> stringResource(R.string.calls_outgoing)
        else -> stringResource(R.string.calls_incoming)
    }
    val time = relativeTimeText(record.at)
    ListItem(
        modifier = Modifier.clickable(role = Role.Button, onClickLabel = stringResource(R.string.calls_call_back, record.name)) { onCall(record.contactId, record.isVideo) },
        leadingContent = { Avatar(record.name, size = 52.dp, colorKey = record.contactId) },
        headlineContent = { Text(record.name, color = color, maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium) },
        supportingContent = {
            Row(Modifier.semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                // Incoming points down-left, outgoing up-right; missed is red.
                Icon(
                    painterResource(if (record.isOutgoing) R.drawable.ic_arrow_up else R.drawable.ic_arrow_down),
                    contentDescription = null, modifier = Modifier.size(14.dp).rotate(45f),
                    tint = if (record.isMissed) color else MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    "$direction · $time", color = if (record.isMissed) color else MaterialTheme.colorScheme.onSurfaceVariant,
                    style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                )
            }
        },
        trailingContent = {
            IconButton(onClick = { onCall(record.contactId, record.isVideo) }) {
                Icon(
                    painterResource(if (record.isVideo) R.drawable.ic_videocam else R.drawable.ic_call),
                    contentDescription = stringResource(R.string.calls_call_back, record.name),
                    tint = MaterialTheme.colorScheme.primary,
                )
            }
        },
    )
}

/** "New call": every contact with an audio and a video button. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NewCallSheet(people: List<Contact>, onDismiss: () -> Unit, onCall: (String, Boolean) -> Unit) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Text(stringResource(R.string.calls_new_title), style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp))
        if (people.isEmpty()) {
            Text(stringResource(R.string.calls_new_empty), color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(24.dp))
        }
        LazyColumn(contentPadding = androidx.compose.foundation.layout.WindowInsets.navigationBars.asPaddingValues()) {
            items(people, key = { it.id }) { person ->
                ListItem(
                    leadingContent = { Avatar(person.displayName, size = 44.dp, colorKey = person.id) },
                    headlineContent = { Text(person.displayName, maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium) },
                    trailingContent = {
                        Row {
                            IconButton(onClick = { onCall(person.id, false) }, Modifier.size(48.dp)) {
                                Icon(painterResource(R.drawable.ic_call), contentDescription = stringResource(R.string.calls_audio_with, person.displayName), tint = MaterialTheme.colorScheme.primary)
                            }
                            IconButton(onClick = { onCall(person.id, true) }, Modifier.size(48.dp)) {
                                Icon(painterResource(R.drawable.ic_videocam), contentDescription = stringResource(R.string.calls_video_with, person.displayName), tint = MaterialTheme.colorScheme.primary)
                            }
                        }
                    },
                )
            }
        }
    }
}
