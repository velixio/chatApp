# Mac main window and sign-up mockups (2026-12-08)

Static HTML, light and dark, open in a browser. Rendered and checked with headless Chromium on 2026-12-08 (code keypad entity bug fixed). Words are from the copy deck and onboarding v2; colours are the overhaul tokens. These are proposals for the owner to approve; nothing in the app changes until then.

## mac-main.html (Mac main window)
Decisions
- Native three-column window: chat list as a sidebar (system material, collapses with the standard button), conversation, info inspector on the trailing side. Opens 1200x740, minimum 900x600.
- The 60 pt custom icon rail goes. Chats / Calls / Contacts become a bar at the bottom of the sidebar, with Settings and your photo; they are also on the menu with ⌘1 ⌘2 ⌘3.
- Toolbar (conversation): avatar, name, "typing…" state, Video, Call, Search in chat, Info toggle. Search field sits at the top of the sidebar (⌘F). New chat is ⌘N and a menu item.
- Hover states: system hover fill on rows; on message hover a react/reply button appears (not drawn, to keep the mock calm).
- Bubbles max 65% wide, time inside the bubble; chat shows text, photo, voice note, reply, reactions, typing dots; composer is plus, field with emoji, mic (becomes send when there is text).
- Encryption shows only on the info panel ("Encryption: Private chat", "Safety number"), never in list, chat or toolbar.

Differs from today
- `apps/apple/App/Root/MacRootView.swift`: hand-built `HStack` with `MacRail`, `MacColumnDivider` (list 300-380) and a `NavigationStack` detail. Proposal: `NavigationSplitView` + `.inspector`, `.searchable`, toolbar items. Info is today pushed as a route (`ChatRoute.info`), not an inspector.
- `apps/apple/App/AppMain.swift:63,67`: min 900x600, default 980x600; proposal raises the default to 1200x740.
- No title text "Chats" in the window bar; the sidebar has no heading (conversation title takes the toolbar).

## mac-signin.html (Mac first launch and sign-up)
Decisions
- A window, not sheets: first launch has no main window to attach a sheet to. 820x540 (today's minimum), two panes: live welcome chat (380) leading, step trailing.
- One question per step, Return continues, Back and Continue at the bottom trailing corner with a thin progress bar. Code step has no button (sixth digit submits).
- Screens: Welcome, Name (avatar + username chip), Email, Code (and wrong-code state), Passkey (Touch ID), I have an account (QR + path chips), first chat list with the system notification prompt and "Start a chat" empty state.

Differs from today
- Layout and step order already follow `Features/Onboarding/OnboardingView.swift` (two panes, 380, min 820x540) and `Features/Onboarding/*View.swift`. Differences are polish only: Mac-sized 30 pt fields in the standard style (OnboardingKit.swift uses phone-style 58 pt fields scaled to 320 wide at line ~418-431), a native bottom bar instead of the phone-style pinned button, traffic lights over the chat pane, no title bar text.
- There is no photo step in v2; the mockup adds an optional photo click on the Name avatar.

## iphone-signin.html (iPhone)
Same steps and words as Mac. Phone layout from the v2 spec: title 28 bold, field 58 high radius 16, pill button 52 high above the keyboard, progress bar beside Back, welcome chat in the top 60% with rounded bottom corners 32. Differs from today only where `WelcomeView.swift`, `NameView.swift`, `EmailView.swift`, `CodeEntryView.swift`, `PasskeyView.swift` and `LinkingViews.swift` already deviate; no screen is redesigned, the point is consistency with Mac.

## Open questions for the owner
1. Drop the icon rail for a native sidebar with a bottom section bar? It overrides the 2026-12-03 overhaul spec (rail, "no text sidebar"). Recommendation: yes; native sidebar collapse, and 60 pt of width back.
2. Info as a trailing inspector (stays open while you switch chats) instead of a pushed screen. Recommendation: yes.
3. Optional profile photo on the Name step (the v2 spec has none; you asked for name and photo). Recommendation: optional, tap the avatar; no extra step.
4. No "done" screen: sign-up lands on an empty chat list with the system notification prompt. OK, or do you want a one-screen "You're in" step? Recommendation: no extra screen.

## Decision
Owner 2026-12-08 ("nice, finish it"): approved as proposed, all four recommendations: native sidebar with bottom section bar (replaces the rail of the 2026-12-03 overhaul spec), info as a trailing inspector, optional photo on the Name step, no done screen.
