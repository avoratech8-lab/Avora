# Launch review: security and compliance

December 2026. This review covers the backend (`backend/`) and the Android app (`app/`) as they stand with the savings, rewards and services work (PR 15) and this launch work merged. It lists what was fixed, what is ready, and what still has to happen before real customers and real money. It is an engineering review, not legal advice: the compliance items need sign-off from the partner bank's compliance team and Avora's own compliance officer.

## Fixed in this change

| Area | Problem | Fix |
| --- | --- | --- |
| PIN guessing | `CheckPIN` read the attempt count, compared the PIN, then wrote the count. Many guesses sent at once all passed the "locked?" check before any was counted, so a thief with a stolen session could try far more than 5 PINs. A test now proves the old code let more through. | Each check locks the customer's row for its duration, so guesses for one customer run one at a time and the lockout holds. |
| SMS pumping and code guessing | Sign-in limits were per phone number only. One client could request codes for thousands of numbers (an SMS bill) or spread code guesses across them. | Per-IP limit of 30 requests a minute on the routes that need no session (`/v1/auth/otp`, `/v1/auth/verify`, help articles). `TRUST_PROXY=on` reads the client IP from the load balancer. |
| Caching of money data | API responses had no cache headers, so balances, statements and card details could be kept by proxies or the phone. | Every response is `Cache-Control: no-store`, plus `nosniff`, `X-Frame-Options: DENY`, a deny-all CSP, `Referrer-Policy` and HSTS. |
| Ops accountability | Every agent shared one ops key and nothing recorded who did what: refunds, profit runs, dispute answers. | Ops calls need `X-Ops-Agent` and each is written to `ops_audit` (agent, route, a SHA-256 of the body, the outcome). Bodies are hashed, not stored, so the log holds no customer data. Setting changes also keep the old value, the new one, who made the change and why. |
| Impersonation | Customers could name themselves anything, including "Avora Support", and that name shows on Avora transfers and in lookups. | Names with staff words (Avora, support, customer care, admin, official, CBN, EFCC, NIBSS) are refused. Once a BVN or NIN is verified, the account name is the legal name on the ID and can't be changed. |
| One person, many accounts | The same BVN could verify any number of accounts, which defeats tier limits and lets one person farm referral bonuses. | Each BVN and NIN can back one account. They are stored as a keyed HMAC (`KYC_HASH_KEY`), so the full number is never kept. |
| Identity proof | Any valid-looking BVN raised the tier. Whoever's number it was didn't matter. | The date of birth the customer types must match the record. A second ID must belong to the same person (name and date of birth). Five failed checks a day, then the customer must wait or contact support. |
| Balance caps | Tier balance caps were shown in the app but never enforced. | Credits from other banks that would take a wallet past its cap are refused, with a reason, so the partner bank returns them to the sender. The customer is told once and shown how to raise the cap. Avora-to-Avora payments are refused the same way. Compliance can switch this off (`enforce_max_balance`) if the partner bank enforces caps itself. |
| Unsafe production start | The server ran with sandbox routes on unless `SANDBOX=off`, with OTPs written to the log, and a sandbox bank rail, KYC and bills. | `APP_ENV=production` refuses to start until every stand-in is replaced, and it lists what's missing: the bank rail, SMS, the KYC provider and screener, the bill aggregator, `KYC_HASH_KEY`, `SANDBOX=off` and a verified TLS database connection. Sandbox routes are always off in production. |
| Key reuse | The sandbox card-number key was the session-signing secret itself. | Separate keys are derived for each use from the one secret. Sandbox card numbers change once as a result. |
| Slow-client attacks | The HTTP server set only a header timeout. | Read, write and idle timeouts and a header size cap. |
| Two servers migrating at once | Two servers starting together could both run a migration. | Migrations take a Postgres advisory lock. |

## KYC onboarding (CBN tiered KYC)

- **Flow.** Me → Limits → BVN or NIN. The customer enters the 11-digit number and their date of birth, and agrees to the check (consent under the Nigeria Data Protection Act 2023). The legal name from the record becomes the account name and shows on the tier card.
- **Screening.** Each new identity is screened against sanctions and PEP lists through a `Screener` interface. A possible match doesn't raise the tier. The account goes to compliance (`GET /v1/ops/kyc/reviews`), and the customer is told it's being checked. Compliance clears it (`POST /v1/ops/kyc/{user_id}/review` with `{"outcome": "clear", "reason"}`) or rejects it. A rejection freezes the account and signs it out. Any suspicious transaction report to the NFIU is then filed by the compliance officer.
- **Address.** A tier can require a checked home address (`POST /v1/me/kyc/address`, which ops or the provider approve with `POST /v1/ops/kyc/{user_id}/address`). The app shows this step only when a tier needs it.
- **Tiers are a setting.** Limits, what each tier needs (`id`, `bvn`, `nin`, `address`), whether balance caps are enforced, and how many failed tries are allowed are all in the `kyc_tiers` setting. If the policy gets stricter, existing customers drop to the tier they now qualify for at once.
- **BVN approval code.** NIBSS releases a full BVN record only after the holder approves the lookup with a one-time code sent to the phone or email their bank holds. The app shows the masked contacts, sends the code where the customer picks, and checks it before the lookup. A wrong code counts as a failed try, each approval works once and lasts 10 minutes, and duplicate BVNs are refused before NIBSS is asked to send anything.
- **Providers.** `kyc.Verifier` (a BVN or NIN lookup returning name, date of birth and phone), `kyc.BVNConsenter` (the approval code) and `kyc.Screener` are interfaces. Smile ID implements all three (`internal/kyc/smileid`: BVN consent, Enhanced KYC with `BVN_MFA` and `NIN_V2`, and the one-time AML check). Turn it on with `KYC_PROVIDER=smileid`, `SMILEID_PARTNER_ID`, `SMILEID_API_KEY`, `SMILEID_PRIVACY_URL` and `SMILEID_ENV` (`sandbox` until launch, then `production`, which `APP_ENV=production` insists on). Dojah or NIBSS directly can be added later by implementing the same three interfaces.

### What the partner bank must confirm

1. **Tier limits.** Published figures differ between sources. The defaults are ₦50,000 a day and ₦300,000 held for Tier 1, ₦200,000 and ₦500,000 for Tier 2, and ₦5,000,000 with no cap for Tier 3. Some sources and banks use other daily limits.
2. **Whether Tier 1 can stay phone-only.** The CBN's 2023 customer due diligence regulations expect a BVN or NIN to be linked from the first tier, and many banks now open Tier 1 only with a BVN. If the partner requires that, change the policy so phone-only accounts can receive but not send, or require an ID at sign-up. The tier engine supports both. The app's first-run flow would need a BVN step.
3. **Tier 3 requirements.** Many banks require a verified address (and sometimes a photo ID or a selfie liveness check) for Tier 3. Add `address` to tier 3's `requires` to switch that on. A selfie or liveness check needs a provider and isn't built.
4. **Screening.** Which lists, how often they are refreshed, and whether every transaction must be screened as well as onboarding. A 2026 CBN circular on automated AML is reported to expect screening at onboarding and on transactions.

## Rewards are now settings, not code

Every placeholder amount is now a setting that marketing or ops can change through the ops API. Built-in defaults apply until a setting is set. Each change needs a reason, is checked (prizes up to ₦10,000, cashback up to 10%), and is kept in a history.

| Setting | What it holds | Budget |
| --- | --- | --- |
| `rewards` | Check-in prizes for days 1 to 7, the prize for each task, how long vouchers last, and on or off. | `monthly_budget` on `system:rewards`. Once it's spent, prizes pause and the app says so. |
| `cashback` | A rate for each biller (basis points), the most cashback on one payment, and on or off. | `monthly_budget` on `system:cashback`. Once it's spent, billers show 0% and payments earn none. It is checked again when the biller confirms. |
| `referrals` | The invite bonus and how many days a new customer has to add a code. | `monthly_budget` on `system:referral_rewards`. |

```
GET  /v1/ops/settings
GET  /v1/ops/settings/rewards
PUT  /v1/ops/settings/rewards          {"value": {...}, "reason": "Q1 budget"}
GET  /v1/ops/settings/rewards/history
```

What's still needed is a decision, not code. Marketing needs to set the real amounts and monthly budgets, and finance needs to confirm that cashback rates sit inside the bill aggregator's commission once that contract is signed. A budget check can go over by one payout when two happen at the same moment, which is acceptable for marketing money.

## Still to do before launch

**Needs a partner or provider (no code can close these):**
- Partner bank rail, NIP inbound webhooks and settlement. Also agree the webhook signature scheme with the bank, including a timestamp against replays (credits are already idempotent per NIP session).
- A real SMS or WhatsApp OTP provider.
- Smile ID production keys (the client is built and tested against a stand-in of their API; it still needs a run against their sandbox with real test keys), plus NIMC's `enterprise_id` registered on the Smile ID dashboard for `NIN_V2`.
- A bill aggregator.

**Security, next steps:**
- An external penetration test and a code review of the Android app. The CBN's risk-based cybersecurity framework expects regular independent testing.
- Move secrets (`AUTH_SECRET`, `OPS_KEY`, `WEBHOOK_SECRET`, `KYC_HASH_KEY`) to a secrets manager and plan rotation. `KYC_HASH_KEY` must never change.
- Replace the single ops key with personal sign-in for ops staff (SSO and MFA), and give agents roles. `X-Ops-Agent` is a stopgap that records who acted but doesn't prove it.
- A rate limiter shared between servers (in Redis or Postgres). Today each server keeps its own count.
- Escalating PIN lockouts and an alert to the customer after repeated lockouts. Today it is 5 tries per 30 minutes, indefinitely.
- Certificate pinning and root and tamper detection in the app, and screenshot blocking on screens that show card details.
- Transaction monitoring: rules for unusual activity (many new payees, sudden large amounts, mule patterns), a case queue, and NFIU reporting (suspicious transaction reports, plus cash or currency reports where they apply).

**Compliance and paperwork:**
- A privacy policy and terms of service, shown in the app (still "coming soon"), a lawful basis and retention schedule under the NDPA, and a data protection officer registered with the NDPC.
- Consumer protection: a complaints process with the CBN's response times, and published fees.
- Record keeping: CBN rules require customer and transaction records to be kept for at least 5 years after the relationship ends. Nothing in the schema deletes them, but the retention policy should be written down.
