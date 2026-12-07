# Full-size profile photo

Owner decision, 2026-12-07: tapping a profile photo shows the full-size photo. It downloads
only when tapped, is stored on the device, and downloads again only when the person changes
their photo.

## What is shared
- The small photo stays exactly as today (256 px JPEG, at most 24,576 bytes, inside the
  profile message). Lists, chats and calls keep using it.
- New: a full-size copy, longest side 1,600 px, JPEG quality 0.85, at most 1 MB (1,000,000 bytes); the device resizes and recompresses before upload (quality down first, then size) until it fits. It is
  encrypted on the device like any chat photo (random key, AES-GCM, same code path as
  message attachments) and uploaded with the attachments API as kind `profile`.
- The profile message gains an optional `full` field:
  `{"id": "<attachment id>", "key": "<base64 key>", "sha256": "<hex of ciphertext>",
  "size": <bytes>, "w": <px>, "h": <px>}`. Old apps ignore it. The server never sees the
  key, so it cannot read the photo.
- `full` is sent only with a profile version that has a photo; removing the photo removes it.

## Server
- Attachments get a `kind` column: `message` (today) or `profile`.
- A `profile` attachment does not expire with the message retention. Each account has at
  most one: uploading a new one deletes the previous (row and blob) once the new upload
  completes. Deleting the account deletes it.
- Downloads of a `profile` attachment need a signed-in device, as with message attachments.

## Device
- On tap: if the cache holds the full photo for (account, profile version), show it at once.
  Otherwise show the small photo enlarged with a progress spinner, download, check the
  SHA-256, decrypt, store, and swap in the full photo. On failure keep the small photo and
  show "Couldn't load the full photo" with Try again.
- Cache: Application Support (iPhone and Mac), app files dir (Android), key
  `<account id>-<profile version>.jpg`. When a newer profile version arrives, delete the
  older file for that account. Cap 200 MB; drop the least recently viewed beyond that.
- Own photo: when the user sets a photo, make and upload the full copy, then publish the
  profile with `full`.

## Review
The profile message format and the attachment encryption path are protocol and crypto
code, so this change goes on the owner's review list before merge.
