# Server-visible profile photo (admin)

Owner decision, 2026-12-07: the server keeps an unencrypted copy of each account's small profile
photo so the admin console can show it. The end-to-end encrypted profile message and the
encrypted full-size copy stay exactly as they are; this is an extra copy for the server only.

## What is uploaded
- The same small photo the profile message carries: JPEG, 256 px, at most 24,576 bytes.
- Not encrypted. The server and its operators can see it.
- Only the account's own device uploads it, for its own account.

## Server
- Migration `6007_account_photo.sql`: table `account_photos(account_id uuid primary key
  references accounts(id) on delete cascade, jpeg bytea not null, updated_at timestamptz not null)`.
- `PUT /v1/me/photo` (device session). Raw body, `Content-Type: image/jpeg`. The body must
  start with the JPEG marker `FF D8 FF` and be at most 24,576 bytes; otherwise 400
  `bad_request` (413 `too_large` when over the size). Replaces any earlier photo. Returns 204.
  Rate limit 20 requests an hour per account.
- `DELETE /v1/me/photo` (device session): removes it. 204, also when there was none.
- Not served to other users. No public or app route returns it.
- Admin: `GET /admin/api/accounts/{id}/photo` (admin session) returns the JPEG with
  `Content-Type: image/jpeg`, `Cache-Control: private, no-store`,
  `X-Content-Type-Options: nosniff`; 404 when there is none. The accounts list JSON gains
  `hasPhoto` (bool) and `photoUpdatedAt` (RFC 3339 or null).
- Admin accounts page: a 32 px round photo before the name (the account detail view: 96 px),
  the first letter of the name on a grey circle when there is none. Viewing a photo is not
  audited (it is part of the list); deleting the account deletes it.
- Logs: one line per upload: account (short), bytes. Never the image.

## Apps (iPhone, Mac, Android)
- When the user sets a photo: after the profile is saved, `PUT /v1/me/photo` with the small
  JPEG. Removing the photo: `DELETE /v1/me/photo`.
- Once after sign-in or app start, when the account has a photo and the device has not
  uploaded this profile version yet (remember the uploaded version locally): upload it, so
  photos set before this change reach the server.
- Best effort: failures are logged and retried at the next app start. Never blocks the UI.

## Disclosure (owner)
- Privacy policy: "Profile photo: your small profile photo is also stored on the server
  unencrypted, so the server operator can see it. Your messages, the full-size photo and
  everything else stay end-to-end encrypted."
- Settings, below the photo: "Your profile photo is visible to the server operator."

## Review
Touches the authenticated API and the profile flow: owner review list.
