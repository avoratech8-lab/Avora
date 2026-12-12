-- Goal pots share profit every day instead of once a month, and customers
-- can sweep spare wallet money into a pot each night.
create table savings_daily_runs (
    day        date primary key, -- Lagos
    rate_bps   int not null,
    pots       int not null,
    total      bigint not null,
    created_at timestamptz not null default now()
);

create table savings_autosave (
    wallet_account_id bigint primary key references accounts (id),
    pot_id            uuid not null references savings_pots (id),
    keep              bigint not null check (keep >= 0), -- left in the wallet
    last_day          date, -- the last night it swept (Lagos)
    updated_at        timestamptz not null default now()
);
