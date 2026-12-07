# Messenger UI overhaul (all apps and admin)

Lead's brief, 2026-12-03. The owner tested v0.2.2 and rejected the UI: it looks like an unstyled
template and is not usable day to day. **Target: the layout, density and behaviour people know from
WhatsApp, on every screen, with every control working.** This brief replaces the visual parts of
earlier UI specs where they disagree. We copy conventions, not the brand: no WhatsApp name, logo,
doodle wallpaper or assets. The app name stays `[App]`.

## What is wrong today (seen in screenshots)
- Default Material/system look: washed-out lavender and grey, no brand colour, grey bubbles on a
  near-white background, so nothing reads as "a chat".
- Wasted space: tall bubbles with the time on its own line, large gaps, heavy dividers.
- Engineering details in the main UI (a server address pill on the chat list).
- Mac: a text sidebar (All / Unread / Calls / Contacts) that repeats the filter chips next to it.
- Weak hierarchy: bold names, bold previews and bold times all compete.

## Design tokens (use these exact values; light / dark)
| Token | Light | Dark | Use |
|---|---|---|---|
| accent | `#0A7F5A` | `#2BC48A` | primary buttons, FAB, links, unread badge, selected tab, send button |
| onAccent | `#FFFFFF` | `#06231A` | text and icons on accent |
| accentContainer | `#D7F3E6` | `#124C3A` | selected chip, selected nav indicator, selected row on Mac |
| onAccentContainer | `#064E38` | `#BDF0D9` | text on accentContainer |
| background | `#FFFFFF` | `#0F1614` | lists, settings |
| surfaceRaised | `#F5F7F6` | `#1C2623` | bars, search field, grouped rows, cards |
| chatWallpaper | `#EFEBE4` | `#0A100E` | chat screen background (flat colour) |
| bubbleIn | `#FFFFFF` | `#1C2623` | incoming bubble |
| bubbleOut | `#D9F7E3` | `#135C45` | outgoing bubble |
| textPrimary | `#111B17` | `#E7ECEA` | |
| textSecondary | `#5F6B66` | `#93A19B` | previews, times, subtitles |
| divider | `#E6EAE8` | `#24302C` | hairlines only |
| tickRead | `#1E9BE0` | `#53BDEB` | read ticks |
| danger | `#D93025` | `#F2706A` | missed call, delete, errors |

Android: wire them into the Material 3 colour scheme (no dynamic colour). Apple: colour sets in the
asset catalog (`AccentColor` = accent), system materials for bars. Admin: CSS variables.
Contrast: body text ≥ 4.5:1, icons and large text ≥ 3:1, in both modes.

## Type and spacing
- System fonts and text styles only. Chat list name: 16–17, semibold. Preview: 14–15, regular,
  textSecondary, one line. Time: 12, textSecondary (accent when the chat is unread). Bubble text: 16.
- Touch targets ≥ 44pt / 48dp. Spacing on a 4/8 grid. No text below 12.

## Screens

### Main shell
- iPhone: bottom tab bar in this order: **Chats, Calls, Contacts, Settings**. Chats opens first.
- Android: bottom navigation in the same order; selected item uses accentContainer pill; top app
  bar with the screen title, search and overflow menu; accent FAB "new chat" on Chats.
- Mac: three areas. (1) A slim icon rail (about 60pt): Chats, Calls, Contacts at the top; Settings
  and your profile photo at the bottom; SF Symbols with tooltips and VoiceOver labels; the selected
  item on accentContainer. (2) List column (300–380pt): title, new-chat button, search, filter
  chips, list. (3) The conversation, or a centred empty state. No text sidebar. Window minimum
  900×600; resizable list column; standard menu commands and shortcuts keep working.

### Chat list
- Row 72 high: avatar 48–52 round; name; one-line preview with a status tick for your own last
  message and a small icon for photo / voice / file / poll / call; time top-right; unread count in
  an accent pill under the time; muted and pinned icons. Hairline divider inset to the text, or none.
- Filter chips under the search: All, Unread, Groups, then the user's folders. Pill shape; selected
  chip on accentContainer.
- No server address. Connection state shows only when it is not connected: a thin banner
  "Connecting…" / "No connection" under the top bar.
- No "Message requests" row: a chat from someone not in your contacts is an ordinary row (changed by the owner, 2026-12-07).
- Swipe (phones) and context menu (Mac, long-press): pin, mute, mark read/unread, archive, delete.
- Empty state: icon, one sentence, one "Start a chat" button.

### Chat
- Background chatWallpaper. Bubbles: max width 80% (phones) / 65% (Mac), radius 16–18, a small tail
  on the first bubble of a run, 2 between bubbles of a run, 8 between runs. Incoming left, outgoing
  right. In groups: sender name (coloured, stable per person) above the first incoming bubble of a
  run, avatar beside the last.
- Time and ticks sit **inside the bubble on the last text line**, right-aligned, 11–12,
  textSecondary; they wrap to their own line only when the last line is full. "Edited" before the time.
- Photos and videos fill the bubble edge to edge (radius matches), time on a dark gradient overlay;
  video shows a play badge and duration. Voice notes: round play button, waveform or progress bar,
  duration, speed toggle. Files: icon, name, size, download state. Polls, replies (quote with an
  accent bar), reactions (pills attached under the bubble), deleted ("This message was deleted",
  italic), system lines and date chips (centred pills).
- Header: back, avatar, name, subtitle (online / last seen / typing… / member names); tap opens
  chat info; video call and audio call buttons; search and the rest in the overflow menu.
- Composer: a rounded field on bubbleIn with emoji, attach and camera inside or beside it; a round
  accent button that is a microphone when the field is empty and Send when it has text; grows to
  about 6 lines; reply / edit bar above it with a close button. Attach opens a sheet or menu:
  Photos, Camera, File, Poll, Contact, Location only if they work.
- Unread divider, scroll-to-bottom button with an unread count, long-press menu (reply, react,
  copy, forward, edit, delete, info), swipe to reply.

### Calls, Contacts, Info
- Calls: list rows like the chat list (avatar, name, direction arrow + time, red when missed), call
  buttons on the right; a "new call" action. In-call: full-screen, large avatar or video, name,
  timer/state, round controls (mute, speaker, video, flip, end in danger red).
- Contacts: alphabetical with section letters, search, "New contact", "New group", "Invite" at the top.
- Chat/contact/group info: large avatar and name header, action row (audio, video, search), then
  grouped sections: media, mute, disappearing messages, encryption (only here), members, block,
  report, leave.

### Settings and sign-in
- Settings: profile card at the top (avatar, name, about), then grouped rows with leading icons:
  Account, Privacy, Chats, Notifications, Storage and data, Linked devices, Help. Every row opens a
  finished page; no dead rows.
- Onboarding and sign-in keep their flow (2026-11-19 spec) and take the new colours and buttons.

### Admin dashboard (web)
- App shell: left sidebar navigation (Overview, Accounts, Invites, Reports, Admins, Audit, Server),
  collapses to a top menu under 800px; page header with title and primary action.
- Overview: stat cards; tables with sticky header, zebra or hairline rows, clear empty and loading
  states, pagination; forms with visible labels, inline errors, disabled + busy state on submit;
  confirm dialogs for destructive actions; toast for success. Light and dark by `prefers-color-scheme`.
- System font stack, no external fonts, scripts or CDNs (the server ships everything itself).
- Keyboard: visible focus rings, logical tab order, Esc closes dialogs.

## Quality bar for every screen
1. Every visible control does something real, in sample mode and live mode. Remove or finish
   placeholders; never ship a dead button.
2. Loading, empty, error and offline states exist and look intentional.
3. Light and dark both look right; long names, RTL (Arabic) and large text sizes do not break rows.
4. Accessibility labels on every control; existing test identifiers keep working.
5. Before/after screenshots for each changed screen.

## Unchanged rules
AGENTS.md still applies: system components and SF Symbols on Apple, strings in the String Catalog
/ `strings.xml`, plain words (never "codec", "kbps", "relay", "MLS", "E2EE"), no encryption labels
outside chat info, no new dependencies, no workflow edits, no changes to crypto, keys or protocol code.
