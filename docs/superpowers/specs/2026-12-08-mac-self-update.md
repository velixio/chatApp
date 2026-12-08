# Mac self-update (Update and Relaunch)

Owner-approved 2026-12-08. No Sparkle, no new dependency, no new signing key. Needs the owner's review (replaces the installed app).

- The sandboxed Mac app cannot replace itself. It embeds a small unsandboxed helper, `Updater.app` (bundle id `<APP_ID>.updater`, background only, hardened runtime, no entitlements) at `Contents/Library/Updater`, built by target `AppUpdaterMac` in `apps/apple/project.yml`. Mac only.
- After the existing download and sha256 check, the row shows "Update and Relaunch". The app launches the helper through NSWorkspace (so it is not sandboxed) with: DMG path, version, sha256, app path, PID. Then the app quits.
- Helper, failing closed: copy the DMG to a private folder and re-hash it; `hdiutil attach -nobrowse -readonly -noautoopen` in a private mount point; exactly one `.app`; same bundle id, announced version, newer than installed; code signature checked with Security (`SecStaticCodeCheckValidity`, all architectures, strict, nested) against "anchor apple generic and certificate leaf[subject.OU] = <team>" where the team is read from the INSTALLED app; `spctl --assess`; `ditto` to a staging folder next to the installed app; detach; wait up to 30 s for the PID to exit; rename installed to a backup, rename staged into place (restore the backup on failure); backup to the Trash; relaunch.
- Any failure: the old app is untouched and reopened, and the disk image is opened. The row then says "Couldn't update automatically. Drag Yapp to Applications to finish."
- No privilege escalation: if the app's folder is not writable (admin-owned /Applications) or the server gave no checksum, today's flow is used (open the image).
- Pure rules (arguments, single app, version/identity, requirement, route) live in `AppCore/Updates/SelfUpdate.swift` with tests. Helper steps are logged with os_log under the app's bundle id.
- Words: "Update and Relaunch", "Updating…", the fallback line above (String Catalog).
