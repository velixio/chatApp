create table device_logs (
    id          bigserial primary key,
    device_id   uuid not null references devices (id) on delete cascade,
    account_id  uuid not null references accounts (id) on delete cascade,
    at          timestamptz not null,
    level       text not null,
    cat         text not null,
    msg         text not null,
    platform    text not null,
    app_version text not null,
    received_at timestamptz not null
);

create index device_logs_device_at_idx on device_logs (device_id, at);
create index device_logs_account_at_idx on device_logs (account_id, at);
