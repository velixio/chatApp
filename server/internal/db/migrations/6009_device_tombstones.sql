-- A revoked or deleted device leaves conversation_devices with its row, but it
-- stays a leaf of the conversation's MLS tree until a commit removes it. The
-- tombstone remembers that, so the apps can list it as stale and remove it.
create table conversation_device_tombstones (
    conversation_id uuid not null references conversations (id) on delete cascade,
    device_id       uuid not null,
    account_id      uuid not null,
    removed_at      timestamptz not null default now(),
    primary key (conversation_id, device_id)
);

create index conversation_device_tombstones_removed_idx on conversation_device_tombstones (removed_at);

create function tombstone_device() returns trigger language plpgsql as $$
begin
    insert into conversation_device_tombstones (conversation_id, device_id, account_id)
    select conversation_id, old.id, old.account_id from conversation_devices where device_id = old.id
    on conflict do nothing;
    return old;
end $$;

create trigger devices_tombstone before delete on devices
    for each row execute function tombstone_device();
