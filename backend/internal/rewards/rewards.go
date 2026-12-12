// Package rewards gives customers reasons to come back, paid in real money
// rather than points: a daily check-in streak, vouchers that take money off
// bills, and one-off bonuses for trying Avora's features. Everything is
// paid from system:rewards, the marketing budget. The amounts are
// defaults until marketing sets them: ops change them, and the monthly
// budget, with the "rewards" setting (PUT /v1/ops/settings/rewards).
package rewards

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
	"avora/backend/internal/settings"
)

var (
	ErrCheckedIn   = errors.New("rewards: already checked in today")
	ErrNotDone     = errors.New("rewards: task not done yet")
	ErrClaimed     = errors.New("rewards: already claimed")
	ErrUnknownTask = errors.New("rewards: unknown task")
	ErrPaused      = errors.New("rewards: paused")
)

// Lagos is where days start and end.
var Lagos = time.FixedZone("WAT", 60*60)

// Prize is what a check-in day or a task pays: cash into the wallet, or a
// voucher.
type Prize struct {
	Cash     int64  `json:"cash"`
	Voucher  int64  `json:"voucher"`   // amount off
	Category string `json:"category"`  // the voucher's bill category; "" for any bill
	MinSpend int64  `json:"min_spend"` // for the voucher
}

// Config is the "rewards" setting.
type Config struct {
	// Enabled false pauses check-in prizes and task bonuses; vouchers
	// already given can still be used.
	Enabled bool `json:"enabled"`
	// CheckinPrizes are days 1 to 7 of the streak; it starts again after day 7.
	CheckinPrizes [7]Prize `json:"checkin_prizes"`
	// VoucherDays is how long a voucher lasts.
	VoucherDays int `json:"voucher_days"`
	// TaskPrizes replaces the prize of a task, by task id.
	TaskPrizes map[string]Prize `json:"task_prizes"`
	// MonthlyBudget caps the cash paid from system:rewards in a calendar
	// month (Lagos), in kobo; 0 means no cap. Once it's reached, cash
	// prizes stop until the next month and customers are told why.
	MonthlyBudget int64 `json:"monthly_budget"`
}

// DefaultConfig is what applies until ops set the "rewards" setting.
func DefaultConfig() Config {
	prizes := map[string]Prize{}
	for _, t := range tasks {
		prizes[t.ID] = t.Prize
	}
	return Config{
		Enabled: true,
		CheckinPrizes: [7]Prize{
			{Cash: 10_00}, {Cash: 10_00}, {Cash: 20_00}, {Cash: 10_00}, {Cash: 20_00}, {Cash: 30_00},
			{Voucher: 200_00, Category: "data", MinSpend: 1_000_00},
		},
		VoucherDays:   14,
		TaskPrizes:    prizes,
		MonthlyBudget: 0,
	}
}

// MaxPrize stops a typo from paying out a fortune: no single prize may be
// more than ₦10,000 cash or a ₦10,000 voucher.
const MaxPrize = 10_000_00

func (p Prize) validate(what string) error {
	switch {
	case p.Cash < 0 || p.Voucher < 0 || p.MinSpend < 0:
		return fmt.Errorf("%s: amounts can't be negative", what)
	case p.Cash > MaxPrize || p.Voucher > MaxPrize:
		return fmt.Errorf("%s: a prize can be at most %s", what, notify.Naira(MaxPrize))
	case p.Voucher > 0 && p.MinSpend > 0 && p.MinSpend < p.Voucher:
		return fmt.Errorf("%s: a voucher's minimum spend must be at least its value", what)
	case p.Voucher == 0 && (p.Category != "" || p.MinSpend != 0):
		return fmt.Errorf("%s: category and min_spend are only for vouchers", what)
	}
	return nil
}

func (c *Config) Validate() error {
	for i, p := range c.CheckinPrizes {
		if err := p.validate(fmt.Sprintf("check-in day %d", i+1)); err != nil {
			return err
		}
	}
	if c.VoucherDays < 1 || c.VoucherDays > 90 {
		return errors.New("voucher_days must be 1 to 90")
	}
	if c.MonthlyBudget < 0 {
		return errors.New("monthly_budget can't be negative")
	}
	for id, p := range c.TaskPrizes {
		if taskByID(id) == nil {
			return fmt.Errorf("unknown task %q", id)
		}
		if err := p.validate("task " + id); err != nil {
			return err
		}
	}
	return nil
}

func init() {
	settings.Register("rewards", "Daily check-in prizes, task bonuses, voucher life and the monthly rewards budget.",
		func() any { c := DefaultConfig(); return &c })
}

func taskByID(id string) *Task {
	for i := range tasks {
		if tasks[i].ID == id {
			return &tasks[i]
		}
	}
	return nil
}

// Config is the rewards setting in effect now.
func (s *Service) Config(ctx context.Context) (Config, error) {
	c := DefaultConfig()
	err := settings.Load(ctx, s.db, "rewards", &c)
	return c, err
}

func (c Config) prize(t Task) Prize {
	if p, ok := c.TaskPrizes[t.ID]; ok {
		return p
	}
	return t.Prize
}

// Task is a one-off bonus for trying something.
type Task struct {
	ID      string `json:"id"`
	Title   string `json:"title"`
	Prize   Prize  `json:"prize"`
	Done    bool   `json:"done"`
	Claimed bool   `json:"claimed"`
	done    string // SQL: true once the customer has done it; $1 is the wallet
}

var tasks = []Task{
	{ID: "welcome", Title: "Welcome to Avora", Prize: Prize{Voucher: 100_00, Category: "data", MinSpend: 500_00},
		done: `select $1::bigint is not null`},
	{ID: "tag", Title: "Claim your @tag", Prize: Prize{Cash: 50_00},
		done: `select exists (select 1 from users where wallet_account_id = $1 and tag is not null)`},
	{ID: "first_bill", Title: "Pay your first bill", Prize: Prize{Voucher: 100_00, MinSpend: 1_000_00},
		done: `select exists (select 1 from bill_payments where wallet_account_id = $1 and status = 'success')`},
	{ID: "spend_save", Title: "Turn on save as you spend", Prize: Prize{Cash: 50_00},
		done: `select exists (select 1 from savings_roundups where wallet_account_id = $1)`},
	{ID: "verify", Title: "Verify your BVN or NIN", Prize: Prize{Voucher: 100_00, Category: "airtime", MinSpend: 500_00},
		done: `select exists (select 1 from users where wallet_account_id = $1 and kyc_tier >= 2)`},
	{ID: "circle", Title: "Pay into a savings circle", Prize: Prize{Cash: 200_00},
		done: `select exists (select 1 from circle_members m join circle_contributions x
			on x.circle_id = m.circle_id and x.user_id = m.user_id where m.wallet_account_id = $1)`},
}

type Voucher struct {
	ID        string    `json:"id"`
	Category  string    `json:"category"` // "" for any bill but betting
	Amount    int64     `json:"amount"`
	MinSpend  int64     `json:"min_spend"`
	Source    string    `json:"source"`
	ExpiresAt time.Time `json:"expires_at"`
}

type Summary struct {
	Streak         int       `json:"streak"`           // days in a row, 0 to 7
	CheckedInToday bool      `json:"checked_in_today"` //
	CheckinPrizes  [7]Prize  `json:"checkin_prizes"`   //
	Paused         bool      `json:"paused"`           // prizes are off for now, or this month's budget is spent
	Vouchers       []Voucher `json:"vouchers"`         // usable now, soonest to expire first
	Tasks          []Task    `json:"tasks"`            //
	CashbackMonth  int64     `json:"cashback_month"`   //
	RewardsMonth   int64     `json:"rewards_month"`    // check-in and task cash, plus vouchers used
}

type Service struct {
	db  *pgxpool.Pool
	Now func() time.Time
}

func NewService(db *pgxpool.Pool) *Service { return &Service{db: db, Now: time.Now} }

func (s *Service) today() time.Time {
	n := s.Now().In(Lagos)
	return time.Date(n.Year(), n.Month(), n.Day(), 0, 0, 0, 0, Lagos)
}

// streak is the streak as of today: the last check-in's, if it was today
// or yesterday, else 0.
func (s *Service) streak(ctx context.Context, db ledger.DB, wallet int64) (int, bool, error) {
	var day time.Time
	var streak int
	err := db.QueryRow(ctx, `select day, streak from reward_checkins where wallet_account_id = $1
		order by day desc limit 1`, wallet).Scan(&day, &streak)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, err
	}
	today := s.today()
	last := time.Date(day.Year(), day.Month(), day.Day(), 0, 0, 0, 0, Lagos)
	switch {
	case last.Equal(today):
		return streak, true, nil
	case last.Equal(today.AddDate(0, 0, -1)) && streak < 7:
		return streak, false, nil
	}
	return 0, false, nil
}

// Summary is everything the Rewards tab shows.
func (s *Service) Summary(ctx context.Context, wallet int64) (Summary, error) {
	cfg, err := s.Config(ctx)
	if err != nil {
		return Summary{}, err
	}
	out := Summary{CheckinPrizes: cfg.CheckinPrizes}
	if out.Paused, err = s.paused(ctx, cfg, 0); err != nil {
		return Summary{}, err
	}
	if out.Streak, out.CheckedInToday, err = s.streak(ctx, s.db, wallet); err != nil {
		return Summary{}, err
	}
	if out.Vouchers, err = s.Vouchers(ctx, wallet); err != nil {
		return Summary{}, err
	}
	for _, t := range tasks {
		t.Prize = cfg.prize(t)
		if err := s.db.QueryRow(ctx, t.done, wallet).Scan(&t.Done); err != nil {
			return Summary{}, err
		}
		if err := s.db.QueryRow(ctx, `select exists (select 1 from reward_tasks where wallet_account_id = $1 and task = $2)`,
			wallet, t.ID).Scan(&t.Claimed); err != nil {
			return Summary{}, err
		}
		out.Tasks = append(out.Tasks, t)
	}
	month := time.Date(s.today().Year(), s.today().Month(), 1, 0, 0, 0, 0, Lagos)
	err = s.db.QueryRow(ctx, `
		select coalesce(sum(-e.amount) filter (where j.kind = 'cashback'), 0),
			coalesce(sum(-e.amount) filter (where j.kind = 'reward'), 0)
		from entries e join journals j on j.id = e.journal_id
		where e.account_id = $1 and e.created_at >= $2 and j.kind in ('cashback', 'reward')`, wallet, month).
		Scan(&out.CashbackMonth, &out.RewardsMonth)
	if err != nil {
		return Summary{}, err
	}
	var used int64
	if err := s.db.QueryRow(ctx, `select coalesce(sum(voucher_amount), 0) from bill_payments
		where wallet_account_id = $1 and status = 'success' and created_at >= $2`, wallet, month).Scan(&used); err != nil {
		return Summary{}, err
	}
	out.RewardsMonth += used
	return out, nil
}

// Vouchers lists the wallet's usable vouchers, soonest to expire first.
func (s *Service) Vouchers(ctx context.Context, wallet int64) ([]Voucher, error) {
	rows, err := s.db.Query(ctx, `select id::text, coalesce(category, ''), amount, min_spend, source, expires_at
		from vouchers where wallet_account_id = $1 and used_at is null and expires_at > $2
		order by expires_at, amount desc`, wallet, s.Now())
	if err != nil {
		return nil, err
	}
	out, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (Voucher, error) {
		var v Voucher
		err := r.Scan(&v.ID, &v.Category, &v.Amount, &v.MinSpend, &v.Source, &v.ExpiresAt)
		return v, err
	})
	if out == nil {
		out = []Voucher{}
	}
	return out, err
}

// CheckIn records today's visit, continues or restarts the streak, and pays
// the day's prize.
func (s *Service) CheckIn(ctx context.Context, wallet int64) (Summary, Prize, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	defer tx.Rollback(ctx)
	cfg, err := s.Config(ctx)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	// One check-in at a time per wallet.
	if _, err := tx.Exec(ctx, `select pg_advisory_xact_lock(hashtext('checkin'), $1::int)`, wallet); err != nil {
		return Summary{}, Prize{}, err
	}
	streak, today, err := s.streak(ctx, tx, wallet)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	if today {
		return Summary{}, Prize{}, ErrCheckedIn
	}
	streak++
	prize := cfg.CheckinPrizes[streak-1]
	if paused, err := s.paused(ctx, cfg, prize.Cash); err != nil {
		return Summary{}, Prize{}, err
	} else if paused {
		return Summary{}, Prize{}, ErrPaused
	}
	day := s.today()
	if _, err := tx.Exec(ctx, `insert into reward_checkins (wallet_account_id, day, streak) values ($1, $2, $3)`,
		wallet, day.Format("2006-01-02"), streak); err != nil {
		return Summary{}, Prize{}, err
	}
	key := fmt.Sprintf("checkin:%d:%s", wallet, day.Format("2006-01-02"))
	if err := s.pay(ctx, tx, wallet, key, "checkin", fmt.Sprintf("Daily check-in, day %d", streak), prize, cfg); err != nil {
		return Summary{}, Prize{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Summary{}, Prize{}, err
	}
	sum, err := s.Summary(ctx, wallet)
	return sum, prize, err
}

// Claim pays a task's bonus once it's done, once.
func (s *Service) Claim(ctx context.Context, wallet int64, id string) (Summary, Prize, error) {
	t := taskByID(id)
	if t == nil {
		return Summary{}, Prize{}, ErrUnknownTask
	}
	cfg, err := s.Config(ctx)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	prize := cfg.prize(*t)
	var done bool
	if err := s.db.QueryRow(ctx, t.done, wallet).Scan(&done); err != nil {
		return Summary{}, Prize{}, err
	}
	if !done {
		return Summary{}, Prize{}, ErrNotDone
	}
	if paused, err := s.paused(ctx, cfg, prize.Cash); err != nil {
		return Summary{}, Prize{}, err
	} else if paused {
		return Summary{}, Prize{}, ErrPaused
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	defer tx.Rollback(ctx)
	tag, err := tx.Exec(ctx, `insert into reward_tasks (wallet_account_id, task) values ($1, $2) on conflict do nothing`,
		wallet, id)
	if err != nil {
		return Summary{}, Prize{}, err
	}
	if tag.RowsAffected() == 0 {
		return Summary{}, Prize{}, ErrClaimed
	}
	if err := s.pay(ctx, tx, wallet, fmt.Sprintf("task:%d:%s", wallet, id), "task:"+id, t.Title, prize, cfg); err != nil {
		return Summary{}, Prize{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Summary{}, Prize{}, err
	}
	sum, err := s.Summary(ctx, wallet)
	return sum, prize, err
}

// paused says whether prizes are off: switched off, or paying cash more
// would take the month past the budget.
func (s *Service) paused(ctx context.Context, cfg Config, cash int64) (bool, error) {
	if !cfg.Enabled {
		return true, nil
	}
	ok, err := settings.WithinBudget(ctx, s.db, "system:rewards", max(cash, 1), cfg.MonthlyBudget, s.Now())
	return !ok, err
}

func (s *Service) pay(ctx context.Context, tx pgx.Tx, wallet int64, key, source, what string, p Prize, cfg Config) error {
	if p.Cash > 0 {
		var budget int64
		if err := tx.QueryRow(ctx, `select id from accounts where code = 'system:rewards'`).Scan(&budget); err != nil {
			return err
		}
		if _, err := ledger.Post(ctx, tx, ledger.Journal{
			IdempotencyKey: key,
			Kind:           "reward",
			Description:    "Reward: " + what,
			Lines:          []ledger.Line{ledger.Debit(budget, p.Cash), ledger.Credit(wallet, p.Cash)},
		}); err != nil {
			return err
		}
	}
	if p.Voucher > 0 {
		var category *string
		if p.Category != "" {
			category = &p.Category
		}
		if _, err := tx.Exec(ctx, `insert into vouchers (wallet_account_id, category, amount, min_spend, source, expires_at)
			values ($1, $2, $3, $4, $5, $6)`, wallet, category, p.Voucher, p.MinSpend, source,
			s.Now().AddDate(0, 0, cfg.VoucherDays)); err != nil {
			return err
		}
		return notify.Add(ctx, tx, wallet, "reward", fmt.Sprintf("You got a %s voucher", notify.Naira(p.Voucher)),
			fmt.Sprintf("%s. Use it on %s within %d days.", what, voucherFor(p), cfg.VoucherDays), "")
	}
	return nil
}

func voucherFor(p Prize) string {
	what := "any bill"
	if p.Category != "" {
		what = p.Category
	}
	if p.MinSpend > 0 {
		what += " of " + notify.Naira(p.MinSpend) + " or more"
	}
	return what
}
