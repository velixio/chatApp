# Mac TestFlight

Publishes the Mac app through TestFlight (Mac App Store distribution). The Developer ID release (`mac-developer-id.yml`, the .dmg on GitHub) is separate and unchanged.

Workflow: `.github/workflows/mac-testflight.yml`. Store variant of the project: `apps/apple/mac-store.yml` (an overlay on `project.yml`) with `apps/apple/App/AppMacStore.entitlements`.

## What differs in the TestFlight build

- No in-app updater: the helper at `Contents/Library/Updater` is not included, the app never checks for updates, and Settings has no "Check for updates" row. Updates come through TestFlight.
- Push uses the production Apple push environment.
- Everything else (sandbox, camera, microphone, keychain and app groups) is the same. Keep `AppMacStore.entitlements` in sync with `AppMac.entitlements`.

## One-time steps (only you can do these), in order

1. App Store Connect: add the macOS platform to the existing app record, or create a Mac record, for bundle ID `<APP_ID>.mac`.
2. Developer portal: register the App IDs `<APP_ID>.mac` and `<APP_ID>.mac.nse` (same capabilities as the Developer ID ones: app groups, keychain sharing, push, time-sensitive notifications; the extension also needs notification filtering).
3. Create two Mac App Store provisioning profiles, one for each bundle ID. Any profile names work; the workflow reads them from the files.
4. Create a Mac Installer Distribution certificate (shown as "3rd Party Mac Developer Installer" in older tools).
5. Export .p12 files from Keychain Access: the Apple Distribution identity (skip this if the iPhone `CHATAPP_DISTRIBUTION_P12` is an "Apple Distribution" certificate: it works for Mac and is used as the fallback) and the installer identity.
6. Add the secrets from files, never pasted into chat, to the `app-store-connect` environment (the same environment the iPhone secrets live in):

   ```
   base64 -i dist.p12      | gh secret set CHATAPP_MAS_DISTRIBUTION_P12 --env app-store-connect
   base64 -i installer.p12 | gh secret set CHATAPP_MAS_INSTALLER_P12 --env app-store-connect
   gh secret set CHATAPP_MAS_P12_PASSWORD --env app-store-connect < password.txt
   base64 -i app.provisionprofile | gh secret set CHATAPP_MAS_APP_PROFILE --env app-store-connect
   base64 -i nse.provisionprofile | gh secret set CHATAPP_MAS_NSE_PROFILE --env app-store-connect
   ```

   Then delete `password.txt` and the exported .p12 and .provisionprofile files from your disk.

   The Developer ID release has its own `CHATAPP_MAC_*` secrets; they are untouched, and all the new ones start with `CHATAPP_MAS_`. Both .p12 files need the same password (`CHATAPP_MAS_P12_PASSWORD`). If you reuse the iPhone identity, its password stays in `CHATAPP_P12_PASSWORD`.
7. App Store Connect: add testers (an internal group).

## Run it

```
gh workflow run mac-testflight.yml --ref main -f release_tag=v0.5.0
```

Leave `release_tag` out to build the newest version tag reachable from main. A missing secret fails the run at the first step and names the secret.

## Automatic publishing

Off by default. For every release tag to reach TestFlight on its own you need:

1. The five Mac secrets in the `app-store-connect` environment (steps above).
2. The App Store Connect API key used for the iPhone must have access to the Mac app.
3. An internal tester group with automatic distribution turned on for the Mac app.
4. The export compliance decision (below).
5. After the first green manual run: `gh variable set MAC_TESTFLIGHT --body 1`. Set it to anything else, or delete it, to turn the automatic path off. Manual runs always work.

## Export compliance (your decision)

The Mac app and its notification extension declare `ITSAppUsesNonExemptEncryption = YES`; the iPhone app says false. With YES, every Mac build waits on "Missing Compliance" in App Store Connect until compliance documents are uploaded there and we add the `ITSEncryptionExportComplianceCode` key. Decide whether Mac should match the iPhone answer. Nothing was changed.

## Unsigned build verification

Both the store and default AppMac Release builds passed for `v0.4.18` with Xcode 27.2 and signing disabled. XcodeGen 2.49.0 generated eight distinct package products for AppMac in each variant. Only the default target depended on AppUpdaterMac, and only the store target defined `MAC_APP_STORE`. [Unsigned CI run](https://github.com/velixio/yapp/actions/runs/48400402326).

## To check on the first signed run

- Whether the shared keychain group and app group IDs in the Mac App Store profiles match the app's (`<TeamID>.<APP_ID>.shared`, `group.<APP_ID>`).
- Whether WebRTC.framework signs and passes validation inside the sandboxed store build.
- The export step uploads directly (`destination: upload`, as on iPhone).
- The export compliance answer above.
