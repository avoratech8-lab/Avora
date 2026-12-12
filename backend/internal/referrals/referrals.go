// Package referrals gives every customer a code to invite friends. The
// inviter is paid once the friend verifies a BVN or NIN, so rewards go to
// real, identified customers rather than throwaway sign-ups.
package referrals

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
	"avora/backend/internal/settings"
)

var (
	ErrInvalid     = errors.New("referrals: invalid request")
	ErrUnknownCode = errors.New("referrals: unknown code")
	ErrAlreadyUsed = errors.New("referrals: already joined with a code")
	ErrTooLate     = errors.New("referrals: too late to add a code")
	ErrOwnCode     = errors.New("referrals: own code")
)

// Config is the "referrals" setting.
type Config struct {
	// Enabled false stops new bonuses; codes can still be added.
	Enabled bool `json:"enabled"`
	// Reward is paid to the inviter, in kobo.
	Reward int64 `json:"reward"`
	// WindowDays is how long after sign-up a code can be added.
	WindowDays int `json:"window_days"`
	// MonthlyBudget caps bonuses paid from system:referral_rewards in a
	// calendar month (Lagos), in kobo; 0 means no cap.
	MonthlyBudget int64 `json:"monthly_budget"`
}

func (c Config) window() time.Duration { return time.Duration(c.WindowDays) * 24 * time.Hour }

func (c *Config) Validate() error {
	switch {
	case c.Reward < 0 || c.Reward > 10_000_00:
		return errors.New("reward must be ₦0 to ₦10,000")
	case c.WindowDays < 1 || c.WindowDays > 365:
		return errors.New("window_days must be 1 to 365")
	case c.MonthlyBudget < 0:
		return errors.New("monthly_budget can't be negative")
	}
	return nil
}

// DefaultConfig is what applies until ops set the "referrals" setting.
func DefaultConfig() Config { return Config{Enabled: true, Reward: 500_00, WindowDays: 30} }

func init() {
	settings.Register("referrals", "The invite bonus, how long a new customer has to add a code, and the monthly budget.",
		func() any { c := DefaultConfig(); return &c })
}

// Config is the referral setting in effect now: the stored one over the
// defaults this service was made with.
func (s *Service) Config(ctx context.Context) (Config, error) {
	c := s.cfg
	err := settings.Load(ctx, s.db, "referrals", &c)
	return c, err
}

type Summary struct {
	Code       string `json:"code"`
	Reward     int64  `json:"reward"`
	Invited    int    `json:"invited"`
	Rewarded   int    `json:"rewarded"`
	Earned     int64  `json:"earned"`
	JoinedWith string `json:"joined_with"` // the code this customer joined with, if any
	CanAddCode bool   `json:"can_add_code"`
	Paused     bool   `json:"paused"` // bonuses are off for now, or this month's budget is spent
}

type Service struct {
	db      *pgxpool.Pool
	cfg     Config
	account int64 // system:referral_rewards
	now     func() time.Time
}

func NewService(ctx context.Context, db *pgxpool.Pool, cfg Config) (*Service, error) {
	var acct int64
	if err := db.QueryRow(ctx, `select id from accounts where code = 'system:referral_rewards'`).Scan(&acct); err != nil {
		return nil, fmt.Errorf("referrals: rewards account missing; run migrations: %w", err)
	}
	return &Service{db: db, cfg: cfg, account: acct, now: time.Now}, nil
}

// Code alphabet without 0/O and 1/I, so codes read out loud survive.
const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

func newCode() (string, error) {
	b := make([]byte, 6)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	for i := range b {
		b[i] = alphabet[int(b[i])%len(alphabet)]
	}
	return "AV" + string(b), nil
}

// code returns the customer's code, making one the first time.
func (s *Service) code(ctx context.Context, userID int64) (string, error) {
	for range 5 {
		var code *string
		if err := s.db.QueryRow(ctx, `select referral_code from users where id = $1`, userID).Scan(&code); err != nil {
			return "", err
		}
		if code != nil {
			return *code, nil
		}
		c, err := newCode()
		if err != nil {
			return "", err
		}
		// A clash with another customer's code just means another try.
		if _, err := s.db.Exec(ctx, `
			update users set referral_code = $2 where id = $1 and referral_code is null
			and not exists (select 1 from users where referral_code = $2)`, userID, c); err != nil {
			return "", err
		}
	}
	return "", errors.New("referrals: could not make a code")
}

func (s *Service) Summary(ctx context.Context, userID int64) (Summary, error) {
	code, err := s.code(ctx, userID)
	if err != nil {
		return Summary{}, err
	}
	cfg, err := s.Config(ctx)
	if err != nil {
		return Summary{}, err
	}
	paused, err := s.paused(ctx, cfg)
	if err != nil {
		return Summary{}, err
	}
	sum := Summary{Code: code, Reward: cfg.Reward, Paused: paused}
	if paused {
		sum.Reward = 0
	}
	if err := s.db.QueryRow(ctx, `
		select count(*), count(rewarded_at), coalesce(sum(reward), 0)
		from referrals where referrer_user_id = $1`, userID).Scan(&sum.Invited, &sum.Rewarded, &sum.Earned); err != nil {
		return Summary{}, err
	}
	var joinedAt time.Time
	var with *string
	if err := s.db.QueryRow(ctx, `
		select u.created_at, r.referral_code from users u
		left join referrals x on x.referee_user_id = u.id
		left join users r on r.id = x.referrer_user_id
		where u.id = $1`, userID).Scan(&joinedAt, &with); err != nil {
		return Summary{}, err
	}
	if with != nil {
		sum.JoinedWith = *with
	}
	sum.CanAddCode = with == nil && s.now().Sub(joinedAt) < cfg.window()
	return sum, nil
}

// Join records that userID was invited with code. If they have already
// verified their identity, the inviter is paid straight away.
func (s *Service) Join(ctx context.Context, userID int64, code string) (Summary, error) {
	code = strings.ToUpper(strings.TrimSpace(code))
	if code == "" {
		return Summary{}, fmt.Errorf("%w: enter a code", ErrInvalid)
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Summary{}, err
	}
	defer tx.Rollback(ctx)

	var referrer int64
	err = tx.QueryRow(ctx, `select id from users where referral_code = $1`, code).Scan(&referrer)
	if errors.Is(err, pgx.ErrNoRows) {
		return Summary{}, ErrUnknownCode
	}
	if err != nil {
		return Summary{}, err
	}
	if referrer == userID {
		return Summary{}, ErrOwnCode
	}
	var joinedAt time.Time
	var tier int
	if err := tx.QueryRow(ctx, `select created_at, kyc_tier from users where id = $1 for update`, userID).
		Scan(&joinedAt, &tier); err != nil {
		return Summary{}, err
	}
	cfg, err := s.Config(ctx)
	if err != nil {
		return Summary{}, err
	}
	if s.now().Sub(joinedAt) >= cfg.window() {
		return Summary{}, ErrTooLate
	}
	tag, err := tx.Exec(ctx, `
		insert into referrals (referee_user_id, referrer_user_id) values ($1, $2)
		on conflict do nothing`, userID, referrer)
	if err != nil {
		return Summary{}, err
	}
	if tag.RowsAffected() == 0 {
		return Summary{}, ErrAlreadyUsed
	}
	if tier >= 2 {
		if err := s.Verified(ctx, tx, userID); err != nil {
			return Summary{}, err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return Summary{}, err
	}
	return s.Summary(ctx, userID)
}

// Verified pays the inviter, once, when an invited customer verifies their
// identity. It runs inside the caller's transaction.
func (s *Service) Verified(ctx context.Context, tx pgx.Tx, refereeID int64) error {
	cfg, err := s.Config(ctx)
	if err != nil {
		return err
	}
	reward := cfg.Reward
	if paused, err := s.paused(ctx, cfg); err != nil {
		return err
	} else if paused {
		reward = 0
	} else if ok, err := settings.WithinBudget(ctx, tx, "system:referral_rewards", reward, cfg.MonthlyBudget, s.now()); err != nil {
		return err
	} else if !ok {
		reward = 0
	}
	var referrerWallet int64
	err = tx.QueryRow(ctx, `
		update referrals x set rewarded_at = $2, reward = $3
		from users r
		where x.referee_user_id = $1 and x.rewarded_at is null and r.id = x.referrer_user_id
		returning r.wallet_account_id`, refereeID, s.now(), reward).Scan(&referrerWallet)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // not invited, or already paid
	}
	if err != nil {
		return err
	}
	if reward <= 0 {
		return nil
	}
	if _, err := ledger.Post(ctx, tx, ledger.Journal{
		IdempotencyKey: fmt.Sprintf("referral:%d", refereeID),
		Kind:           "referral_reward",
		Description:    "Referral reward",
		Lines:          []ledger.Line{ledger.Debit(s.account, reward), ledger.Credit(referrerWallet, reward)},
	}); err != nil {
		return err
	}
	return notify.Add(ctx, tx, referrerWallet, "money_in", notify.Naira(reward)+" referral reward",
		"A friend you invited just verified their account. Thanks for spreading the word!", "")
}

// paused says whether bonuses are off: switched off, or this month's
// budget can't cover one more.
func (s *Service) paused(ctx context.Context, cfg Config) (bool, error) {
	if !cfg.Enabled || cfg.Reward <= 0 {
		return true, nil
	}
	ok, err := settings.WithinBudget(ctx, s.db, "system:referral_rewards", cfg.Reward, cfg.MonthlyBudget, s.now())
	return !ok, err
}
