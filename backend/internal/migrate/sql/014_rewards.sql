-- Rewards: vouchers that take money off a bill, a daily check-in streak,
-- and one-off bonuses for trying things. All paid from system:rewards, the
-- marketing budget, like cashback.
insert into accounts (code, kind, allow_negative) values ('system:rewards', 'expense', false);

create table vouchers (
    id                uuid primary key default gen_random_uuid(),
    wallet_account_id bigint not null references wallets (account_id),
    category          text, -- a bill category, or null for any bill but betting
    amount            bigint not null check (amount > 0),
    min_spend         bigint not null default 0 check (min_spend >= 0),
    source            text not null, -- checkin, task:<name>
    expires_at        timestamptz not null,
    used_at           timestamptz,
    used_ref          uuid, -- the bill payment
    created_at        timestamptz not null default now()
);

create index vouchers_wallet on vouchers (wallet_account_id, expires_at) where used_at is null;

alter table bill_payments add column voucher_id uuid references vouchers (id);
alter table bill_payments add column voucher_amount bigint not null default 0 check (voucher_amount >= 0);

create table reward_checkins (
    wallet_account_id bigint not null references wallets (account_id),
    day               date not null, -- Lagos
    streak            int not null check (streak between 1 and 7),
    primary key (wallet_account_id, day)
);

create table reward_tasks (
    wallet_account_id bigint not null references wallets (account_id),
    task              text not null,
    claimed_at        timestamptz not null default now(),
    primary key (wallet_account_id, task)
);
