create table device_metrics (
    id          bigserial primary key,
    device_id   uuid not null references devices (id) on delete cascade,
    at          timestamptz not null,
    kind        text not null check (kind in ('sample', 'metrickit')),
    platform    text not null,
    model       text not null,
    os          text not null,
    app_version text not null,
    app_build   text not null,
    data        jsonb not null
);

create index device_metrics_device_at_idx on device_metrics (device_id, at);
create index device_metrics_at_idx on device_metrics (at);
