-- NIBSS only releases a full BVN record once the holder approves the
-- lookup with a code sent to the phone or email their bank holds. Each row
-- is one such approval: the provider's session, where the code can go, and
-- whether it has been used. The BVN itself is kept only as its keyed hash.
create table kyc_consents (
    id          bigserial primary key,
    user_id     bigint not null references users (id),
    number_hash text not null,
    session     text not null,
    contacts    jsonb not null,        -- [{mode, to}], masked
    mode        text not null default '', -- where the code was sent
    expires_at  timestamptz not null,
    used_at     timestamptz,
    created_at  timestamptz not null default now()
);

create index kyc_consents_user on kyc_consents (user_id, created_at);
