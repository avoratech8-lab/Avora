// Package kyc runs the CBN's tiered KYC. Phone-only accounts start at tier
// 1; a verified BVN or NIN gives tier 2; both give tier 3. Each tier caps
// how much can leave the wallet in a day and how much it may hold.
//
// Onboarding checks, in order:
//   - the number is 11 digits and the customer hasn't failed too often today;
//   - the ID isn't already behind another Avora account (kept as a keyed
//     hash, never in full);
//   - for a BVN, the customer approves the lookup with a code NIBSS sends
//     to the phone or email their bank holds (NIBSS's consent rule, without
//     which a provider gets no name or date of birth back);
//   - the record exists (BVN through NIBSS, NIN through NIMC, via whichever
//     provider is signed) and its date of birth matches what the customer
//     typed;
//   - a second ID belongs to the same person as the first (name and date of
//     birth);
//   - the person isn't on a sanctions or PEP list. A hit puts the account
//     in review for compliance instead of raising the tier.
//
// The legal name on the ID becomes the account name, so nobody can send
// money as someone they aren't.
//
// The tier limits and what each tier needs are the "kyc_tiers" setting.
// The defaults follow the commonly published CBN tiers and must be
// confirmed with the partner bank before launch.
package kyc

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
	"avora/backend/internal/settings"
)

var (
	ErrInvalid      = errors.New("kyc: invalid request")
	ErrMismatch     = errors.New("kyc: details don't match")
	ErrNotFound     = errors.New("kyc: no record for that number")
	ErrDuplicate    = errors.New("kyc: id already used by another account")
	ErrTooManyTries = errors.New("kyc: too many tries")
	ErrInReview     = errors.New("kyc: account in review")
	ErrNotReady     = errors.New("kyc: not ready")
	// ErrConsentNeeded means a BVN needs its approval code: start with
	// StartBVN, send the code with SendBVNCode, then Verify with both.
	ErrConsentNeeded = errors.New("kyc: bvn approval code needed")
	ErrBadCode       = errors.New("kyc: wrong or expired approval code")
)

// Requirements a tier can name.
const (
	NeedID      = "id"      // a BVN or a NIN
	NeedBVN     = "bvn"     //
	NeedNIN     = "nin"     //
	NeedAddress = "address" // a verified home address
)

type Limits struct {
	Tier       int      `json:"tier"`
	DailySend  int64    `json:"daily_send"`  // kobo
	MaxBalance int64    `json:"max_balance"` // kobo; 0 means no cap
	Requires   []string `json:"requires"`    // on top of the tier below
	Needs      string   `json:"needs"`       // Requires in words, for the app
}

// Policy is the "kyc_tiers" setting.
type Policy struct {
	Tiers []Limits `json:"tiers"`
	// EnforceMaxBalance refuses money in (from other banks and from Avora
	// customers) that would take a wallet past its tier's balance cap.
	EnforceMaxBalance bool `json:"enforce_max_balance"`
	// MaxFailuresPerDay is how many failed checks a customer gets in 24
	// hours before they must wait or call support.
	MaxFailuresPerDay int `json:"max_failures_per_day"`
}

// DefaultPolicy is what applies until compliance sets the "kyc_tiers"
// setting.
func DefaultPolicy() Policy {
	return Policy{
		Tiers: []Limits{
			{Tier: 1, DailySend: 50_000_00, MaxBalance: 300_000_00, Requires: []string{}},
			{Tier: 2, DailySend: 200_000_00, MaxBalance: 500_000_00, Requires: []string{NeedID}},
			{Tier: 3, DailySend: 5_000_000_00, MaxBalance: 0, Requires: []string{NeedBVN, NeedNIN}},
		},
		EnforceMaxBalance: true,
		MaxFailuresPerDay: 5,
	}
}

func (p *Policy) Validate() error {
	if len(p.Tiers) != 3 {
		return errors.New("there must be exactly 3 tiers")
	}
	for i, t := range p.Tiers {
		if t.Tier != i+1 {
			return errors.New("tiers must be listed 1, 2, 3")
		}
		if t.DailySend <= 0 || t.MaxBalance < 0 {
			return fmt.Errorf("tier %d: daily_send must be positive and max_balance 0 or more", t.Tier)
		}
		if i > 0 {
			prev := p.Tiers[i-1]
			if t.DailySend < prev.DailySend || (prev.MaxBalance != 0 && t.MaxBalance != 0 && t.MaxBalance < prev.MaxBalance) ||
				(prev.MaxBalance == 0 && t.MaxBalance != 0) {
				return fmt.Errorf("tier %d's limits must be at least tier %d's", t.Tier, prev.Tier)
			}
			if len(t.Requires) == 0 {
				return fmt.Errorf("tier %d must require something", t.Tier)
			}
		}
		for _, r := range t.Requires {
			if !slices.Contains([]string{NeedID, NeedBVN, NeedNIN, NeedAddress}, r) {
				return fmt.Errorf("tier %d: unknown requirement %q (use id, bvn, nin or address)", t.Tier, r)
			}
		}
		if i == 0 && len(t.Requires) > 0 {
			return errors.New("tier 1 is the phone-only tier and can't require an ID")
		}
	}
	if p.MaxFailuresPerDay < 1 || p.MaxFailuresPerDay > 20 {
		return errors.New("max_failures_per_day must be 1 to 20")
	}
	return nil
}

func init() {
	settings.Register("kyc_tiers", "KYC tier limits, what each tier needs, balance caps on money in, and retry limits.",
		func() any { p := DefaultPolicy(); return &p })
}

// LoadPolicy is the KYC policy in effect now.
func LoadPolicy(ctx context.Context, db ledger.DB) (Policy, error) {
	p := DefaultPolicy()
	if err := settings.Load(ctx, db, "kyc_tiers", &p); err != nil {
		return Policy{}, err
	}
	for i := range p.Tiers {
		p.Tiers[i].Needs = needs(p.Tiers[i].Requires)
		if p.Tiers[i].Requires == nil {
			p.Tiers[i].Requires = []string{}
		}
	}
	return p, nil
}

func needs(req []string) string {
	if len(req) == 0 {
		return "Phone number"
	}
	words := map[string]string{NeedID: "BVN or NIN", NeedBVN: "BVN", NeedNIN: "NIN", NeedAddress: "home address"}
	var out []string
	for _, r := range req {
		out = append(out, words[r])
	}
	return strings.Join(out, " and ")
}

func (p Policy) limits(tier int) Limits {
	for _, t := range p.Tiers {
		if t.Tier == tier {
			return t
		}
	}
	return p.Tiers[0]
}

// tierFor is the highest tier whose requirements, and those of every tier
// below it, are met.
func (p Policy) tierFor(bvn, nin, address bool) int {
	tier := 1
	for _, t := range p.Tiers[1:] {
		for _, r := range t.Requires {
			ok := map[string]bool{NeedID: bvn || nin, NeedBVN: bvn, NeedNIN: nin, NeedAddress: address}[r]
			if !ok {
				return tier
			}
		}
		tier = t.Tier
	}
	return tier
}

// Identity is what a BVN or NIN record says about its holder.
type Identity struct {
	FirstName   string
	MiddleName  string
	LastName    string
	DateOfBirth time.Time // a date; the time is ignored
	Phone       string    // on the record, for the audit trail
}

func (i Identity) Name() string {
	return strings.Join(strings.Fields(i.FirstName+" "+i.LastName), " ")
}

func (i Identity) FullName() string {
	return strings.Join(strings.Fields(i.FirstName+" "+i.MiddleName+" "+i.LastName), " ")
}

// LookupRequest is one BVN or NIN lookup.
type LookupRequest struct {
	Kind   string // bvn or nin
	Number string
	// Session is the approved BVN consent session from BVNConsenter, for
	// providers that need one.
	Session string
	// UserRef names the customer to the provider, for its audit trail. It
	// is not personal data.
	UserRef string
}

// Verifier looks up a BVN or NIN with whichever identity provider is
// signed (Smile ID, Dojah, or NIBSS and NIMC directly). It returns
// ErrNotFound when there's no such record.
type Verifier interface {
	Lookup(ctx context.Context, req LookupRequest) (Identity, error)
}

// Contact is somewhere NIBSS can send a BVN approval code: the phone or
// email the customer's bank holds, shown masked.
type Contact struct {
	Mode string `json:"mode"` // as the provider names it, such as sms or email
	To   string `json:"to"`   // masked, such as 0803***4567
}

// BVNConsenter runs NIBSS's consent step for a BVN: the customer gets a
// code on a contact their bank holds and gives it back, which proves the
// BVN is theirs and lets the provider return the full record.
type BVNConsenter interface {
	// StartConsent opens a session for a BVN and lists where a code can go.
	StartConsent(ctx context.Context, bvn string) (session string, contacts []Contact, err error)
	// SendCode sends the code to one of the session's contacts.
	SendCode(ctx context.Context, session, mode string) error
	// ConfirmCode checks the code the customer typed. It returns
	// ErrBadCode if it's wrong or expired.
	ConfirmCode(ctx context.Context, session, code string) error
}

// Hit is a possible sanctions or PEP list match.
type Hit struct {
	Match  bool
	List   string // such as "UN", "OFAC", "NFIU", "PEP"
	Detail string
}

// ScreenRequest is who to screen: the person on the verified ID, with the
// phone number they signed up with.
type ScreenRequest struct {
	Identity
	Phone   string // +234...
	UserRef string
}

// Screener checks a person against sanctions and politically exposed
// person lists.
type Screener interface {
	Screen(ctx context.Context, req ScreenRequest) (Hit, error)
}

// Sandbox stands in for all three until a provider is signed. Every record
// is "Sandbox Customer", born 1 January 1990. Numbers ending in 0 have no
// record; numbers ending in 7 belong to "Watch Listed", whom the sandbox
// screener flags. The BVN approval code is always SandboxCode.
type Sandbox struct{}

// SandboxCode is the BVN approval code the sandbox accepts.
const SandboxCode = "123456"

func (Sandbox) Lookup(_ context.Context, req LookupRequest) (Identity, error) {
	dob := time.Date(1990, 1, 1, 0, 0, 0, 0, time.UTC)
	switch {
	case strings.HasSuffix(req.Number, "0"):
		return Identity{}, ErrNotFound
	case strings.HasSuffix(req.Number, "7"):
		return Identity{FirstName: "Watch", LastName: "Listed", DateOfBirth: dob}, nil
	}
	return Identity{FirstName: "Sandbox", LastName: "Customer", DateOfBirth: dob}, nil
}

func (Sandbox) Screen(_ context.Context, req ScreenRequest) (Hit, error) {
	if strings.EqualFold(req.FullName(), "Watch Listed") {
		return Hit{Match: true, List: "SANDBOX", Detail: "sandbox watch list"}, nil
	}
	return Hit{}, nil
}

func (Sandbox) StartConsent(_ context.Context, bvn string) (string, []Contact, error) {
	if strings.HasSuffix(bvn, "0") {
		return "", nil, ErrNotFound
	}
	last := bvn[len(bvn)-4:]
	return "sandbox-" + last, []Contact{{Mode: "sms", To: "0803***" + last}, {Mode: "email", To: "s*****@example.com"}}, nil
}

func (Sandbox) SendCode(context.Context, string, string) error { return nil }

func (Sandbox) ConfirmCode(_ context.Context, _, code string) error {
	if code != SandboxCode {
		return ErrBadCode
	}
	return nil
}

type Status struct {
	Tier          int      `json:"tier"`
	BVNVerified   bool     `json:"bvn_verified"`
	NINVerified   bool     `json:"nin_verified"`
	LegalName     string   `json:"legal_name"`     // from the ID, once verified
	Address       string   `json:"address"`        //
	AddressStatus string   `json:"address_status"` // none, pending, verified, rejected
	Review        string   `json:"review"`         // clear, review (compliance is checking), rejected
	TriesLeft     int      `json:"tries_left"`     // failed checks allowed before the day's limit
	BVNNeedsCode  bool     `json:"bvn_needs_code"` // a BVN goes through StartBVN and an approval code
	Limits        Limits   `json:"limits"`
	Tiers         []Limits `json:"tiers"`
	Next          *Limits  `json:"next"` // the next tier up, if any
}

type Service struct {
	db       *pgxpool.Pool
	v        Verifier
	screener Screener
	consent  BVNConsenter
	hashKey  []byte
	now      func() time.Time

	// RequireBVNConsent makes every BVN check go through the approval
	// code (StartBVN, SendBVNCode, then Verify with the code). NIBSS
	// requires it for full BVN records.
	RequireBVNConsent bool

	// OnVerified, if set, runs in the same transaction when a customer
	// first reaches tier 2; referral rewards hang off it.
	OnVerified func(ctx context.Context, tx pgx.Tx, userID int64) error
}

// NewService uses v for lookups and, if it also implements Screener or
// BVNConsenter, for screening and BVN approval codes; set others with
// Screen and Consent.
func NewService(db *pgxpool.Pool, v Verifier) *Service {
	s := &Service{db: db, v: v, now: time.Now, hashKey: []byte("avora-kyc-sandbox-key")}
	if sc, ok := v.(Screener); ok {
		s.screener = sc
	}
	if c, ok := v.(BVNConsenter); ok {
		s.consent = c
	}
	return s
}

// Consent sets who runs the BVN approval code step.
func (s *Service) Consent(c BVNConsenter) { s.consent = c }

// Screen sets the sanctions and PEP screener.
func (s *Service) Screen(sc Screener) { s.screener = sc }

// HashKey sets the key ID numbers are hashed with. It must be secret and
// never change, or a customer could open a second account with the same ID.
func (s *Service) HashKey(k []byte) { s.hashKey = k }

func (s *Service) hash(kind, number string) string {
	m := hmac.New(sha256.New, s.hashKey)
	m.Write([]byte(kind + ":" + number))
	return hex.EncodeToString(m.Sum(nil))
}

func (s *Service) Status(ctx context.Context, userID int64) (Status, error) {
	p, err := LoadPolicy(ctx, s.db)
	if err != nil {
		return Status{}, err
	}
	var st Status
	var bvn, nin string
	if err := s.db.QueryRow(ctx, `select kyc_tier, bvn_last4, nin_last4, legal_name, address, address_status, kyc_review
		from users where id = $1`, userID).
		Scan(&st.Tier, &bvn, &nin, &st.LegalName, &st.Address, &st.AddressStatus, &st.Review); err != nil {
		return Status{}, err
	}
	st.BVNVerified, st.NINVerified = bvn != "", nin != ""
	// The stored tier is what was earned under the policy at the time; a
	// stricter policy since applies at once.
	if t := p.tierFor(st.BVNVerified, st.NINVerified, st.AddressStatus == "verified"); t < st.Tier {
		st.Tier = t
	}
	if st.Review != "clear" {
		st.Tier = 1
	}
	st.Limits = p.limits(st.Tier)
	st.Tiers = p.Tiers
	if st.Tier < len(p.Tiers) {
		next := p.limits(st.Tier + 1)
		st.Next = &next
	}
	failed, err := s.failures(ctx, s.db, userID)
	if err != nil {
		return Status{}, err
	}
	st.TriesLeft = max(0, p.MaxFailuresPerDay-failed)
	st.BVNNeedsCode = s.RequireBVNConsent
	return st, nil
}

func (s *Service) failures(ctx context.Context, db ledger.DB, userID int64) (int, error) {
	var n int
	err := db.QueryRow(ctx, `select count(*) from kyc_attempts where user_id = $1 and outcome <> 'verified'
		and outcome <> 'review' and created_at > $2`, userID, s.now().Add(-24*time.Hour)).Scan(&n)
	return n, err
}

// VerifyRequest is a customer's BVN or NIN, with the date of birth they
// give, which must match the record.
type VerifyRequest struct {
	UserID, WalletID int64
	Kind             string // bvn or nin
	Number           string
	DateOfBirth      string // YYYY-MM-DD
	Consent          bool   // the customer agreed to the check
	// For a BVN when RequireBVNConsent is on: the consent StartBVN opened
	// and the code NIBSS sent.
	ConsentID int64
	Code      string
}

var (
	idRe   = regexp.MustCompile(`^\d{11}$`)
	codeRe = regexp.MustCompile(`^\d{4,8}$`)
)

// ConsentTTL is how long a customer has to type the BVN approval code.
const ConsentTTL = 10 * time.Minute

// account is what the checks need to know about the customer.
type account struct {
	policy   Policy
	tier     int
	legal    string
	knownDOB *time.Time
	phone    string
	hash     string // the ID number's keyed hash
	dob      time.Time
	already  bool // verified before with this same number
}

// precheck runs the checks that come before asking a provider anything:
// the request is well formed, the account isn't in review or out of tries,
// and the ID isn't someone else's.
func (s *Service) precheck(ctx context.Context, userID int64, kind, number, dateOfBirth string, consent bool) (account, error) {
	var a account
	if kind != "bvn" && kind != "nin" {
		return a, fmt.Errorf("%w: type must be bvn or nin", ErrInvalid)
	}
	if !idRe.MatchString(number) {
		return a, fmt.Errorf("%w: %s must be 11 digits", ErrInvalid, strings.ToUpper(kind))
	}
	dob, err := time.Parse("2006-01-02", dateOfBirth)
	if err != nil {
		return a, fmt.Errorf("%w: enter your date of birth", ErrInvalid)
	}
	a.dob = dob
	if !consent {
		return a, fmt.Errorf("%w: you need to agree to the check first", ErrInvalid)
	}
	if a.policy, err = LoadPolicy(ctx, s.db); err != nil {
		return a, err
	}
	var bvnHash, ninHash *string
	var review string
	if err := s.db.QueryRow(ctx, `select kyc_tier, bvn_hash, nin_hash, legal_name, date_of_birth, kyc_review, phone
		from users where id = $1`, userID).
		Scan(&a.tier, &bvnHash, &ninHash, &a.legal, &a.knownDOB, &review, &a.phone); err != nil {
		return a, err
	}
	if review != "clear" {
		return a, ErrInReview
	}
	if failed, err := s.failures(ctx, s.db, userID); err != nil {
		return a, err
	} else if failed >= a.policy.MaxFailuresPerDay {
		return a, ErrTooManyTries
	}
	a.hash = s.hash(kind, number)
	if mine := map[string]*string{"bvn": bvnHash, "nin": ninHash}[kind]; mine != nil {
		if *mine == a.hash {
			a.already = true
			return a, nil
		}
		return a, fmt.Errorf("%w: your %s is already verified", ErrInvalid, strings.ToUpper(kind))
	}
	var taken bool
	if err := s.db.QueryRow(ctx, `select exists (select 1 from users where (bvn_hash = $1 or nin_hash = $1) and id <> $2)`,
		a.hash, userID).Scan(&taken); err != nil {
		return a, err
	}
	if taken {
		return a, s.fail(ctx, userID, kind, "duplicate", "", ErrDuplicate)
	}
	return a, nil
}

// BVNConsent is an open BVN approval: where the code can go, and until
// when it can be used.
type BVNConsent struct {
	ID        int64     `json:"consent_id"`
	Contacts  []Contact `json:"contacts"`
	SentTo    string    `json:"sent_to"` // the contact the code went to, once sent
	ExpiresAt time.Time `json:"expires_at"`
}

// StartBVNRequest opens the approval step for a BVN.
type StartBVNRequest struct {
	UserID      int64
	Number      string
	DateOfBirth string
	Consent     bool
}

// StartBVN checks what it can before the provider is asked, then opens a
// consent session and lists where NIBSS can send the approval code. Only
// the BVN's keyed hash is kept; the customer gives the number again with
// the code.
func (s *Service) StartBVN(ctx context.Context, req StartBVNRequest) (BVNConsent, error) {
	if s.consent == nil {
		return BVNConsent{}, fmt.Errorf("%w: BVN approval codes aren't set up", ErrNotReady)
	}
	a, err := s.precheck(ctx, req.UserID, "bvn", req.Number, req.DateOfBirth, req.Consent)
	if err != nil {
		return BVNConsent{}, err
	}
	if a.already {
		return BVNConsent{}, fmt.Errorf("%w: your BVN is already verified", ErrNotReady)
	}
	// Each session costs money and sends the customer a message, so they
	// get as many a day as failed tries.
	var opened int
	if err := s.db.QueryRow(ctx, `select count(*) from kyc_consents where user_id = $1 and created_at > $2`,
		req.UserID, s.now().Add(-24*time.Hour)).Scan(&opened); err != nil {
		return BVNConsent{}, err
	}
	if opened >= a.policy.MaxFailuresPerDay {
		return BVNConsent{}, ErrTooManyTries
	}
	session, contacts, err := s.consent.StartConsent(ctx, req.Number)
	if errors.Is(err, ErrNotFound) {
		return BVNConsent{}, s.fail(ctx, req.UserID, "bvn", "not_found", "", ErrMismatch)
	}
	if err != nil {
		return BVNConsent{}, s.fail(ctx, req.UserID, "bvn", "error", "consent: "+err.Error(), err)
	}
	if len(contacts) == 0 {
		// NIBSS has no phone or email for this BVN; the bank must update it.
		return BVNConsent{}, s.fail(ctx, req.UserID, "bvn", "no_contact", "",
			fmt.Errorf("%w: your bank has no phone number or email on your BVN. Ask your bank to update it, or verify with your NIN", ErrNotReady))
	}
	c := BVNConsent{Contacts: contacts, ExpiresAt: s.now().Add(ConsentTTL)}
	if err := s.db.QueryRow(ctx, `insert into kyc_consents (user_id, number_hash, session, contacts, expires_at)
		values ($1, $2, $3, $4, $5) returning id`, req.UserID, a.hash, session, contacts, c.ExpiresAt).Scan(&c.ID); err != nil {
		return BVNConsent{}, err
	}
	return c, nil
}

// SendBVNCode asks NIBSS to send the approval code to one of the
// consent's contacts. Calling it again resends.
func (s *Service) SendBVNCode(ctx context.Context, userID, consentID int64, mode string) (BVNConsent, error) {
	c, session, err := s.openConsent(ctx, userID, consentID)
	if err != nil {
		return BVNConsent{}, err
	}
	i := slices.IndexFunc(c.Contacts, func(x Contact) bool { return x.Mode == mode })
	if i < 0 {
		return BVNConsent{}, fmt.Errorf("%w: pick where to send the code", ErrInvalid)
	}
	if err := s.consent.SendCode(ctx, session, mode); err != nil {
		return BVNConsent{}, err
	}
	c.SentTo = c.Contacts[i].To
	if _, err := s.db.Exec(ctx, `update kyc_consents set mode = $2 where id = $1`, consentID, mode); err != nil {
		return BVNConsent{}, err
	}
	return c, nil
}

// openConsent is a consent of this customer's that's unused and unexpired.
func (s *Service) openConsent(ctx context.Context, userID, consentID int64) (BVNConsent, string, error) {
	c := BVNConsent{ID: consentID}
	var session, mode string
	var used *time.Time
	err := s.db.QueryRow(ctx, `select session, contacts, mode, expires_at, used_at from kyc_consents
		where id = $1 and user_id = $2`, consentID, userID).Scan(&session, &c.Contacts, &mode, &c.ExpiresAt, &used)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && (used != nil || !s.now().Before(c.ExpiresAt))) {
		return BVNConsent{}, "", fmt.Errorf("%w: that approval has expired. Start again", ErrBadCode)
	}
	if err != nil {
		return BVNConsent{}, "", err
	}
	for _, x := range c.Contacts {
		if x.Mode == mode {
			c.SentTo = x.To
		}
	}
	return c, session, nil
}

// confirm checks the approval code for a BVN and uses up the consent. It
// returns the provider's session for the lookup.
func (s *Service) confirm(ctx context.Context, req VerifyRequest, hash string) (string, error) {
	if req.ConsentID == 0 {
		return "", ErrConsentNeeded
	}
	if !codeRe.MatchString(req.Code) {
		return "", fmt.Errorf("%w: enter the code we sent you", ErrInvalid)
	}
	c, session, err := s.openConsent(ctx, req.UserID, req.ConsentID)
	if err != nil {
		return "", err
	}
	var numberHash string
	if err := s.db.QueryRow(ctx, `select number_hash from kyc_consents where id = $1`, c.ID).Scan(&numberHash); err != nil {
		return "", err
	}
	if !hmac.Equal([]byte(numberHash), []byte(hash)) {
		return "", fmt.Errorf("%w: that approval was for a different BVN", ErrInvalid)
	}
	if c.SentTo == "" {
		return "", fmt.Errorf("%w: pick where to send the code first", ErrNotReady)
	}
	err = s.consent.ConfirmCode(ctx, session, req.Code)
	if errors.Is(err, ErrBadCode) {
		return "", s.fail(ctx, req.UserID, "bvn", "bad_code", "", ErrBadCode)
	}
	if err != nil {
		return "", s.fail(ctx, req.UserID, "bvn", "error", "consent: "+err.Error(), err)
	}
	// Single use: a used approval can't unlock a second lookup.
	tag, err := s.db.Exec(ctx, `update kyc_consents set used_at = now() where id = $1 and used_at is null`, c.ID)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() == 0 {
		return "", fmt.Errorf("%w: that approval has been used. Start again", ErrBadCode)
	}
	return session, nil
}

// Verify checks a BVN or NIN and raises the tier. Only the last four
// digits and a keyed hash of the number are stored.
func (s *Service) Verify(ctx context.Context, req VerifyRequest) (Status, error) {
	kind := req.Kind
	a, err := s.precheck(ctx, req.UserID, kind, req.Number, req.DateOfBirth, req.Consent)
	if err != nil {
		return Status{}, err
	}
	if a.already {
		return s.Status(ctx, req.UserID) // already verified with this number
	}
	p, legal, knownDOB, dob := a.policy, a.legal, a.knownDOB, a.dob

	var session string
	if kind == "bvn" && s.RequireBVNConsent {
		if session, err = s.confirm(ctx, req, a.hash); err != nil {
			return Status{}, err
		}
	}

	id, err := s.v.Lookup(ctx, LookupRequest{Kind: kind, Number: req.Number, Session: session, UserRef: UserRef(req.UserID)})
	if errors.Is(err, ErrNotFound) {
		return Status{}, s.fail(ctx, req.UserID, kind, "not_found", "", ErrMismatch)
	}
	if err != nil {
		return Status{}, s.fail(ctx, req.UserID, kind, "error", err.Error(), err)
	}
	if !sameDay(id.DateOfBirth, dob) {
		return Status{}, s.fail(ctx, req.UserID, kind, "mismatch", "date of birth", ErrMismatch)
	}
	if legal != "" && (!SameName(legal, id.FullName()) || (knownDOB != nil && !sameDay(*knownDOB, id.DateOfBirth))) {
		return Status{}, s.fail(ctx, req.UserID, kind, "mismatch", "not the same person as the first ID", ErrMismatch)
	}

	outcome := "verified"
	var hit Hit
	if legal == "" && s.screener != nil {
		if hit, err = s.screener.Screen(ctx, ScreenRequest{Identity: id, Phone: a.phone, UserRef: UserRef(req.UserID)}); err != nil {
			return Status{}, s.fail(ctx, req.UserID, kind, "error", "screening: "+err.Error(), err)
		}
		if hit.Match {
			outcome = "review"
		}
	}

	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Status{}, err
	}
	defer tx.Rollback(ctx)
	// kind is checked above, so these are fixed column names.
	_, err = tx.Exec(ctx, `update users set `+kind+`_last4 = $2, `+kind+`_hash = $3,
			legal_name = case when legal_name = '' then $4 else legal_name end,
			name = case when legal_name = '' then $5 else name end,
			date_of_birth = coalesce(date_of_birth, $6::date),
			kyc_review = $7, kyc_review_reason = $8
		where id = $1`, req.UserID, req.Number[7:], a.hash, id.FullName(), id.Name(), id.DateOfBirth.Format("2006-01-02"),
		map[bool]string{true: "review", false: "clear"}[hit.Match], strings.TrimSpace(hit.List+" "+hit.Detail))
	if err != nil {
		var unique interface{ SQLState() string }
		if errors.As(err, &unique) && unique.SQLState() == "23505" {
			tx.Rollback(ctx)
			return Status{}, s.fail(ctx, req.UserID, kind, "duplicate", "", ErrDuplicate)
		}
		return Status{}, err
	}
	if _, err := tx.Exec(ctx, `insert into kyc_attempts (user_id, kind, outcome, detail) values ($1, $2, $3, $4)`,
		req.UserID, kind, outcome, hit.List); err != nil {
		return Status{}, err
	}
	if hit.Match {
		if err := notify.Add(ctx, tx, req.WalletID, "account", "We're checking your details",
			"Thanks for verifying. Our team needs to take a closer look before we raise your limits. We'll let you know, usually within 2 working days.", ""); err != nil {
			return Status{}, err
		}
		if err := tx.Commit(ctx); err != nil {
			return Status{}, err
		}
		return s.Status(ctx, req.UserID)
	}
	if err := s.raise(ctx, tx, p, req.UserID, req.WalletID, a.tier); err != nil {
		return Status{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Status{}, err
	}
	return s.Status(ctx, req.UserID)
}

// UserRef is how a customer is named to identity providers: an opaque
// reference, never their phone or name.
func UserRef(userID int64) string { return fmt.Sprintf("avora-%d", userID) }

// raise recomputes the stored tier and tells the customer if it went up.
func (s *Service) raise(ctx context.Context, tx pgx.Tx, p Policy, userID, walletID int64, before int) error {
	var bvn, nin, addr string
	var review string
	if err := tx.QueryRow(ctx, `select bvn_last4, nin_last4, address_status, kyc_review from users where id = $1`, userID).
		Scan(&bvn, &nin, &addr, &review); err != nil {
		return err
	}
	after := p.tierFor(bvn != "", nin != "", addr == "verified")
	if review != "clear" {
		after = 1
	}
	if _, err := tx.Exec(ctx, `update users set kyc_tier = $2 where id = $1`, userID, after); err != nil {
		return err
	}
	if before < 2 && after >= 2 && s.OnVerified != nil {
		if err := s.OnVerified(ctx, tx, userID); err != nil {
			return err
		}
	}
	if after > before {
		l := p.limits(after)
		return notify.Add(ctx, tx, walletID, "account", fmt.Sprintf("You're now on Tier %d", after),
			fmt.Sprintf("You can now send up to %s a day.", notify.Naira(l.DailySend)), "")
	}
	return nil
}

// fail records a failed try and returns err.
func (s *Service) fail(ctx context.Context, userID int64, kind, outcome, detail string, err error) error {
	if _, e := s.db.Exec(ctx, `insert into kyc_attempts (user_id, kind, outcome, detail) values ($1, $2, $3, $4)`,
		userID, kind, outcome, detail); e != nil {
		return e
	}
	return err
}

func sameDay(a, b time.Time) bool {
	return a.Year() == b.Year() && a.Month() == b.Month() && a.Day() == b.Day()
}

// SameName says whether two names on IDs belong to one person: every word
// of the shorter appears in the longer, ignoring case, punctuation and
// order (BVN and NIN records often list names differently, and one may
// leave out a middle name).
func SameName(a, b string) bool {
	wa, wb := nameWords(a), nameWords(b)
	if len(wa) == 0 || len(wb) == 0 {
		return false
	}
	if len(wa) > len(wb) {
		wa, wb = wb, wa
	}
	if len(wa) < 2 && len(wb) >= 2 {
		return false
	}
	for _, w := range wa {
		if !slices.Contains(wb, w) {
			return false
		}
	}
	return true
}

func nameWords(s string) []string {
	return strings.FieldsFunc(strings.ToLower(s), func(r rune) bool { return !unicode.IsLetter(r) })
}

// SubmitAddress records the customer's home address for checking. Ops (or
// the provider's callback) approve it with ReviewAddress.
func (s *Service) SubmitAddress(ctx context.Context, userID int64, address string) (Status, error) {
	address = strings.Join(strings.Fields(address), " ")
	if len(address) < 10 || len(address) > 200 {
		return Status{}, fmt.Errorf("%w: enter your full address: house number, street, town and state", ErrInvalid)
	}
	var bvn, nin, status, review string
	if err := s.db.QueryRow(ctx, `select bvn_last4, nin_last4, address_status, kyc_review from users where id = $1`, userID).
		Scan(&bvn, &nin, &status, &review); err != nil {
		return Status{}, err
	}
	switch {
	case review != "clear":
		return Status{}, ErrInReview
	case bvn == "" && nin == "":
		return Status{}, fmt.Errorf("%w: verify your BVN or NIN first", ErrNotReady)
	case status == "pending" || status == "verified":
		return Status{}, fmt.Errorf("%w: your address is already %s", ErrNotReady, status)
	}
	if _, err := s.db.Exec(ctx, `update users set address = $2, address_status = 'pending' where id = $1`, userID, address); err != nil {
		return Status{}, err
	}
	if _, err := s.db.Exec(ctx, `insert into kyc_attempts (user_id, kind, outcome) values ($1, 'address', 'pending')`, userID); err != nil {
		return Status{}, err
	}
	return s.Status(ctx, userID)
}

// ReviewAddress approves or rejects a pending address.
func (s *Service) ReviewAddress(ctx context.Context, userID int64, approve bool, reason string) (Status, error) {
	p, err := LoadPolicy(ctx, s.db)
	if err != nil {
		return Status{}, err
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Status{}, err
	}
	defer tx.Rollback(ctx)
	to := map[bool]string{true: "verified", false: "rejected"}[approve]
	var wallet int64
	var before int
	err = tx.QueryRow(ctx, `update users set address_status = $2 where id = $1 and address_status = 'pending'
		returning wallet_account_id, kyc_tier`, userID, to).Scan(&wallet, &before)
	if errors.Is(err, pgx.ErrNoRows) {
		return Status{}, fmt.Errorf("%w: no address waiting for review", ErrNotReady)
	}
	if err != nil {
		return Status{}, err
	}
	if _, err := tx.Exec(ctx, `insert into kyc_attempts (user_id, kind, outcome, detail) values ($1, 'address', $2, $3)`,
		userID, to, reason); err != nil {
		return Status{}, err
	}
	if approve {
		if err := s.raise(ctx, tx, p, userID, wallet, before); err != nil {
			return Status{}, err
		}
	} else if err := notify.Add(ctx, tx, wallet, "account", "We couldn't confirm your address",
		strings.TrimSpace("Please check it and send it again. "+reason), ""); err != nil {
		return Status{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Status{}, err
	}
	return s.Status(ctx, userID)
}

// Review is an account compliance needs to look at.
type Review struct {
	UserID    int64     `json:"user_id"`
	LegalName string    `json:"legal_name"`
	Reason    string    `json:"reason"`
	Since     time.Time `json:"since"`
}

// Reviews lists accounts waiting on a compliance decision.
func (s *Service) Reviews(ctx context.Context) ([]Review, error) {
	rows, err := s.db.Query(ctx, `select u.id, u.legal_name, u.kyc_review_reason,
			coalesce((select max(created_at) from kyc_attempts a where a.user_id = u.id and a.outcome = 'review'), u.created_at)
		from users u where u.kyc_review = 'review' order by 4`)
	if err != nil {
		return nil, err
	}
	out, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (Review, error) {
		var v Review
		err := r.Scan(&v.UserID, &v.LegalName, &v.Reason, &v.Since)
		return v, err
	})
	if out == nil {
		out = []Review{}
	}
	return out, err
}

// Decide clears an account in review (a false match) or rejects it. A
// rejected account is frozen, so no money can leave it, and stays on tier
// 1; compliance then files any report the law needs.
func (s *Service) Decide(ctx context.Context, userID int64, clear bool, reason string) (Status, error) {
	if strings.TrimSpace(reason) == "" {
		return Status{}, fmt.Errorf("%w: give a reason", ErrInvalid)
	}
	p, err := LoadPolicy(ctx, s.db)
	if err != nil {
		return Status{}, err
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Status{}, err
	}
	defer tx.Rollback(ctx)
	to := map[bool]string{true: "clear", false: "rejected"}[clear]
	var wallet int64
	var before int
	err = tx.QueryRow(ctx, `update users set kyc_review = $2, kyc_review_reason = $3 where id = $1 and kyc_review = 'review'
		returning wallet_account_id, kyc_tier`, userID, to, reason).Scan(&wallet, &before)
	if errors.Is(err, pgx.ErrNoRows) {
		return Status{}, fmt.Errorf("%w: that account isn't waiting for review", ErrNotReady)
	}
	if err != nil {
		return Status{}, err
	}
	if clear {
		if err := s.raise(ctx, tx, p, userID, wallet, before); err != nil {
			return Status{}, err
		}
	} else {
		if _, err := tx.Exec(ctx, `update users set frozen_at = coalesce(frozen_at, now()), kyc_tier = 1 where id = $1`, userID); err != nil {
			return Status{}, err
		}
		if _, err := tx.Exec(ctx, `delete from sessions where user_id = $1`, userID); err != nil {
			return Status{}, err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return Status{}, err
	}
	return s.Status(ctx, userID)
}

// Room is how much more a wallet may receive under its tier's balance
// cap; unlimited is true when there's no cap or caps aren't enforced.
func Room(ctx context.Context, db ledger.DB, walletID int64) (room int64, unlimited bool, err error) {
	p, err := LoadPolicy(ctx, db)
	if err != nil {
		return 0, false, err
	}
	if !p.EnforceMaxBalance {
		return 0, true, nil
	}
	tier, err := tierOf(ctx, db, p, walletID)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, true, nil // not a customer wallet
	}
	if err != nil {
		return 0, false, err
	}
	l := p.limits(tier)
	if l.MaxBalance == 0 {
		return 0, true, nil
	}
	var balance int64
	if err := db.QueryRow(ctx, `select balance from accounts where id = $1`, walletID).Scan(&balance); err != nil {
		return 0, false, err
	}
	return max(0, l.MaxBalance-balance), false, nil
}

// MaxBalance is the wallet's balance cap now, 0 for none.
func MaxBalance(ctx context.Context, db ledger.DB, walletID int64) (int64, error) {
	p, err := LoadPolicy(ctx, db)
	if err != nil {
		return 0, err
	}
	tier, err := tierOf(ctx, db, p, walletID)
	if err != nil {
		return 0, err
	}
	return p.limits(tier).MaxBalance, nil
}

func tierOf(ctx context.Context, db ledger.DB, p Policy, walletID int64) (int, error) {
	var tier int
	var bvn, nin, addr, review string
	err := db.QueryRow(ctx, `select kyc_tier, bvn_last4, nin_last4, address_status, kyc_review
		from users where wallet_account_id = $1`, walletID).Scan(&tier, &bvn, &nin, &addr, &review)
	if err != nil {
		return 0, err
	}
	tier = min(tier, p.tierFor(bvn != "", nin != "", addr == "verified"))
	if review != "clear" {
		tier = 1
	}
	return tier, nil
}

// ErrOverBalance is returned by CheckCap when a credit would take a wallet
// past its tier's balance cap.
var ErrOverBalance = errors.New("kyc: over the balance cap")

// CheckCap returns ErrOverBalance if the wallet now holds more than its
// tier allows. Call it inside the transaction, after posting the credit,
// so the wallet row is locked and the check sees the new balance.
func CheckCap(ctx context.Context, db ledger.DB, walletID int64) error {
	p, err := LoadPolicy(ctx, db)
	if err != nil || !p.EnforceMaxBalance {
		return err
	}
	tier, err := tierOf(ctx, db, p, walletID)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // not a customer wallet
	}
	if err != nil {
		return err
	}
	limit := p.limits(tier).MaxBalance
	if limit == 0 {
		return nil
	}
	var over bool
	if err := db.QueryRow(ctx, `select balance > $2 from accounts where id = $1`, walletID, limit).Scan(&over); err != nil {
		return err
	}
	if over {
		return ErrOverBalance
	}
	return nil
}
