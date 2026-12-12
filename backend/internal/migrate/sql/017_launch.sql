-- Launch readiness: settings ops can change without a release, an audit
-- trail of every ops call, and a fuller KYC onboarding.

-- Settings are JSON documents by key (rewards, cashback, referrals,
-- kyc_tiers). A missing key means the built-in defaults.
create table settings (
    key        text primary key,
    value      jsonb not null,
    updated_by text not null,
    updated_at timestamptz not null default now()
);

create table settings_history (
    id         bigserial primary key,
    key        text not null,
    old_value  jsonb,
    new_value  jsonb not null,
    updated_by text not null,
    reason     text not null,
    created_at timestamptz not null default now()
);

-- Every call to an ops route, with who made it. Bodies are hashed, not
-- stored, so the log never holds customer data.
create table ops_audit (
    id          bigserial primary key,
    agent       text not null,
    method      text not null,
    path        text not null,
    body_sha256 text not null,
    status      int not null,
    created_at  timestamptz not null default now()
);

create index ops_audit_created on ops_audit (created_at);

-- KYC. The legal name and date of birth come from the ID record, not from
-- the customer. Each BVN and NIN can back one Avora account: ids are kept
-- as a keyed hash so a second account can be refused without storing the
-- number.
alter table users add column legal_name text not null default '';
alter table users add column date_of_birth date;
alter table users add column bvn_hash text unique;
alter table users add column nin_hash text unique;
alter table users add column address text not null default '';
alter table users add column address_status text not null default 'none'
    check (address_status in ('none', 'pending', 'verified', 'rejected'));
-- 'clear' until a screening hit puts the account in review.
alter table users add column kyc_review text not null default 'clear'
    check (kyc_review in ('clear', 'review', 'rejected'));
alter table users add column kyc_review_reason text not null default '';

-- Every verification try, kept for the audit trail and to cap retries.
create table kyc_attempts (
    id         bigserial primary key,
    user_id    bigint not null references users (id),
    kind       text not null check (kind in ('bvn', 'nin', 'address')),
    outcome    text not null, -- verified, mismatch, duplicate, review, error
    detail     text not null default '',
    created_at timestamptz not null default now()
);

create index kyc_attempts_user on kyc_attempts (user_id, created_at);

-- Credits refused because they would take a wallet past its tier's
-- balance cap; the partner bank returns the money to the sender.
create table refused_credits (
    session_id        text primary key,
    wallet_account_id bigint not null references wallets (account_id),
    amount            bigint not null,
    reason            text not null,
    created_at        timestamptz not null default now()
);
