package savings

import (
	"context"
	"errors"
	"fmt"
	"slices"

	"github.com/jackc/pgx/v5"

	"avora/backend/internal/ledger"
)

// RoundUpSteps are the amounts a payment can be rounded up to: ₦10, ₦100
// or ₦1,000.
var RoundUpSteps = []int64{10_00, 100_00, 1_000_00}

// MaxSpendSavePercent is the most of each payment spend & save can put
// away.
const MaxSpendSavePercent = 10

// RoundUpSetting saves the change from each payment (Step), a percentage
// of it (Percent), or both, into a goal pot.
type RoundUpSetting struct {
	PotID   string `json:"pot_id"`  // "" when off
	Step    int64  `json:"step"`    // 0 when not rounding up
	Percent int    `json:"percent"` // 0 to 10; 0 when not saving a percentage
}

func (s *Service) RoundUpSetting(ctx context.Context, walletID int64) (RoundUpSetting, error) {
	var r RoundUpSetting
	err := s.db.QueryRow(ctx, `select pot_id::text, coalesce(step, 0), percent from savings_roundups
		where wallet_account_id = $1`, walletID).Scan(&r.PotID, &r.Step, &r.Percent)
	if errors.Is(err, pgx.ErrNoRows) {
		return RoundUpSetting{Step: 100_00}, nil
	}
	return r, err
}

// SetRoundUp turns round-ups and spend & save on into a goal pot, or both
// off when potID is "". A step of 0 saves only the percentage.
func (s *Service) SetRoundUp(ctx context.Context, walletID int64, potID string, step int64, percent int) (RoundUpSetting, error) {
	if potID == "" {
		_, err := s.db.Exec(ctx, `delete from savings_roundups where wallet_account_id = $1`, walletID)
		return RoundUpSetting{Step: 100_00}, err
	}
	if step != 0 && !slices.Contains(RoundUpSteps, step) {
		return RoundUpSetting{}, fmt.Errorf("%w: round up to ₦10, ₦100 or ₦1,000", ErrInvalid)
	}
	if percent < 0 || percent > MaxSpendSavePercent {
		return RoundUpSetting{}, fmt.Errorf("%w: save 1%% to %d%% of each payment", ErrInvalid, MaxSpendSavePercent)
	}
	if step == 0 && percent == 0 {
		return RoundUpSetting{}, fmt.Errorf("%w: choose a round-up, a percentage, or both", ErrInvalid)
	}
	p, err := s.Get(ctx, walletID, potID)
	if err != nil {
		return RoundUpSetting{}, err
	}
	if p.Status != "open" || p.Kind != Goal {
		return RoundUpSetting{}, fmt.Errorf("%w: round-ups go into an open goal pot", ErrInvalid)
	}
	_, err = s.db.Exec(ctx, `
		insert into savings_roundups (wallet_account_id, pot_id, step, percent) values ($1, $2, nullif($3, 0), $4)
		on conflict (wallet_account_id) do update set pot_id = $2, step = nullif($3, 0), percent = $4`,
		walletID, potID, step, percent)
	return RoundUpSetting{PotID: potID, Step: step, Percent: percent}, err
}

// SaveFor is what a payment of amount puts away under r: the change up to
// the next step, plus the percentage, in whole kobo.
func SaveFor(r RoundUpSetting, amount int64) int64 {
	if r.PotID == "" || amount <= 0 {
		return 0
	}
	var extra int64
	if r.Step > 0 && amount%r.Step != 0 {
		extra += r.Step - amount%r.Step
	}
	extra += amount * int64(r.Percent) / 100
	return extra
}

// RoundUp saves the change from a payment of amount, identified by ref,
// and any spend & save percentage, into the round-up pot. It saves nothing
// when both are off, there's nothing to save, the pot has closed or the
// wallet is short.
func (s *Service) RoundUp(ctx context.Context, walletID int64, ref string, amount int64) (int64, error) {
	r, err := s.RoundUpSetting(ctx, walletID)
	if err != nil {
		return 0, err
	}
	extra := SaveFor(r, amount)
	if extra <= 0 {
		return 0, nil
	}
	p, err := s.Get(ctx, walletID, r.PotID)
	if err != nil {
		return 0, err
	}
	if p.Status != "open" {
		return 0, nil
	}
	err = s.post(ctx, ledger.Journal{
		IdempotencyKey: "roundup:" + ref,
		Kind:           "savings_deposit",
		Description:    roundUpLabel(r) + p.Name,
		Ref:            p.ID,
		Lines:          []ledger.Line{ledger.Debit(walletID, extra), ledger.Credit(p.AccountID, extra)},
	})
	if errors.Is(err, ledger.ErrInsufficientFunds) {
		return 0, nil
	}
	return extra, err
}

func roundUpLabel(r RoundUpSetting) string {
	switch {
	case r.Step == 0:
		return "Spend & save to "
	case r.Percent > 0:
		return "Round-up and spend & save to "
	}
	return "Round-up to "
}
