-- One row per (message, recipient account) whose "delivered" event was sent.
create table delivered_receipts (
    conversation_id   uuid not null references conversations (id) on delete cascade,
    seq               bigint not null,
    recipient_account uuid not null,
    created_at        timestamptz not null default now(),
    primary key (conversation_id, seq, recipient_account)
);
