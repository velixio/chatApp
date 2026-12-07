-- The account's small profile photo, kept unencrypted for the admin console
-- (owner decision 2026-12-07). One row per account; removed with the account.
create table account_photos (
    account_id uuid primary key references accounts (id) on delete cascade,
    jpeg       bytea not null,
    updated_at timestamptz not null
);
