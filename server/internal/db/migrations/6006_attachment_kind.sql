-- message attachments expire with retention; a profile photo never does. The
-- server keeps one profile row per account (a new upload replaces the old one
-- when it completes); a partial index serves the lookup.
alter table attachments
    add column kind text not null default 'message' check (kind in ('message', 'profile'));

create index attachments_profile_idx on attachments (account_id) where kind = 'profile';
