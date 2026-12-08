-- One quality record per call and device, kept 30 days. It never names the
-- other person, the call or the chat.
create table call_records (
    id               bigserial primary key,
    device_id        uuid not null references devices (id) on delete cascade,
    account_id       uuid not null references accounts (id) on delete cascade,
    platform         text not null,
    app_version      text not null,
    received_at      timestamptz not null,
    started_at       timestamptz not null,
    role             text not null,
    video            boolean not null,
    outcome          text not null,
    end_reason       text not null,
    setup_ms         integer,
    duration_s       integer not null,
    path_local       text,
    path_remote      text,
    relay_proto      text,
    path_changes     integer not null,
    ice_disconnects  integer not null,
    rtt_ms           integer,
    loss_pct         double precision,
    freeze_count     integer not null,
    freeze_ms        integer not null,
    tier_changes     integer not null,
    capture_restarts integer not null,
    top_tier         text,
    low_tier         text,
    send_limit       text,
    network          text not null,
    data_mode        text not null
);

create index call_records_started_at_idx on call_records (started_at);
create index call_records_device_idx on call_records (device_id);
create index call_records_account_idx on call_records (account_id);
