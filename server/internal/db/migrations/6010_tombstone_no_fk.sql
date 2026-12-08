-- The tombstone's foreign key to conversations made the device-delete trigger
-- take a key-share lock on the conversation row after the device rows were
-- locked, the reverse of the server's lock order (conversations before
-- devices). A message fanning out while the account was deleted could then
-- deadlock. Without the key, tombstones of a deleted conversation are removed
-- by the hourly sweep instead of by cascade.
alter table conversation_device_tombstones
    drop constraint conversation_device_tombstones_conversation_id_fkey;
