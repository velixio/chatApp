# Onboarding v2 and the text budget (all apps)

Lead's spec, 2026-12-03. The owner rejected the onboarding ("one of the worst UI I have ever seen,
also its experience") and said most screens have too much text to read. This replaces the flow and
copy of the 2026-11-19 onboarding spec; its error rules (sign-up expired, no-passkey path, busy
state) stay. Mockup: [mockups/12-onboarding-v2.html](mockups/12-onboarding-v2.html) (open it; it is
the reference for layout, sizes and words).

## What was wrong
- The second screen asked a new person to choose a server, with four options and a subtitle on
  each, before asking their name.
- Seven screens, most with a title, a sentence under it, and help under each field.
- The welcome screen was a stock illustration and three bullet points with explanations.

## Principles
1. Show the product, don't describe it.
2. One question per screen. The keyboard is up when the screen appears and stays up between steps.
3. The app does the work: it suggests the username, sends the code on the sixth digit, reads an
   invite link, and never asks what it can find out.
4. Ask for a permission when it is needed, not in advance.

## Flow
`Welcome → Invite* → Name → Email → Code → Passkey* → chat list`

- The server decides whether an invite is needed (`requiresInvite` in its public server
  document, set by the person who runs it). "Get started" asks the default server (the button
  shows the busy state; offline shows "No connection. Try again." above it). If the server does
  not need an invite, the app goes straight to `Name`, and the invite screen and the words
  "invite code" never appear for that server. The same holds for any server reached by address.
- `Invite` is also skipped when the app was opened from an invite link (server and code are
  known).
- `Passkey` is skipped when passkeys can't be used (2026-11-19 rule 5, unchanged).
- The "Join a server" and "permissions" steps are removed from the flow (`OnboardingFlow` on both
  platforms: `apps/android/core/.../account/OnboardingFlow.kt`,
  `apps/apple/Packages/AppCore/Sources/AppCore/Account/OnboardingFlow.swift`). Create account
  becomes two steps, `name` and `email`. Keep both flows identical, with tests for every path.
- A thin progress bar sits beside Back on the sign-up steps: step index over the number of steps
  on this person's path.
- No server calls change. `Email → Continue` makes the same sign-up call as before with name,
  username and email. "Username taken" at that point returns to `Name` with the username open for
  editing and the error under it.

## Screens
Words in quotes are the exact strings. Nothing else is shown.

### Welcome
- Top area (about 60% of a phone screen, rounded bottom corners 32): the chat wallpaper with a short
  conversation built from the app's own message bubble components, not an image:
  1. incoming "Landed! ✈️"
  2. outgoing "Finally 🎉 Call you in 5?" with ticks that go from sent to read (blue)
  3. incoming voice message, 0:07, then a ❤️ reaction lands on it
  4. outgoing "😂 on my way"
  5. a small "Maya is calling" pill with a green call button slides down from the top and leaves.
  Bubbles enter one after another (spring, from 14 pt lower, 96% scale). The sequence plays once on
  appear, holds, and repeats about every 10 seconds. With reduce-motion on, show the final state,
  no movement. The whole area is hidden from screen readers.
- Under it, centred: the app name (`AppBrand.name`, large bold) and "Private chats. Clear calls."
- "Get started" (primary). Under it, one row with two text buttons side by side:
  "I have an account" and "Other server".

### Other server
- Opened from Welcome. The Invite screen in address mode: title "Your server", placeholder
  "Server address", the scan-QR button, "Continue". No help line.
- The app fetches that server's policy. If it needs an invite, the screen stays, the server chip
  appears above the field and the placeholder becomes "Invite code". If it does not, go to `Name`.

### Invite
- Title "Your invite". One field, placeholder "Code or link", with a scan-QR icon button at its
  trailing edge (label "Scan QR code"). Help line: only the link "No invite?".
- Shown only when the server needs an invite (see Flow).
- The field accepts three things; a pure function `InviteInput.parse(text)` decides (unit-tested):
  - contains `://` or `/invite/` → invite link (existing invite-link parser); not a valid invite
    link → error "That isn't an invite link."
  - else contains `.` or `:`, or is `localhost` → server address (existing address validation). The
    app fetches that server's policy. If it needs an invite, the same screen stays, a chip with
    the server name and a remove button appears above the field, and the placeholder becomes
    "Invite code". If not, go on.
  - else → an invite code for the default server.
- "No invite?" opens a small sheet: title "Invite only", text "Ask someone on [App] to invite
  you.", button "OK".
- "Continue" is disabled while the field is empty.

### Name
- A 76 pt avatar circle shows the first letter of the name as it is typed (accent on accent
  container; a person outline when empty). Title "What's your name?". One field, no label,
  placeholder "Name".
- Under the field a chip shows the suggested username, "@maya ✓". `UsernameSuggestion.from(name)`
  (pure, unit-tested on both platforms): transliterate to Latin with the system transliterator (no
  dependency), lowercase, keep `a–z 0–9 _`, must start with a letter, 3–32 characters; empty
  result → no suggestion. The app checks it with the existing availability call (debounced); if
  taken, it tries the name with two random digits, up to three times.
- Chip states: checking (small spinner), available (✓), taken or invalid (error colour). Tapping
  the chip turns it into a second field, label "Username", with the same live check and these
  messages under it: "Taken", "3–32 letters, numbers or _", "Couldn't check". If there is no
  suggestion the username field is shown from the start.
- "Continue" needs a non-empty name and an available username.

### Email
- Title "Your email". One field (email keyboard, email autofill). Help: "Only to get back into
  your account." "Continue" sends the sign-up.

### Code
- Title "Enter the code". Six cells backed by one text field (number pad, one-time-code autofill,
  paste of six digits fills all). The sixth digit submits; there is no button. While it checks, a
  small spinner replaces the help line.
- Help: "Sent to %@." and the link "Change" (back to Email with the address kept).
- Wrong code: the cells shake once (no shake with reduce-motion), clear, and "Wrong code" shows
  under them in the error colour. Expired sign-up: the 2026-11-19 "Start again" rule.

### Passkey
- A 104 pt accent-container circle with the fingerprint glyph (iPhone: `faceid` or `touchid` to
  match the device; Mac: `touchid`). Title "No password". Text: "Sign in with your fingerprint or
  face." (Mac: "Sign in with Touch ID.")
- "Continue" opens the system sheet. Text button "Use email codes instead".
- When passkeys can't be used the step does not appear.

### After sign-up
- The chat list opens. On its first appearance the app asks for the notification permission with
  the system prompt (once; Android 13+ `POST_NOTIFICATIONS`, Apple `requestAuthorization`).
- Microphone and camera are requested at first use: starting or answering a call, recording a
  voice message, scanning a code, taking a photo. Check every one of those paths asks when the
  permission is missing, and add the request where onboarding was the only place that asked.

### I have an account
- Screen 1, title "Sign in": the linking QR code in a card, then the path as three chips:
  "On your other device" `Settings` › `Linked devices` › `Link a device`. Status line under it only
  while waiting or on error. A "Server: %@" row with "Change" appears only when the server is not
  the default. Text button "I don't have my other device".
- Screen 2, title "Sign in", text "Old messages return only from a backup.": "Use passkey"
  (primary), "Use email code" (text button; shows the email field, then the same six code cells).
- The link-approval screen on the old device keeps its warning, shortened: "This device will read
  your new messages. Approve only if it's yours."
- No sign-in or linking logic changes.

## Layout
- Phone: title 28 pt bold, leading (centred on Name and Passkey as in the mockup). Field 58 pt
  high, 16 pt corner radius, filled, 19 pt text, accent outline when focused. Primary button 52 pt
  high, full width, pill, pinned above the keyboard. 22 pt side margins.
- Width 840 dp/pt or more (Mac, tablets, unfolded phones): two panes. Leading pane, 380 wide: the
  welcome chat, playing through the whole sign-up. Trailing pane: the step. On Mac use Mac-sized
  controls: fields 320 wide in the standard style, "Back" and "Continue" at the bottom trailing
  corner with `.keyboardShortcut(.defaultAction)` on the primary; minimum window 820×540 during
  onboarding; Welcome on Mac shows the name, the line and the two buttons stacked in the trailing
  pane.
- Steps slide horizontally (forward from the trailing edge); system back and Back go one step.
- Platform components and tokens as in the 2026-12-03 overhaul spec. AGENTS.md UI rules apply.

## Text budget (every screen of every app and the admin dashboard)
1. The title says what the screen is. No sentence under a title.
2. A row is its label. A second line is allowed only when it is the current value or state
   ("Everyone", "On", "2 devices"), never an explanation.
3. At most one footer per screen, 60 characters or fewer, and only where a choice has a
   consequence the label can't carry.
4. Buttons are one or two words. A dialog is a short question as the title, an optional body of
   60 characters or fewer, and verb buttons ("Delete", not "OK").
5. An error says what happened and what to do in 50 characters or fewer: "No connection. Try
   again."
6. An empty state is an icon, up to four words, and one button.
7. No string longer than 80 characters. Exceptions need a reason and are listed in the test's
   allow-list: the device-approval warning, delete-account, safety-number check.
8. Same words on all platforms for the same thing. The copy deck
   (`docs/superpowers/specs/2026-12-03-copy-deck.md`) is the source.

Each app gets a test that reads its strings (`strings.xml`, the String Catalog) and fails on any
string over 80 characters that is not in the allow-list.

## Owner review list
The onboarding flow state machine and the sign-up/sign-in screens change (order and screens only;
no server, key, session or crypto change). The link-approval warning is reworded.
