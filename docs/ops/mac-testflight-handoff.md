# Handoff: finish Mac TestFlight publishing

For the agent working on the owner's Mac. Written 2026-12-09 by the lead agent on the Linux dev box.

## Goal

The Mac app reaches TestFlight from GitHub Actions, first by a manual run, then automatically on
every release tag. Done means: a TestFlight build of the Mac app is installed on the owner's Mac,
signs in, sends a message, receives a push and completes a call, and the next release tag publishes
a new build with no manual step.

## Read first

- `AGENTS.md` and `CLAUDE.md` (rules for every agent in this repository).
- `docs/ops/mac-testflight.md` (the owner's steps, the secrets, automatic publishing, compliance).
- `.github/workflows/mac-testflight.yml` and, as the working reference, `ios-testflight.yml` and
  `mac-developer-id.yml`.

## State

- On `main` since commit `5c6f1ff6`; tag `v0.4.18` is the first tag that contains the store files.
  Older tags fail early with "no mac-store.yml".
- Store variant: `apps/apple/mac-store.yml` is an XcodeGen overlay on `project.yml`. It removes the
  updater helper (`AppUpdaterMac`), sets the compile flag `MAC_APP_STORE`, uses
  `App/AppMacStore.entitlements` (production push) and manual signing.
- The workflow is registered ("Mac TestFlight") and has never run. Nothing here was built on a Mac:
  the code was written on Linux and reviewed by reading.
- Secrets present in the `app-store-connect` environment today: the App Store Connect API key
  (three secrets), `APPLE_TEAM_ID`, the iPhone identity and profiles, and the Developer ID Mac set
  (`CHATAPP_MAC_*`). None of the five `CHATAPP_MAS_*` secrets exists yet.
- The automatic path is off: repository variable `MAC_TESTFLIGHT` is not set.

## Limits

- Never read, print, copy or store a secret, certificate, profile or password. The owner runs the
  `gh secret set` commands from `docs/ops/mac-testflight.md` personally; you may tell them which
  command is next and check the result by secret name only.
- Do not rename or overwrite any `CHATAPP_MAC_*` secret: they belong to the Developer ID release.
- Workflow edits: the owner approved `mac-testflight.yml` only. Any other workflow file needs their
  word first.
- Do not change `ITSAppUsesNonExemptEncryption` without the owner's decision (see step 4).
- The Developer ID release (`mac-developer-id.yml`, the .dmg) must keep working unchanged.
- Plain commit messages, no AI attribution trailers. Never print the git remote URL.

## Steps

1. **Check the overlay locally, before any credentials.** In `apps/apple`:
   `xcodegen generate --spec mac-store.yml`, then confirm in the generated project that the AppMac
   target has no `AppUpdaterMac` dependency and no duplicated package dependencies, and that
   `SWIFT_ACTIVE_COMPILATION_CONDITIONS` contains `MAC_APP_STORE`. Build unsigned:
   `xcodebuild -scheme AppMac -configuration Release -destination 'generic/platform=macOS'
   CODE_SIGNING_ALLOWED=NO build`. Also generate and build the default project (`xcodegen generate`)
   to confirm it is unaffected. Known risk: the overlay relies on XcodeGen's `dependencies:REPLACE`
   merge syntax; if the updater is still embedded, fix the overlay.
2. **Owner setup** (steps 1 to 7 of `docs/ops/mac-testflight.md`): the Mac app record, App IDs,
   two Mac App Store profiles, the installer certificate, the five `CHATAPP_MAS_*` secrets in the
   `app-store-connect` environment, an internal tester group. Verify by name:
   `gh api repos/velixio/yapp/environments/app-store-connect/secrets -q '.secrets[].name'`.
3. **First manual run:** `gh workflow run mac-testflight.yml --ref main -f release_tag=v0.4.18`,
   then `gh run watch` and, on failure, `gh run view --log-failed`. Fix and repeat. Each fix that
   changes the app or the overlay needs a new tag, because the workflow builds a tag: bump
   `MARKETING_VERSION` in `apps/apple/project.yml` and `server/internal/serverinfo/VERSION` together,
   commit "Version X.Y.Z", tag `vX.Y.Z`, push both. A fix to the workflow file alone needs no tag.
4. **Export compliance.** The Mac app declares non-exempt encryption (YES); the iPhone app declares
   false. With YES the build waits on "Missing Compliance". Ask the owner which answer the Mac should
   give; do not choose for them.
5. **End-to-end test on the owner's Mac** with the TestFlight build: install from TestFlight (remove
   the Developer ID copy first so the two do not mix); sign in; existing chats open (this proves the
   shared keychain group and app group match the store profiles); send and receive a message with
   the iPhone; receive a push while the app is closed; audio and video call both ways; Settings has
   no "Check for updates" row. App logs upload to the server: ask the lead to read them.
6. **Turn on automatic publishing** after one green manual run and a passed step 5:
   `gh variable set MAC_TESTFLIGHT --body 1`. Prove it with the next release tag: the "Mac
   TestFlight" run starts by itself and the build appears for the tester group.

## Expected trouble

- **Overlay merge** (step 1).
- **App group format.** The app uses `group.<APP_ID>` on the Mac. Mac App Store validation may want
  the team-prefixed form; if validation rejects it, stop and report, because changing the group
  moves the app's data and touches keychain access, which is on the owner's review list.
- **WebRTC.framework** signing or validation inside the sandboxed store build.
- **Profile checks.** The workflow fails early if a profile's application-identifier is not
  `<TeamID>.<bundle>`; the message names the profile.
- **Mac runners** are scarce: one run at a time, and do not start a release while a run is going.

## Report back

When done or stuck, write for the owner and the lead: what ran green (run links), what the
end-to-end test showed step by step, every change made (commits), the compliance answer chosen by
the owner, and what is still open. Add any lasting fact to `docs/ops/mac-testflight.md`.
