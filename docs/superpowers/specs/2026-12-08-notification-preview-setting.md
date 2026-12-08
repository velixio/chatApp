# Notification preview setting

Owner decision 2026-12-08: let people choose how much a message notification shows.

## Setting
Settings, Notifications: a picker titled **Show in notifications** with three choices.

| Choice | Title | Body |
|---|---|---|
| **Name and message** (default) | sender or group name | the message, as today |
| **Name only** | sender or group name | "New message" |
| **Nothing** | the app name | "New message" |

Footer under the picker: "This is what appears on the lock screen and in banners."

- Applies to message notifications on iPhone, Mac and Android, from push and from the running app.
- Does not apply to incoming calls: the call screen always shows who is calling.
- Missed-call notifications: under **Nothing** the caller is hidden (the app name and the usual
  missed-call text); under the other two choices the caller shows as today.
- Message requests and chats that already hide content keep doing so under every choice (the
  setting can only hide more, never less).
- With **Name only** and **Nothing**: no message text in the notification, no inline reply, no
  attachment thumbnail, no text in the grouped summary. Android: nothing of the message is put in
  the notification's extras or its history lines.
- The setting is per device and is not synced.

## Where it is kept
- Apple: the shared app-group defaults, key `notificationPreview`, values `full`, `nameOnly`,
  `none`, so the notification extension reads it. A missing or unknown value means `full`.
- Android: the app's existing settings store, same key and values.
- The decision is a pure function next to the existing notification plan (`NotificationPlan` on
  Apple, the plan used by `MessageNotifier` on Android): plan + setting in, shown title and body
  out, with unit tests.

## Strings
All in the String Catalog / `strings.xml` and added to the copy deck: "Show in notifications",
"Name and message", "Name only", "Nothing", the footer, and "New message" (already present).

## Not in this change
Per-chat choices; hiding the caller on incoming calls.
