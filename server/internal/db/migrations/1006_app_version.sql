alter table devices
    add column app_platform text,
    add column app_version  text,
    add column app_build    text,
    add column app_seen_at  timestamptz;
