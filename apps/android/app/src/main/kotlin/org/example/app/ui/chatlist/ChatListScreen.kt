package org.example.app.ui.chatlist

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import org.example.app.core.account.ConnectionStatus
import org.example.app.ui.PlaceholderRows
import org.example.app.ui.theme.Motion
import org.example.app.ui.theme.pressScale
import org.example.app.ui.theme.rememberReduceMotion
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.ui.Alignment
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.TopAppBar
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import org.example.app.R

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatListScreen(
    viewModel: ChatListViewModel,
    onOpenChat: (String) -> Unit,
    onNewChat: () -> Unit,
    onSearch: () -> Unit,
    modifier: Modifier = Modifier,
    onOpenArchive: () -> Unit = {},
    /** The chat open beside the list (two panes); null leaves every row unselected, as in one pane. */
    selectedChatId: String? = null,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val snackbar = remember { SnackbarHostState() }
    val actions = rememberChatRowActions(viewModel, snackbar)
    var menuOpen by rememberSaveable { mutableStateOf(false) }
    val reduce = rememberReduceMotion()
    val hideOnScroll = rememberHideOnScroll()
    Scaffold(
        modifier = modifier,
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.tab_chats), fontWeight = FontWeight.SemiBold) },
                actions = {
                    IconButton(onClick = onSearch) {
                        Icon(painterResource(R.drawable.ic_search), contentDescription = stringResource(R.string.search_action))
                    }
                    Box {
                        IconButton(onClick = { menuOpen = true }) {
                            Icon(painterResource(R.drawable.ic_more), contentDescription = stringResource(R.string.more_options))
                        }
                        DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.mark_all_read)) },
                                onClick = { menuOpen = false; viewModel.markAllRead() },
                                modifier = Modifier.semantics { role = Role.Button },
                            )
                        }
                    }
                },
            )
        },
        snackbarHost = { SnackbarHost(snackbar) },
        floatingActionButton = {
            // Hides while the list scrolls down and comes back on the way up; reacts to a press with a small shrink.
            val pressSource = remember { MutableInteractionSource() }
            AnimatedVisibility(visible = hideOnScroll.visible.value, enter = Motion.popIn(reduce), exit = Motion.popOut(reduce)) {
                FloatingActionButton(
                    onClick = onNewChat, containerColor = MaterialTheme.colorScheme.primary, contentColor = MaterialTheme.colorScheme.onPrimary,
                    interactionSource = pressSource, modifier = Modifier.pressScale(pressSource, 0.94f),
                ) {
                    Icon(painterResource(R.drawable.ic_chats), contentDescription = stringResource(R.string.new_chat))
                }
            }
        },
    ) { padding ->
        Column(Modifier.padding(padding)) {
            // The banner slides in and out; it keeps the last notice while it leaves.
            val lastNotice = remember { arrayOf(state.status) }
            if (state.status != ConnectionStatus.Connected) lastNotice[0] = state.status
            AnimatedVisibility(
                visible = state.status != ConnectionStatus.Connected,
                enter = expandVertically(Motion.standard(reduce)) + fadeIn(Motion.standard(reduce)),
                exit = shrinkVertically(Motion.exit(reduce)) + fadeOut(Motion.exit(reduce)),
            ) { ConnectionBanner(lastNotice[0]) }
            FolderChips(state.folders, state.selectedFolderId, viewModel::select, Modifier.padding(vertical = 4.dp))
            if (!state.loaded) {
                // First load: rows in the shape of chat rows, not a spinner.
                PlaceholderRows(Modifier.weight(1f))
                return@Column
            }
            if (state.rows.isEmpty() && state.archivedRows.isEmpty()) {
                Column(Modifier.weight(1f).fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                    Icon(painterResource(R.drawable.ic_chats), contentDescription = null, modifier = Modifier.size(64.dp), tint = MaterialTheme.colorScheme.primary)
                    Text(
                        stringResource(R.string.chat_list_empty), style = MaterialTheme.typography.titleMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 16.dp),
                    )
                    Button(onClick = onNewChat, modifier = Modifier.padding(top = 16.dp)) { Text(stringResource(R.string.chat_list_start)) }
                }
                return@Column
            }
            LazyColumn(Modifier.weight(1f).nestedScroll(hideOnScroll.connection)) {
                if (state.archivedRows.isNotEmpty()) {
                    item(key = "archived") {
                        // One item for a screen reader: "Archived, N".
                        val archivedLabel = stringResource(R.string.archived_row) + ", " + state.archivedRows.size +
                            if (state.archivedUnread > 0) ", " + stringResource(R.string.unread_badge, state.archivedUnread) else ""
                        ListItem(
                            modifier = Modifier.clickable(role = Role.Button, onClick = onOpenArchive)
                                .clearAndSetSemantics {
                                    contentDescription = archivedLabel
                                    role = Role.Button
                                    onClick { onOpenArchive(); true }
                                },
                            leadingContent = { Icon(painterResource(R.drawable.ic_archive), contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant) },
                            headlineContent = { Text(stringResource(R.string.archived_row)) },
                            trailingContent = {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                    // Unread chats in the archive, in a neutral colour: archived chats do not shout.
                                    if (state.archivedUnread > 0) UnreadBadge(state.archivedUnread, muted = true)
                                    Text(state.archivedRows.size.toString(), color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            },
                        )
                    }
                }
                items(state.rows, key = { it.chatId }) { row ->
                    // A chat that gets a message moves to the top, a pinned one to its place: the row slides, the list does not.
                    SwipeableChatRow(
                        row, inArchive = false, actions = actions, onClick = { onOpenChat(row.chatId) }, selected = selectedChatId?.let { it == row.chatId },
                        modifier = Modifier.animateItem(
                            fadeInSpec = Motion.standard(reduce), placementSpec = Motion.standard(reduce), fadeOutSpec = Motion.exit(reduce),
                        ),
                    )
                }
            }
        }
    }
}

/** The row actions for a list screen: a refused sixth pin shows "You can pin up to 5 chats." in [snackbar]. */
@Composable
internal fun rememberChatRowActions(viewModel: ChatListViewModel, snackbar: SnackbarHostState): ChatRowActions {
    val scope = rememberCoroutineScope()
    val pinLimit = stringResource(R.string.pin_limit)
    return remember(viewModel, snackbar, pinLimit) {
        ChatRowActions(
            setPinned = viewModel::setPinned,
            setMuted = viewModel::setMuted,
            setArchived = viewModel::setArchived,
            markRead = viewModel::markRead,
            markUnread = viewModel::markUnread,
            delete = viewModel::deleteChat,
            onPinRefused = { scope.launch { snackbar.showSnackbar(pinLimit) } },
        )
    }
}
