# Delivered ticks

**Status:** draft for owner review (protocol state).

A recipient device tells the server that it holds a message. The server tells the sender's device. This is faster than the encrypted delivered receipt and works when the device only runs the notification extension, which must not send encrypted messages. Encrypted receipts from open apps are unchanged and may still arrive; clients treat both as the same tick.

The server learns nothing new: it already knows when a device collects a message. The report holds no content. It works the same in `e2ee` and `server_readable` conversations.

## Report

`POST /v1/inbox/received`, authenticated as the recipient device.

```json
{"messages": [{"conversationID": "<uuid>", "seq": 12}]}
```

- At most 100 entries; more gives `400 bad_request`. A `conversationID` that is not a UUID gives `400`.
- The answer is `204` with no body, whatever happened to each entry.
- An entry counts only if the calling device's own inbox holds a `message` item with that conversation and `seq` (so it must be reported before the device acks that item), and that message came from another account. Every other entry is ignored with no signal: messages for other devices, unknown conversations, wrong `seq`, the account's own messages.
- At most one event per (message, recipient account): a second device of the same account, or a retry, produces nothing.

## Event

The sending device (the one that posted the message) gets a normal inbox item, over the WebSocket as an `inbox` event and in `GET /v1/inbox`, so it is queued while the device is offline. It carries no push. Other devices of the sender get nothing.

```json
{"cursor": 41, "kind": "delivered", "conversationID": "<uuid>", "seq": 12,
 "epoch": 0, "senderAccountID": "<recipient account>", "senderDeviceID": "<recipient device>",
 "payload": "<base64url of {\"clientMsgID\":\"m1\"}>", "sentAt": "..."}
```

Note the reuse of the sender fields: `senderAccountID` is the recipient account that now holds the message.

## Version gate

Apps up to 0.4.3 treat an unknown inbox kind as an MLS message and would show an undecryptable bubble. So the server queues a `delivered` item, and stores its receipt row, only when the sending device's stored app version (from `X-App-Version`) is 0.4.4 or newer. A device with no stored version, or an older one, gets nothing. The minimum is the constant `minDeliveredVersion` in `server/internal/delivery/received.go`.

Receipt rows are kept as long as inbox rows (`retention.inboxDays`), so a late retry cannot produce a second event.

## Matching

The sender matches on `conversationID` and `seq`, the value its `POST /v1/conversations/{id}/messages` call returned. The payload also holds the sender's own `clientMsgID` while the server still remembers it (7 days); it is absent after that. In a group the client gets one event per recipient account and aggregates per member.
