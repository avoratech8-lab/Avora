-- Savings circles (ajo, esusu): friends each put in the same amount every
-- week or month, and each round one of them takes the whole pot, in an
-- agreed order. The pot is its own ledger account, so contributions sit in
-- Avora until the round is complete and are paid out automatically.
create table circles (
    id              uuid primary key default gen_random_uuid(),
    creator_user_id bigint not null references users (id),
    account_id      bigint unique not null references accounts (id),
    name            text not null,
    amount          bigint not null check (amount > 0), -- each member, each round
    frequency       text not null check (frequency in ('weekly', 'monthly')),
    status          text not null default 'forming' check (status in ('forming', 'active', 'done', 'cancelled')),
    round           int not null default 0, -- the round being collected; 0 until it starts
    started_at      timestamptz,
    created_at      timestamptz not null default now()
);

create table circle_members (
    circle_id         uuid not null references circles (id),
    user_id           bigint not null references users (id),
    wallet_account_id bigint not null references wallets (account_id),
    position          int not null, -- payout order, from 1
    status            text not null default 'invited' check (status in ('invited', 'joined', 'declined')),
    autopay           boolean not null default false,
    autopay_tried     int not null default 0, -- the last round autopay was tried for
    primary key (circle_id, user_id)
);

create index circle_members_user on circle_members (user_id);

create table circle_contributions (
    circle_id uuid not null references circles (id),
    round     int not null,
    user_id   bigint not null references users (id),
    amount    bigint not null check (amount > 0),
    paid_at   timestamptz not null default now(),
    primary key (circle_id, round, user_id)
);

create table circle_payouts (
    circle_id uuid not null references circles (id),
    round     int not null,
    user_id   bigint not null references users (id),
    amount    bigint not null check (amount > 0),
    paid_at   timestamptz not null default now(),
    primary key (circle_id, round)
);

-- Spend & save: put a percentage of every payment into a goal pot, as well
-- as (or instead of) rounding it up.
alter table savings_roundups add column percent int not null default 0 check (percent between 0 and 10);
alter table savings_roundups alter column step drop not null;
alter table savings_roundups drop constraint savings_roundups_step_check;
alter table savings_roundups add constraint savings_roundups_step_check check (step is null or step in (1000, 10000, 100000));
alter table savings_roundups add constraint savings_roundups_something check (step is not null or percent > 0);

-- Two more things to report: money sent to the wrong account, and a scam.
alter table disputes drop constraint disputes_reason_check;
alter table disputes add constraint disputes_reason_check
    check (reason in ('not_received', 'wrong_amount', 'not_me', 'charged_twice', 'wrong_account', 'scam', 'other'));
