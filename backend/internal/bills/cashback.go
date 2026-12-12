package bills

import (
	"context"
	"errors"
	"fmt"

	"avora/backend/internal/ledger"
	"avora/backend/internal/settings"
)

// CashbackConfig is the "cashback" setting. Rates must stay inside the
// commission the bill aggregator pays Avora, or every payment loses money.
type CashbackConfig struct {
	// Enabled false stops new cashback; payments already promised it still
	// get it when the biller confirms, budget allowing.
	Enabled bool `json:"enabled"`
	// MaxPerPayment caps the cashback on one payment, in kobo.
	MaxPerPayment int64 `json:"max_per_payment"`
	// Rates replaces a biller's rate, in basis points (100 = 1%), by biller id.
	Rates map[string]int64 `json:"rates"`
	// MonthlyBudget caps cashback paid from system:cashback in a calendar
	// month (Lagos), in kobo; 0 means no cap. Past it, payments earn none
	// and the app shows 0%.
	MonthlyBudget int64 `json:"monthly_budget"`
}

// MaxCashbackBps is the highest rate the setting accepts, 10%: networks
// pay aggregators at most about that.
const MaxCashbackBps = 1_000

// DefaultCashback is what applies until ops set the "cashback" setting:
// each biller's catalog rate, at most ₦500 a payment, no monthly cap.
func DefaultCashback() CashbackConfig {
	return CashbackConfig{Enabled: true, MaxPerPayment: MaxCashback, Rates: map[string]int64{}}
}

func (c *CashbackConfig) Validate() error {
	if c.MaxPerPayment < 0 || c.MaxPerPayment > 10_000_00 {
		return errors.New("max_per_payment must be ₦0 to ₦10,000")
	}
	if c.MonthlyBudget < 0 {
		return errors.New("monthly_budget can't be negative")
	}
	for id, bps := range c.Rates {
		if bps < 0 || bps > MaxCashbackBps {
			return fmt.Errorf("rate for %s must be 0 to %d basis points", id, MaxCashbackBps)
		}
	}
	return nil
}

func init() {
	settings.Register("cashback", "Cashback rates by biller, the cap per payment and the monthly cashback budget.",
		func() any { c := DefaultCashback(); return &c })
}

// CashbackConfig is the cashback setting in effect now. Rates for billers
// this server doesn't offer are ignored.
func (s *Service) CashbackConfig(ctx context.Context) (CashbackConfig, error) {
	c := DefaultCashback()
	err := settings.Load(ctx, s.db, "cashback", &c)
	return c, err
}

// rate is b's cashback rate under c, 0 when cashback is off or the month's
// budget is spent.
func (c CashbackConfig) rate(b Biller) int64 {
	if !c.Enabled {
		return 0
	}
	if r, ok := c.Rates[b.ID]; ok {
		return r
	}
	return b.CashbackBps
}

func (c CashbackConfig) cashback(b Biller, amount int64) int64 {
	return min(amount*c.rate(b)/10_000, c.MaxPerPayment)
}

// cashbackFor is what a payment of amount to b earns now.
func (s *Service) cashbackFor(ctx context.Context, b Biller, amount int64) (int64, error) {
	c, err := s.CashbackConfig(ctx)
	if err != nil {
		return 0, err
	}
	cb := c.cashback(b, amount)
	if cb == 0 {
		return 0, nil
	}
	ok, err := settings.WithinBudget(ctx, s.db, "system:cashback", cb, c.MonthlyBudget, s.now())
	if err != nil || !ok {
		return 0, err
	}
	return cb, nil
}

// withinCashbackBudget is checked again when the biller confirms, since
// the budget may have run out while the payment was pending.
func (s *Service) withinCashbackBudget(ctx context.Context, db ledger.DB, amount int64) (bool, error) {
	c, err := s.CashbackConfig(ctx)
	if err != nil {
		return false, err
	}
	return settings.WithinBudget(ctx, db, "system:cashback", amount, c.MonthlyBudget, s.now())
}

// BillersNow is the biller list with the cashback rates in effect now.
func (s *Service) BillersNow(ctx context.Context) ([]Biller, error) {
	c, err := s.CashbackConfig(ctx)
	if err != nil {
		return nil, err
	}
	spent := false
	if c.Enabled && c.MonthlyBudget > 0 {
		ok, err := settings.WithinBudget(ctx, s.db, "system:cashback", 1, c.MonthlyBudget, s.now())
		if err != nil {
			return nil, err
		}
		spent = !ok
	}
	out := make([]Biller, len(s.order))
	for i, b := range s.order {
		b.CashbackBps = c.rate(b)
		if spent {
			b.CashbackBps = 0
		}
		out[i] = b
	}
	return out, nil
}
