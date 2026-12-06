package org.example.app.ui.chat

import androidx.compose.foundation.lazy.itemsIndexed
import org.example.app.ui.media.AttachChoice
import android.content.ClipData
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.ui.platform.testTag
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import org.example.app.ui.theme.appColors
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.material3.Surface
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.Animatable
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import org.example.app.ui.theme.Haptics
import org.example.app.ui.theme.Motion
import org.example.app.ui.theme.pressScale
import org.example.app.ui.theme.rememberReduceMotion
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.time.ZoneId
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import org.example.app.R
import org.example.app.core.chats.ChatRow
import org.example.app.core.chats.ChatSearch
import org.example.app.core.chats.MessageHit
import org.example.app.core.chats.ChatTimeline
import org.example.app.core.chats.MediaState
import org.example.app.core.chats.MessageAction
import org.example.app.core.chats.MessageActions
import org.example.app.core.chats.MessageContent
import org.example.app.core.chats.SendProblem
import org.example.app.core.groups.GroupRuns
import org.example.app.core.settings.MediaKind
import org.example.app.ui.Avatar
import org.example.app.ui.lock.LocalExpectReturn
import org.example.app.ui.media.AttachmentOpener
import org.example.app.ui.media.AudioManagerFocus
import org.example.app.ui.media.rememberAttachmentPickers
import org.example.app.ui.media.rememberVoiceControls
import org.example.app.ui.media.MediaActions
import org.example.app.ui.media.MediaHost
import org.example.app.ui.media.PhotoCache
import org.example.app.ui.media.MediaPlayerEngine
import org.example.app.ui.media.MediaViewerScreen
import org.example.app.ui.media.ViewerItem
import org.example.app.core.chats.isVideo
import org.example.app.ui.media.SendPreviewScreen
import org.example.app.core.chats.Picked
import org.example.app.core.chats.SendPlan
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.listSaver
import org.example.app.ui.media.VoicePlayer
import org.example.app.ui.previewText

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatScreen(
    viewModel: ChatViewModel,
    myId: String,
    onBack: () -> Unit,
    onOpenInfo: () -> Unit,
    /** Null hides the call buttons (no live calls before E6). */
    onCall: ((video: Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    /** Message request bar. */
    onAccept: () -> Unit = {},
    /** Called with the contact to block; the screen shows an error instead when the chat cannot be resolved. */
    onBlock: (contactId: String) -> Unit = {},
    onReport: () -> Unit = {},
    /** A text was forwarded: open the chat it went to. */
    onForward: (chatId: String) -> Unit = {},
    /** A message to scroll to and highlight when the screen opens (a search hit). */
    highlightMessageId: String? = null,
    /** Decrypts a downloaded photo, file or voice message so it can be shown; null shows placeholders only. */
    opener: AttachmentOpener? = null,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val peer by viewModel.peer.collectAsStateWithLifecycle()
    val selection by viewModel.selection.collectAsStateWithLifecycle()
    var confirmSelectionDelete by remember { mutableStateOf(false) }
    androidx.activity.compose.BackHandler(enabled = selection.active) { viewModel.clearSelection() }
    androidx.compose.runtime.DisposableEffect(viewModel) { onDispose { viewModel.leftChat(); viewModel.clearSelection() } }
    // On screen and in the foreground: messages that arrive now are read. Paused (another screen, the home button): they are not.
    androidx.lifecycle.compose.LifecycleResumeEffect(viewModel) {
        viewModel.setVisible(true)
        onPauseOrDispose { viewModel.setVisible(false) }
    }
    val list = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    val zone = remember { ZoneId.systemDefault() }

    val messages = state.messages
    // Newest at the bottom: the list is reversed, so index 0 is the newest row.
    val rowsNewestFirst = remember(messages) { ChatTimeline.rows(messages, viewModel.firstUnreadId, zone).asReversed() }
    val rowsRef by rememberUpdatedState(rowsNewestFirst)
    val byId = remember(messages) { messages.associateBy { it.id } }
    val byIdRef by rememberUpdatedState(byId)
    val newest = messages.lastOrNull()
    val reduce = rememberReduceMotion()
    val haptic = LocalHapticFeedback.current
    // Which message rises into place: the one that arrives while the chat is open (see ArrivalTracker).
    val arrivals = remember { ArrivalTracker() }
    arrivals.open(newest?.id)
    // The other person is typing (one to one or in a group): a bubble with three dots sits under the last message.
    val peerTyping = peer?.let { it.typing || it.typers.isNotEmpty() } == true
    var typingRow by remember { mutableStateOf(false) }
    var bottomBeforeTyping by remember { mutableStateOf(true) }

    // Group chat: who is who. The profiles flow is read so a name or photo that arrives redraws the sender lines.
    val isGroup = state.chat?.isGroup == true
    @Suppress("UNUSED_VARIABLE") val profilesNow by viewModel.profiles.collectAsStateWithLifecycle()
    val blockedNow by viewModel.blockedIds.collectAsStateWithLifecycle()
    val someone = stringResource(R.string.group_someone)
    fun nameOfMember(id: String) = viewModel.senderName(id) ?: someone
    val youLabel = stringResource(R.string.you)
    var pollSheet by rememberSaveable { mutableStateOf(false) }
    val runs = remember(rowsNewestFirst) { BubbleRuns.positions(rowsNewestFirst.asReversed()) }
    val senderLines = remember(rowsNewestFirst, isGroup) { if (isGroup) GroupRuns.senderLineIds(rowsNewestFirst.asReversed(), myId) else emptySet() }
    var shownBlocked by rememberSaveable { mutableStateOf<List<String>>(emptyList()) }
    var infoFor by rememberSaveable { mutableStateOf<String?>(null) }

    var replying by rememberSaveable { mutableStateOf<String?>(null) }
    var editing by rememberSaveable { mutableStateOf<String?>(null) }
    var text by rememberSaveable { mutableStateOf(viewModel.draft()) }
    val composerPreview = rememberComposerPreview(text, editing != null)
    var menuFor by remember { mutableStateOf<String?>(null) }
    // The message whose menu is open lifts and the rest dims; the effect stays in the list until the menu has closed.
    val menuProgress = animateFloatAsState(if (menuFor != null) 1f else 0f, Motion.quick(reduce), label = "menuDim")
    var menuTarget by remember { mutableStateOf<String?>(null) }
    var menuLive by remember { mutableStateOf(false) }
    LaunchedEffect(menuFor) {
        if (menuFor != null) { menuTarget = menuFor; menuLive = true } else { delay(Motion.QUICK_MS + 60L); menuLive = false }
    }
    var listBounds by remember { mutableStateOf<androidx.compose.ui.unit.IntRect?>(null) }
    var confirmDelete by rememberSaveable { mutableStateOf<String?>(null) }
    var forwardText by rememberSaveable { mutableStateOf<String?>(null) }
    var highlighted by remember { mutableStateOf<String?>(null) }
    var blockError by remember { mutableStateOf(false) }
    var searching by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    // Search inside this chat: the hits (newest first, null while looking), the one shown, and where the list was.
    var results by remember { mutableStateOf<List<MessageHit>?>(null) }
    var current by rememberSaveable { mutableStateOf<Int?>(null) }
    var restoreTo by remember { mutableStateOf<Pair<Int, Int>?>(null) }

    // Media: the decoded photos live as long as this screen, and so does the one-line notice at the bottom.
    val context = LocalContext.current
    val resources = LocalResources.current
    val snackbar = remember { SnackbarHostState() }
    var notice by remember { mutableStateOf<Int?>(null) }
    LaunchedEffect(notice) {
        notice?.let {
            snackbar.showSnackbar(resources.getString(it))
            notice = null
        }
    }
    LaunchedEffect(viewModel) {
        viewModel.sendProblem.collect {
            if (it != null) {
                notice = if (it == SendProblem.Reason.TooBig) R.string.media_file_too_big else R.string.media_file_unreadable
                viewModel.sendProblemShown()
            }
        }
    }
    val photos = remember { PhotoCache() }
    DisposableEffect(photos) { onDispose { photos.clear() } }
    var viewingPhoto by rememberSaveable { mutableStateOf<String?>(null) }
    val expectReturn by rememberUpdatedState(LocalExpectReturn.current)
    val mediaActions = remember(context, opener) { MediaActions(context, opener, scope, notify = { notice = it }, expectReturn = { expectReturn() }) }
    // Photos and videos wait on the preview (caption, Send) before anything is staged or uploaded.
    var previewItems by rememberSaveable(stateSaver = PickedListSaver) { mutableStateOf<List<Picked>>(emptyList()) }
    var previewProblem by remember { mutableStateOf<Int?>(null) }
    val pickers = rememberAttachmentPickers(
        onAttachment = viewModel::sendAttachment,
        notify = { notice = it },
        onPicked = { items ->
            previewItems = items
            previewProblem = viewModel.refusalFor(items)?.let(::refusalText)
        },
    )
    val voiceControls = rememberVoiceControls(chatKey = "$myId/${viewModel.chatId}", onNote = { viewModel.sendAttachment(it.path, MediaKind.Voice) }, notify = { notice = it })
    val capture by voiceControls.capture.state.collectAsState()
    val voiceHint by voiceControls.capture.hint.collectAsState()
    // One voice message plays at a time; it stops when the screen is left or the app goes to the background.
    val voice = remember(opener) { VoicePlayer(scope, opener, MediaPlayerEngine.factory, focus = AudioManagerFocus(context)) }
    DisposableEffect(voice) { onDispose { voice.release() } }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { voice.stop() }
    val mediaHost = remember(opener, photos, mediaActions, voice) {
        MediaHost(
            opener, photos,
            onOpenPhoto = { viewingPhoto = it },
            onOpenFile = mediaActions::openFile,
            onShareFile = mediaActions::shareFile,
            voice = voice,
            uploads = viewModel.uploadProgress,
            onCancelUpload = viewModel::cancelUpload,
        )
    }

    // Jump to a message, loading older pages first if it is not loaded. Gives up quietly when history ends before it.
    suspend fun jumpTo(id: String) {
        try {
            if (!viewModel.ensureLoaded(id)) return
            viewModel.state.first { s -> s.messages.any { it.id == id } }
            var frames = 0
            while (rowsRef.none { it.key == id } && frames++ < 60) androidx.compose.runtime.withFrameNanos { }
            val index = rowsRef.indexOfFirst { it.key == id }
            if (index < 0) return
            // The list is reversed, so a negative offset moves the row up from the bottom edge, towards the middle.
            list.animateScrollToItem(index + (if (typingRow) 1 else 0), -(list.layoutInfo.viewportSize.height / 3))
        } finally {
            // Scrolled, gave up or cancelled: say where the list is, then let trimming resume. Never left set.
            viewModel.finishJump()
            viewModel.setAtBottom(list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset == 0)
        }
        highlighted = id
        delay(HIGHLIGHT_MS)
        if (highlighted == id) highlighted = null
    }

    // Follow new messages only when already at the newest one, or when the user sent it.
    var previousNewestId by rememberSaveable { mutableStateOf<String?>(null) }
    var lastSeenNewestId by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(newest?.id) {
        if (newest != null) {
            val first = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key != TYPING_KEY }
            val opening = previousNewestId == null
            val atNewest = opening || (first?.key == previousNewestId && list.firstVisibleItemScrollOffset == 0)
            if (opening && viewModel.firstUnreadId != null && rowsRef.any { it is ChatRow.UnreadMarker }) {
                // Open at the "Unread messages" line, near the top, with the unread messages below it.
                val marker = rowsRef.indexOfFirst { it is ChatRow.UnreadMarker }
                list.scrollToItem(marker)
                val info = list.layoutInfo
                val row = info.visibleItemsInfo.firstOrNull { it.index == marker }
                if (row != null) list.scrollToItem(marker, -(info.viewportSize.height - row.size).coerceAtLeast(0))
                lastSeenNewestId = newest.id
            } else if (atNewest || newest.senderId == myId) {
                list.scrollToItem(0)
                lastSeenNewestId = newest.id
            }
            previousNewestId = newest.id
        }
    }
    val atBottom by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset == 0 } }
    LaunchedEffect(atBottom, newest?.id) { if (atBottom) lastSeenNewestId = newest?.id }
    LaunchedEffect(atBottom) { viewModel.setAtBottom(atBottom) }
    val unseen = ChatTimeline.unseenCount(messages, lastSeenNewestId)

    // The typing row grows in under the last message and shrinks out; it stays in the list until its exit has run.
    LaunchedEffect(atBottom, typingRow) { if (!typingRow) bottomBeforeTyping = atBottom }
    LaunchedEffect(peerTyping) {
        if (peerTyping) {
            typingRow = true
            // The list follows the bubble only when the person was reading the newest message.
            if (bottomBeforeTyping) list.animateScrollToItem(0)
        } else if (typingRow) {
            kotlinx.coroutines.delay(Motion.EXIT_MS.toLong() + 60)
            typingRow = false
            if (bottomBeforeTyping) list.scrollToItem(0)
        }
    }

    // Ask for the next older page when the oldest rows come within reach.
    LaunchedEffect(list) {
        snapshotFlow { (list.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: -1) to rowsRef.size }
            .collect { (last, total) -> if (last >= 0) viewModel.maybeLoadOlder(total - 1 - last + (if (typingRow) 1 else 0)) }
    }

    LaunchedEffect(highlightMessageId) {
        // Once per chat screen: coming back from chat info must not jump again.
        if (highlightMessageId != null && viewModel.takeHighlight(highlightMessageId)) jumpTo(highlightMessageId)
    }
    fun openSearch() {
        if (searching) return
        restoreTo = list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset
        searching = true
    }
    fun closeSearch() {
        searching = false
        query = ""
        results = null
        current = null
        // Back to where the person was before searching.
        restoreTo?.let { (index, offset) -> scope.launch { list.scrollToItem(index, offset) } }
        restoreTo = null
    }
    fun move(direction: ChatSearch.Direction) {
        current = ChatSearch.step(results.orEmpty(), current, direction)
    }
    // Chat info's Search button.
    LaunchedEffect(Unit) {
        ChatSearchRequests.pending.collect { if (ChatSearchRequests.take(viewModel.chatId)) openSearch() }
    }
    // Look for the typed words once typing pauses; the newest hit is shown first.
    LaunchedEffect(searching, query) {
        results = null
        current = null
        if (!searching || query.isBlank()) return@LaunchedEffect
        delay(SEARCH_DEBOUNCE_MS)
        val found = viewModel.search(query)
        results = found
        current = ChatSearch.step(found, null, ChatSearch.Direction.Next)
    }
    // Jump to the hit that is shown, loading older pages as needed, and flash it.
    LaunchedEffect(results, current) {
        val hit = current?.let { results?.getOrNull(it) } ?: return@LaunchedEffect
        jumpTo(hit.messageId)
    }

    // A bar or dialog tied to a message that vanished or can no longer take the action closes by itself.
    LaunchedEffect(byId) { if (selection.active) viewModel.pruneSelection() }
    LaunchedEffect(byId, editing, replying, confirmDelete) {
        editing?.let { id ->
            val m = byId[id]
            if (!MessageActions.stillApplies(MessageAction.Edit, m, m?.senderId == myId)) { editing = null; text = viewModel.draft() }
        }
        replying?.let { id ->
            val m = byId[id]
            if (!MessageActions.stillApplies(MessageAction.Reply, m, m?.senderId == myId)) replying = null
        }
        confirmDelete?.let { id ->
            val m = byId[id]
            if (!MessageActions.stillApplies(MessageAction.Delete, m, m?.senderId == myId)) confirmDelete = null
        }
    }

    fun perform(action: MessageAction, id: String) {
        val m = byIdRef[id]
        // The menu was built from an earlier copy: drop the action if it no longer applies.
        if (m == null || !MessageActions.stillApplies(action, m, m.senderId == myId)) return
        val body = when (val c = m.content) {
            is MessageContent.Text -> c.text
            // An attachment with no caption still edits (to add one): the field starts empty.
            is MessageContent.Photo -> c.caption.orEmpty()
            is MessageContent.File -> c.caption.orEmpty()
            else -> null
        }
        when (action) {
            MessageAction.Reply -> { editing = null; replying = id }
            MessageAction.React -> Unit
            MessageAction.Copy -> if (body != null) scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("", body))) }
            MessageAction.Forward -> forwardText = (m.content as? MessageContent.Text)?.text
            MessageAction.Edit -> if (body != null) { replying = null; editing = id; text = body }
            MessageAction.Delete -> confirmDelete = id
        }
    }

    val bar: ComposerBar? = when {
        editing != null -> ComposerBar.Editing
        replying != null -> byId[replying]?.let { m ->
            ComposerBar.Replying(
                if (m.senderId == myId) stringResource(R.string.you) else if (isGroup) nameOfMember(m.senderId) else state.contactName,
                previewText(m.preview),
            )
        }
        else -> null
    }

    var overflow by remember { mutableStateOf(false) }
    val groupMembersLine = if (isGroup) {
        state.chat?.group?.members?.joinToString(", ") { if (it.accountId == myId) youLabel else nameOfMember(it.accountId) }
    } else null
    Scaffold(
        modifier = modifier,
        containerColor = appColors().chatWallpaper,
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = {
            if (selection.active) {
                TopAppBar(
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surface),
                    title = { Text(pluralStringResource(R.plurals.chat_selected_count, selection.ids.size, selection.ids.size)) },
                    actions = { TextButton(onClick = viewModel::clearSelection) { Text(stringResource(R.string.cancel)) } },
                )
            } else if (searching) {
                val hits = results
                val status = when {
                    hits == null -> null
                    hits.isEmpty() -> stringResource(R.string.chat_search_no_results)
                    else -> stringResource(R.string.chat_search_count, (current ?: 0) + 1, hits.size)
                }
                SearchBar(
                    query, onQuery = { query = it }, onClose = ::closeSearch,
                    status = status, canMove = !hits.isNullOrEmpty(),
                    onPrevious = { move(ChatSearch.Direction.Previous) }, onNext = { move(ChatSearch.Direction.Next) },
                )
            } else {
                TopAppBar(
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surface),
                    navigationIcon = {
                        IconButton(onClick = onBack) { Icon(painterResource(R.drawable.ic_back), contentDescription = stringResource(R.string.back)) }
                    },
                    title = {
                        Row(
                            Modifier.fillMaxWidth().testTag("chat-header").clip(RoundedCornerShape(12.dp)).clickable(role = Role.Button, onClick = onOpenInfo).padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            val headerName = state.contactName.ifEmpty { someone }
                            Avatar(headerName, size = 40.dp, colorKey = state.chat?.contactId ?: state.chat?.id)
                            Column(Modifier.weight(1f)) {
                                Text(headerName, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                val subtitle = peerLineText(peer, nameOf = viewModel::senderName) ?: groupMembersLine
                                if (subtitle != null) {
                                    Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    },
                    actions = {
                        // No calls in a group chat.
                        val callable = onCall != null && state.chat?.isGroup != true
                        if (callable) IconButton(onClick = { onCall!!(true) }) { Icon(painterResource(R.drawable.ic_videocam), contentDescription = stringResource(R.string.call_video)) }
                        if (callable) IconButton(onClick = { onCall!!(false) }) { Icon(painterResource(R.drawable.ic_call), contentDescription = stringResource(R.string.call_audio)) }
                        Box {
                            IconButton(onClick = { overflow = true }) { Icon(painterResource(R.drawable.ic_more), contentDescription = stringResource(R.string.more_options)) }
                            DropdownMenu(expanded = overflow, onDismissRequest = { overflow = false }) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_search)) },
                                    leadingIcon = { Icon(painterResource(R.drawable.ic_search), contentDescription = null) },
                                    onClick = { overflow = false; openSearch() },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_menu_info)) },
                                    leadingIcon = { Icon(painterResource(R.drawable.ic_info), contentDescription = null) },
                                    onClick = { overflow = false; onOpenInfo() },
                                )
                            }
                        }
                    },
                )
            }
        },
        bottomBar = {
            if (selection.active) {
                Surface(color = MaterialTheme.colorScheme.surface, tonalElevation = 3.dp) {
                    Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 8.dp), horizontalArrangement = Arrangement.Center) {
                        IconButton(onClick = { confirmSelectionDelete = true }, enabled = selection.ids.isNotEmpty()) {
                            Icon(painterResource(R.drawable.ic_delete), contentDescription = stringResource(R.string.chat_action_delete))
                        }
                    }
                }
            } else if (searching) {
                // The search field is the only input while searching.
            } else if (state.chat?.readOnly == true) {
                GroupReadOnlyBar()
            } else if (state.isRequest) {
                RequestBar(
                    onAccept = onAccept,
                    onBlock = { viewModel.blockTarget()?.let(onBlock) ?: run { blockError = true } },
                    onReport = onReport,
                )
            } else {
                Composer(
                    enabled = !state.sendingPaused,
                    preview = composerPreview.card,
                    onRemovePreview = composerPreview::remove,
                    allowBlankSend = editing?.let { id -> byId[id]?.content.let { it is MessageContent.Photo || it is MessageContent.File } } == true,
                    text = text,
                    onTextChange = { text = it; if (editing == null) { viewModel.setDraft(it); viewModel.typed(it.isEmpty()) } },
                    onSend = { sent ->
                        val target = editing
                        if (target != null) {
                            // Dropped when the message changed meanwhile; the bar closes either way.
                            viewModel.edit(target, sent)
                            editing = null
                            text = viewModel.draft()
                        } else if (viewModel.send(sent, replying, composerPreview.card)) {
                            replying = null
                            composerPreview.reset()
                            text = ""
                            viewModel.setDraft("")
                        }
                    },
                    onAttach = { choice -> if (choice == AttachChoice.Poll) pollSheet = true else pickers.start(choice) },
                    onRecordVoice = voiceControls.activate,
                    showCamera = pickers.cameraAvailable,
                    voice = VoiceUi(
                        state = capture,
                        hint = voiceHint,
                        onPress = voiceControls.press,
                        onDrag = voiceControls.capture::drag,
                        onLift = voiceControls.capture::lift,
                        onInterrupt = voiceControls.capture::interrupted,
                        onStop = voiceControls.capture::stop,
                        onDelete = voiceControls.capture::delete,
                        onSend = voiceControls.capture::send,
                    ),
                    bar = bar,
                    onCloseBar = {
                        if (editing != null) text = viewModel.draft()
                        editing = null
                        replying = null
                    },
                )
            }
        },
    ) { padding ->
        Box(
            Modifier.padding(padding).onGloballyPositioned { c ->
                val r = c.boundsInWindow()
                listBounds = androidx.compose.ui.unit.IntRect(r.left.toInt(), r.top.toInt(), r.right.toInt(), r.bottom.toInt())
            },
        ) {
            LazyColumn(Modifier.fillMaxSize(), state = list, reverseLayout = true) {
                if (typingRow) {
                    item(key = TYPING_KEY, contentType = TYPING_KEY) { TypingBubble(visible = peerTyping, indent = isGroup) }
                }
                itemsIndexed(rowsNewestFirst, key = { _, it -> it.key }, contentType = { _, it -> it::class }) { rowIndex, row ->
                    when (row) {
                        is ChatRow.DateRow -> DateChip(row.day)
                        ChatRow.UnreadMarker -> UnreadLine()
                        is ChatRow.MessageRow -> {
                            val message = row.message
                            val own = message.senderId == myId
                            val reply = message.replyToId?.let { byId[it] }
                            val actions = MessageActions.available(message, own)
                            val autoKind = when (message.content) {
                                is MessageContent.Photo -> MediaKind.Photo
                                is MessageContent.File -> if ((message.content as MessageContent.File).isVideo) MediaKind.Video else MediaKind.File
                                is MessageContent.Voice -> MediaKind.Voice
                                else -> null
                            }
                            // The item re-enters composition on scroll-back and rotation; the ViewModel asks the store only once per id.
                            LaunchedEffect(message.id) {
                                val waiting = (message.media?.phase ?: MediaState.Phase.Remote) is MediaState.Phase.Remote
                                if (autoKind != null && waiting) viewModel.requestAutoDownload(message.id, autoKind)
                            }
                            val arrives = remember(message.id) { arrivals.arrives(message.id, newest?.id) }
                            val selectable = MessageActions.selectable(message, own)
                            SelectableRow(
                                selecting = selection.active,
                                selectable = selectable,
                                selected = message.id in selection.ids,
                                onToggle = { viewModel.toggleSelected(message.id) },
                            ) {
                            MessageBubble(
                                modifier = Modifier
                                    .flashBand(highlighted == message.id)
                                    .arrival(arrives, own)
                                    .menuDim(menuLive, message.id, { menuProgress.value }, { menuTarget }),
                                bubbleModifier = Modifier.menuLift(menuLive, message.id, own, { menuProgress.value }, { menuTarget }),
                                message = message,
                                isOwn = own,
                                replyTo = reply,
                                replyAuthor = reply?.let { if (it.senderId == myId) null else if (isGroup) nameOfMember(it.senderId) else state.contactName },
                                senderName = if (message.id in senderLines) nameOfMember(message.senderId) else null,
                                collapsed = isGroup && message.senderId in blockedNow && message.id !in shownBlocked,
                                onShowCollapsed = { shownBlocked = shownBlocked + message.id },
                                autoDownloads = viewModel::autoDownloads,
                                onDownload = { viewModel.download(message.id) },
                                onLongPress = if (actions.isEmpty() || selection.active) null else ({ Haptics.menu(haptic); menuFor = message.id }),
                                menu = {
                                    if (menuFor == message.id) {
                                        MessageMenu(
                                            actions = actions,
                                            onDismiss = { menuFor = null },
                                            onReact = { emoji -> menuFor = null; Haptics.reaction(haptic); viewModel.react(emoji, message.id) },
                                            onAction = { action -> menuFor = null; perform(action, message.id) },
                                            // Who got and read it: my own message in a group.
                                            onSelect = if (MessageActions.selectable(message, own)) ({ menuFor = null; viewModel.startSelection(message.id) }) else null,
                                            onInfo = if (isGroup && own) ({ menuFor = null; infoFor = message.id }) else null,
                                            region = listBounds,
                                            alignEnd = own,
                                        )
                                    }
                                },
                                onQuoteClick = { message.replyToId?.let { id -> scope.launch { jumpTo(id) } } },
                                onRetry = { viewModel.retry(message.id) },
                                highlighted = highlighted == message.id,
                                media = mediaHost,
                                runFirst = runs[message.id]?.first ?: true,
                                runLast = runs[message.id]?.last ?: true,
                                groupSlot = isGroup && !own,
                                avatarName = if (isGroup && !own && (runs[message.id]?.last ?: true)) nameOfMember(message.senderId) else null,
                                // Ticks, edits and reactions change on the newest messages; older ones do not carry the animation machinery.
                                liveChanges = rowIndex < LIVE_ROWS,
                                onSwipeReply = if (MessageAction.Reply in actions && !selection.active) ({ perform(MessageAction.Reply, message.id) }) else null,
                                onVote = { optionId -> viewModel.vote(message.id, optionId) },
                                voterName = { id -> if (id == myId) youLabel else if (isGroup) nameOfMember(id) else state.contactName.ifEmpty { someone } },
                            )
                            }
                        }
                    }
                }
            }
            if (messages.isEmpty()) {
                SystemLine(stringResource(R.string.chat_empty), Modifier.align(Alignment.Center))
            }
            // The button scales in when the person scrolls up and out when they are at the newest message; its count pops.
            val lastUnseen = remember { intArrayOf(0) }
            if (unseen > 0) lastUnseen[0] = unseen
            val label = if (unseen > 0) stringResource(R.string.chat_scroll_to_newest_count, unseen) else stringResource(R.string.chat_scroll_to_newest)
            AnimatedVisibility(
                visible = !atBottom,
                modifier = Modifier.align(Alignment.BottomEnd),
                enter = Motion.popIn(reduce), exit = Motion.popOut(reduce),
            ) {
                val press = remember { androidx.compose.foundation.interaction.MutableInteractionSource() }
                SmallFloatingActionButton(
                    onClick = { scope.launch { list.animateScrollToItem(0) } },
                    containerColor = appColors().bubbleIn, contentColor = MaterialTheme.colorScheme.onSurfaceVariant,
                    interactionSource = press,
                    modifier = Modifier.padding(16.dp).pressScale(press, 0.94f).semantics { contentDescription = label },
                ) {
                    BadgedBox(
                        badge = {
                            AnimatedVisibility(visible = unseen > 0, enter = Motion.popIn(reduce), exit = Motion.popOut(reduce)) {
                                Badge(containerColor = MaterialTheme.colorScheme.primary) {
                                    AnimatedContent(
                                        targetState = lastUnseen[0],
                                        transitionSpec = {
                                            val direction = if (targetState > initialState) 1 else -1
                                            if (reduce) fadeIn(Motion.quick(true)) togetherWith fadeOut(Motion.exit(true))
                                            else (slideInVertically(Motion.quick()) { direction * it } + fadeIn(Motion.quick())) togetherWith
                                                (slideOutVertically(Motion.exit()) { -direction * it } + fadeOut(Motion.exit()))
                                        },
                                        label = "unseenCount",
                                    ) { n -> Text(n.toString()) }
                                }
                            }
                        },
                    ) {
                        Icon(painterResource(R.drawable.ic_arrow_down), contentDescription = null)
                    }
                }
            }
            // The day of the oldest message on screen floats at the top while scrolling and fades a second after.
            FloatingDate(
                list, { index -> rowsRef.getOrNull(index - (if (typingRow) 1 else 0))?.let { dayOfRow(it, zone) } },
                { index -> (rowsRef.getOrNull(index - (if (typingRow) 1 else 0)) as? org.example.app.core.chats.ChatRow.DateRow)?.day },
                Modifier.align(Alignment.TopCenter),
            )
        }
        if (blockError) {
            androidx.compose.material3.AlertDialog(
                onDismissRequest = { blockError = false },
                title = { Text(stringResource(R.string.err_server)) },
                confirmButton = { TextButton(onClick = { blockError = false }) { Text(stringResource(R.string.close)) } },
            )
        }
        viewingPhoto?.let { id ->
            // Every photo and video of the chat that is on this device, in order, starting at the tapped one.
            val items by produceState<List<ViewerItem>?>(null, id) { value = viewModel.viewerItems().let { all -> if (all.any { it.id == id }) all else all + ViewerItem(id, false) } }
            items?.let {
                MediaViewerScreen(
                    it, id, opener, onDismiss = { viewingPhoto = null }, onShare = mediaActions::sharePhoto, onSave = { mediaActions.save(it.id, it.videoName) },
                    titleOf = { mid ->
                        byIdRef[mid]?.let { m ->
                            val who = if (m.senderId == myId) youLabel else if (isGroup) nameOfMember(m.senderId) else state.contactName
                            who to java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT).format(java.util.Date.from(m.sentAt))
                        }
                    },
                )
            }
        }
        if (previewItems.isNotEmpty()) {
            SendPreviewScreen(
                items = previewItems,
                problem = previewProblem,
                onCancel = { previewItems = emptyList(); previewProblem = null },
                onSend = { caption ->
                    when (val result = viewModel.sendPicked(previewItems, caption)) {
                        is SendPlan.Result.Ok -> { previewItems = emptyList(); previewProblem = null }
                        is SendPlan.Result.Refused -> previewProblem = refusalText(result.reason)
                    }
                },
            )
        }
        infoFor?.let { id ->
            // Read again when the message's tick changes, so a receipt that arrives while the sheet is open shows.
            val receipts by produceState<List<org.example.app.core.chats.MessageReceipt>?>(null, id, byId[id]?.status) { value = viewModel.receiptsFor(id) }
            MessageInfoSheet(receipts, nameOf = ::nameOfMember, onDismiss = { infoFor = null })
        }
        if (pollSheet) {
            NewPollSheet(onDismiss = { pollSheet = false }, onSend = { q, options, multi -> viewModel.sendPoll(q, options, multi) })
        }
        confirmDelete?.let { id ->
            val target = byId[id]
            DeleteDialog(
                count = 1,
                everyone = target != null && viewModel.canDeleteForEveryone(target),
                onForEveryone = { confirmDelete = null; viewModel.delete(id) },
                onForMe = { confirmDelete = null; viewModel.deleteForMe(id) },
                onDismiss = { confirmDelete = null },
            )
        }
        if (confirmSelectionDelete) {
            // Picked messages can vanish while the dialog is open; the options are read again on every composition.
            val count = selection.ids.size
            if (!selection.active || count == 0) confirmSelectionDelete = false
            else DeleteDialog(
                count = count,
                everyone = viewModel.canDeleteSelectedForEveryone(),
                onForEveryone = { confirmSelectionDelete = false; viewModel.deleteSelected(everyone = true) },
                onForMe = { confirmSelectionDelete = false; viewModel.deleteSelected(everyone = false) },
                onDismiss = { confirmSelectionDelete = false },
            )
        }
        forwardText?.let { forwarding ->
            ForwardSheet(
                contacts = viewModel.forwardTargets(),
                onPick = { contact ->
                    forwardText = null
                    viewModel.forward(forwarding, contact.id)?.let(onForward)
                },
                onDismiss = { forwardText = null },
            )
        }
    }
}

/** How long the flash stays full after a jump; the fade back takes [Motion.FLASH_FADE_MS]. */
/** How many of the newest rows animate changes of their tick, size and reactions. */
private const val LIVE_ROWS = 14

private const val HIGHLIGHT_MS = 300L

/** The reaction row and the actions that apply, in menu order. */
@Composable
private fun MessageMenu(
    actions: List<MessageAction>,
    onDismiss: () -> Unit,
    onReact: (String) -> Unit,
    onAction: (MessageAction) -> Unit,
    /** "Message info" for my message in a group; null for no such item. */
    onInfo: (() -> Unit)? = null,
    /** "Select": enters selection mode with this message; null where it cannot be picked. */
    onSelect: (() -> Unit)? = null,
    /** The part of the window the message list fills; the menu stays inside it when it can. */
    region: androidx.compose.ui.unit.IntRect? = null,
    /** My message: the menu lines up with the bubble's end edge. */
    alignEnd: Boolean = false,
) {
    MessageMenuPopup(region, alignEnd, onDismiss, bar = if (MessageAction.React !in actions) null else ({
            Row(Modifier.padding(horizontal = 8.dp)) {
                // Each emoji pops in 20 ms after the one before it.
                val reduce = rememberReduceMotion()
                for ((index, emoji) in MessageActions.reactionEmoji.withIndex()) {
                    val label = stringResource(R.string.chat_react_with, emoji)
                    val pop = remember { Animatable(if (reduce) 1f else 0f) }
                    LaunchedEffect(Unit) { delay(index * 20L); pop.animateTo(1f, Motion.pop(reduce)) }
                    TextButton(
                        onClick = { onReact(emoji) },
                        modifier = Modifier.graphicsLayer { scaleX = pop.value; scaleY = pop.value; alpha = pop.value.coerceIn(0f, 1f) }.semantics { contentDescription = label },
                    ) { Text(emoji, style = MaterialTheme.typography.titleLarge) }
                }
            }
    })) {
        for (action in actions) {
            val label = when (action) {
                MessageAction.Reply -> R.string.chat_action_reply
                MessageAction.Copy -> R.string.chat_action_copy
                MessageAction.Forward -> R.string.chat_action_forward
                MessageAction.Edit -> R.string.chat_action_edit
                MessageAction.Delete -> R.string.chat_action_delete
                MessageAction.React -> null
            } ?: continue
            val icon = when (action) {
                MessageAction.Reply -> R.drawable.ic_reply
                MessageAction.Copy -> R.drawable.ic_copy
                MessageAction.Forward -> R.drawable.ic_forward
                MessageAction.Edit -> R.drawable.ic_edit
                MessageAction.Delete -> R.drawable.ic_delete
                MessageAction.React -> null
            }
            MenuRow(onClick = { onAction(action) }) {
                if (icon != null) Icon(painterResource(icon), contentDescription = null, modifier = Modifier.padding(end = 16.dp))
                Text(stringResource(label), style = MaterialTheme.typography.bodyLarge)
            }
        }
        if (onSelect != null) {
            MenuRow(onClick = onSelect) {
                Icon(painterResource(R.drawable.ic_check_circle), contentDescription = null, modifier = Modifier.padding(end = 16.dp))
                Text(stringResource(R.string.chat_action_select), style = MaterialTheme.typography.bodyLarge)
            }
        }
        if (onInfo != null) {
            MenuRow(onClick = onInfo) {
                Icon(painterResource(R.drawable.ic_info), contentDescription = null, modifier = Modifier.padding(end = 16.dp))
                Text(stringResource(R.string.message_info), style = MaterialTheme.typography.bodyLarge)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SearchBar(
    query: String,
    onQuery: (String) -> Unit,
    onClose: () -> Unit,
    /** "3 of 12", "No results", or null while nothing is typed or the search is running. */
    status: String?,
    canMove: Boolean,
    onPrevious: () -> Unit,
    onNext: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    TopAppBar(
        navigationIcon = {
            IconButton(onClick = onClose) { Icon(painterResource(R.drawable.ic_back), contentDescription = stringResource(R.string.back)) }
        },
        title = {
            TextField(
                value = query,
                onValueChange = onQuery,
                singleLine = true,
                placeholder = { Text(stringResource(R.string.chat_search)) },
                colors = TextFieldDefaults.colors(
                    focusedContainerColor = androidx.compose.ui.graphics.Color.Transparent,
                    unfocusedContainerColor = androidx.compose.ui.graphics.Color.Transparent,
                    focusedIndicatorColor = androidx.compose.ui.graphics.Color.Transparent,
                    unfocusedIndicatorColor = androidx.compose.ui.graphics.Color.Transparent,
                ),
                modifier = Modifier.focusRequester(focus),
            )
        },
        actions = {
            if (status != null) Text(status, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
            IconButton(onClick = onPrevious, enabled = canMove) { Icon(painterResource(R.drawable.ic_arrow_up), contentDescription = stringResource(R.string.chat_search_previous)) }
            IconButton(onClick = onNext, enabled = canMove) { Icon(painterResource(R.drawable.ic_arrow_down), contentDescription = stringResource(R.string.chat_search_next)) }
        },
    )
}

private const val SEARCH_DEBOUNCE_MS = 300L

private fun refusalText(reason: SendPlan.Refusal): Int =
    if (reason == SendPlan.Refusal.TooMany) R.string.media_too_many else R.string.media_video_too_big

/** The preview's items survive a rotation: three strings each. */
private val PickedListSaver = listSaver<List<Picked>, String>(
    save = { items -> items.flatMap { listOf(it.path, it.kind.name, it.bytes.toString()) } },
    restore = { flat -> flat.chunked(3).map { (path, kind, bytes) -> Picked(path, MediaKind.valueOf(kind), bytes.toLong()) } },
)

/**
 * A row in selection mode (spec F3): a 40dp column at the start holds the check circle of a picked message, a picked row is
 * tinted, and a tap anywhere on a row that can be picked toggles it. Outside selection mode the content is shown as is.
 */
@Composable
private fun SelectableRow(selecting: Boolean, selectable: Boolean, selected: Boolean, onToggle: () -> Unit, content: @Composable () -> Unit) {
    if (!selecting) { content(); return }
    val picked = stringResource(R.string.chat_selected_state)
    val notPicked = stringResource(R.string.chat_not_selected_state)
    val tint = if (selected) Modifier.background(MaterialTheme.colorScheme.primaryContainer) else Modifier
    val toggle = if (!selectable) Modifier else Modifier.semantics { stateDescription = if (selected) picked else notPicked; this.selected = selected }
    Box(Modifier.fillMaxWidth().then(tint).then(toggle)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.width(40.dp), contentAlignment = Alignment.Center) {
                if (selected) Icon(painterResource(R.drawable.ic_check_circle), contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            }
            Box(Modifier.weight(1f)) { content() }
        }
        // Over the bubble, so a tap on a quote, a download or a poll answer picks the message instead.
        if (selectable) Box(Modifier.matchParentSize().clickable(role = Role.Checkbox, onClick = onToggle))
    }
}
