package savings

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"avora/backend/internal/ledger"
)

// Lagos is where savings days start and end.
var Lagos = time.FixedZone("WAT", 60*60)

// MinAutoSave is the smallest nightly sweep: less than this stays in the
// wallet.
const MinAutoSave = 100_00

// DailyRun is one day's profit share on goal pots.
type DailyRun struct {
	Day     string `json:"day"`
	RateBps int    `json:"rate_bps"`
	Pots    int    `json:"pots"`
	Total   int64  `json:"total"`
}

// DistributeDaily shares one day's profit on open goal pots: balance ×
// yearly rate ÷ 365, in whole kobo. Each day is shared once. With daily
// sharing on, the monthly run pays locked plans only.
//
// TODO: the partner bank must approve daily sharing and the rate; until it
// declares one, the expected goal rate is used.
func (s *Service) DistributeDaily(ctx context.Context, day time.Time, bps int) (DailyRun, error) {
	if bps < 0 || bps > 5000 {
		return DailyRun{}, fmt.Errorf("%w: the rate is 0 to 5000 basis points", ErrInvalid)
	}
	d := day.In(Lagos).Format("2006-01-02")
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return DailyRun{}, err
	}
	defer tx.Rollback(ctx)
	tag, err := tx.Exec(ctx, `insert into savings_daily_runs (day, rate_bps, pots, total) values ($1, $2, 0, 0)
		on conflict (day) do nothing`, d, bps)
	if err != nil {
		return DailyRun{}, err
	}
	if tag.RowsAffected() == 0 {
		return DailyRun{}, ErrDeclared
	}
	rows, err := tx.Query(ctx, `select `+columns+` from savings_pots p join accounts a on a.id = p.account_id
		where p.status = 'open' and p.kind = 'goal' and a.balance > 0 order by p.id for update of p`)
	if err != nil {
		return DailyRun{}, err
	}
	pots, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (Pot, error) { return s.scan(r) })
	if err != nil {
		return DailyRun{}, err
	}
	run := DailyRun{Day: d, RateBps: bps}
	for _, p := range pots {
		share := p.Balance * int64(bps) / 10_000 / 365
		if share <= 0 {
			continue
		}
		if _, err := ledger.Post(ctx, tx, ledger.Journal{
			IdempotencyKey: "daily:" + d + ":" + p.ID,
			Kind:           "savings_profit",
			Description:    fmt.Sprintf("Daily profit for %s (%s)", p.Name, d),
			Ref:            p.ID,
			Lines:          []ledger.Line{ledger.Debit(s.profit, share), ledger.Credit(p.AccountID, share)},
		}); err != nil {
			return DailyRun{}, err
		}
		if _, err := tx.Exec(ctx, `update savings_pots set profit_earned = profit_earned + $2 where id = $1`, p.ID, share); err != nil {
			return DailyRun{}, err
		}
		run.Pots++
		run.Total += share
	}
	if _, err := tx.Exec(ctx, `update savings_daily_runs set pots = $2, total = $3 where day = $1`, d, run.Pots, run.Total); err != nil {
		return DailyRun{}, err
	}
	return run, tx.Commit(ctx)
}

// AutoSave sweeps the wallet's money above Keep into a goal pot each night.
type AutoSave struct {
	PotID string `json:"pot_id"` // "" when off
	Keep  int64  `json:"keep"`
}

func (s *Service) AutoSaveSetting(ctx context.Context, wallet int64) (AutoSave, error) {
	var a AutoSave
	err := s.db.QueryRow(ctx, `select pot_id::text, keep from savings_autosave where wallet_account_id = $1`, wallet).
		Scan(&a.PotID, &a.Keep)
	if errors.Is(err, pgx.ErrNoRows) {
		return AutoSave{}, nil
	}
	return a, err
}

// SetAutoSave turns the nightly sweep on into a goal pot, or off when potID
// is empty.
func (s *Service) SetAutoSave(ctx context.Context, wallet int64, potID string, keep int64) (AutoSave, error) {
	if potID == "" {
		_, err := s.db.Exec(ctx, `delete from savings_autosave where wallet_account_id = $1`, wallet)
		return AutoSave{}, err
	}
	if keep < 0 || keep > 100_000_000_00 {
		return AutoSave{}, fmt.Errorf("%w: the amount to keep must be ₦0 or more", ErrInvalid)
	}
	p, err := s.Get(ctx, wallet, potID)
	if err != nil {
		return AutoSave{}, err
	}
	if p.Status != "open" {
		return AutoSave{}, ErrClosed
	}
	if p.Kind != Goal {
		return AutoSave{}, fmt.Errorf("%w: auto-save goes into a goal pot, not a locked plan", ErrInvalid)
	}
	_, err = s.db.Exec(ctx, `insert into savings_autosave (wallet_account_id, pot_id, keep) values ($1, $2, $3)
		on conflict (wallet_account_id) do update set pot_id = excluded.pot_id, keep = excluded.keep, updated_at = now()`,
		wallet, potID, keep)
	return AutoSave{PotID: potID, Keep: keep}, err
}

// Swept is one wallet's nightly auto-save.
type Swept struct {
	WalletID int64
	Pot      Pot
	Amount   int64
}

// RunAutoSave sweeps each wallet's money above its Keep into its pot, once
// per Lagos day. A sweep that fails (a closed pot, say) is skipped and
// tried again the next day.
func (s *Service) RunAutoSave(ctx context.Context, day time.Time) ([]Swept, error) {
	d := day.In(Lagos).Format("2006-01-02")
	rows, err := s.db.Query(ctx, `select s.wallet_account_id, s.pot_id::text, a.balance - s.keep
		from savings_autosave s join accounts a on a.id = s.wallet_account_id
		join savings_pots p on p.id = s.pot_id
		where p.status = 'open' and a.balance - s.keep >= $1 and s.last_day is distinct from $2::date`, MinAutoSave, d)
	if err != nil {
		return nil, err
	}
	type due struct {
		wallet int64
		pot    string
		amount int64
	}
	var dues []due
	for rows.Next() {
		var x due
		if err := rows.Scan(&x.wallet, &x.pot, &x.amount); err != nil {
			rows.Close()
			return nil, err
		}
		dues = append(dues, x)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	var out []Swept
	var firstErr error
	for _, x := range dues {
		// Claim tonight's sweep first, so a second run the same day moves nothing.
		tag, err := s.db.Exec(ctx, `update savings_autosave set last_day = $2 where wallet_account_id = $1
			and last_day is distinct from $2::date`, x.wallet, d)
		if err != nil || tag.RowsAffected() == 0 {
			if err != nil && firstErr == nil {
				firstErr = err
			}
			continue
		}
		p, err := s.Deposit(ctx, x.wallet, x.pot, "autosave:"+d, x.amount)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		out = append(out, Swept{WalletID: x.wallet, Pot: p, Amount: x.amount})
	}
	return out, firstErr
}
