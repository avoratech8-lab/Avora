// Package bills pays for airtime, data, electricity, TV, internet and exam
// PINs from a wallet.
//
// The amount moves from the wallet into in-flight before the provider is
// asked. On success it settles out of the pooled settlement account; on a
// decline it goes back to the wallet in full. If the provider gives no
// answer the payment stays pending, with the money held, for ops to check.
package bills

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
	"avora/backend/internal/wallets"
)

var (
	ErrInvalid             = errors.New("bills: invalid request")
	ErrNotFound            = errors.New("bills: not found")
	ErrIdempotencyConflict = errors.New("bills: idempotency key reused with different details")
	ErrVoucher             = errors.New("bills: voucher can't be used")
)

type Status string

const (
	Pending  Status = "pending"
	Success  Status = "success"
	Refunded Status = "refunded"
)

type Payment struct {
	ID              string    `json:"id"`
	IdempotencyKey  string    `json:"-"`
	WalletAccountID int64     `json:"wallet_id"`
	BillerID        string    `json:"biller_id"`
	BillerName      string    `json:"biller_name"`
	Category        Category  `json:"category"`
	PlanCode        string    `json:"plan_code"`
	PlanName        string    `json:"plan_name"`
	Customer        string    `json:"customer"`
	CustomerName    string    `json:"customer_name"`
	Amount          int64     `json:"amount"`
	Status          Status    `json:"status"`
	Cashback        int64     `json:"cashback"`        // earned on success; 0 if refunded
	VoucherAmount   int64     `json:"voucher_amount"`  // taken off by a voucher; the wallet paid Amount less this
	Token           string    `json:"token,omitempty"` // electricity token or exam PIN
	Reference       string    `json:"reference,omitempty"`
	FailureReason   string    `json:"failure_reason,omitempty"`
	CreatedAt       time.Time `json:"created_at"`
	UpdatedAt       time.Time `json:"updated_at"`
}

type Service struct {
	db       *pgxpool.Pool
	provider Provider
	sys      wallets.System
	billers  map[string]Biller
	order    []Biller
	now      func() time.Time
}

func NewService(db *pgxpool.Pool, p Provider, sys wallets.System) *Service {
	s := &Service{db: db, provider: p, sys: sys, billers: map[string]Biller{}, now: time.Now}
	for _, b := range p.Catalog() {
		s.billers[b.ID] = b
		s.order = append(s.order, b)
	}
	return s
}

func (s *Service) Billers() []Biller { return s.order }

// Disable hides a category, so it can't be listed, checked or paid.
func (s *Service) Disable(c Category) {
	order := s.order[:0:0]
	for _, b := range s.order {
		if b.Category == c {
			delete(s.billers, b.ID)
		} else {
			order = append(order, b)
		}
	}
	s.order = order
}

var (
	phoneRe    = regexp.MustCompile(`^0[789][01]\d{8}$`)
	customerRe = regexp.MustCompile(`^\d{10,13}$`)
	userIDRe   = regexp.MustCompile(`^[A-Za-z0-9]{4,20}$`)
)

func (s *Service) biller(id string) (Biller, error) {
	b, ok := s.billers[id]
	if !ok {
		return Biller{}, fmt.Errorf("%w: unknown biller", ErrInvalid)
	}
	return b, nil
}

func checkCustomer(b Biller, customer string) error {
	if b.byPhone() {
		if !phoneRe.MatchString(customer) {
			return fmt.Errorf("%w: phone number must be 11 digits, like 08031234567", ErrInvalid)
		}
		return nil
	}
	if b.textID() {
		if !userIDRe.MatchString(customer) {
			return fmt.Errorf("%w: %s must be 4 to 20 letters or numbers", ErrInvalid, strings.ToLower(b.CustomerLabel))
		}
		return nil
	}
	if !customerRe.MatchString(customer) {
		return fmt.Errorf("%w: %s must be 10 to 13 digits", ErrInvalid, b.CustomerLabel)
	}
	return nil
}

// Validate returns the name on a meter or smartcard ("" for phones).
func (s *Service) Validate(ctx context.Context, billerID, customer string) (string, error) {
	b, err := s.biller(billerID)
	if err != nil {
		return "", err
	}
	if err := checkCustomer(b, customer); err != nil {
		return "", err
	}
	return s.provider.Validate(ctx, b, customer)
}

type PayRequest struct {
	IdempotencyKey  string
	WalletAccountID int64
	BillerID        string
	PlanCode        string
	Customer        string
	Amount          int64  // ignored for billers with plans
	VoucherID       string // optional: a voucher to take off the price
}

// Pay holds the money, asks the provider, and settles or refunds. Calling
// it again with the same idempotency key returns the same payment and moves
// no money.
func (s *Service) Pay(ctx context.Context, req PayRequest) (Payment, error) {
	if req.IdempotencyKey == "" {
		return Payment{}, fmt.Errorf("%w: idempotency key is required", ErrInvalid)
	}
	b, err := s.biller(req.BillerID)
	if err != nil {
		return Payment{}, err
	}
	var plan Plan
	if len(b.Plans) > 0 {
		p, ok := b.plan(req.PlanCode)
		if !ok {
			return Payment{}, fmt.Errorf("%w: choose a plan", ErrInvalid)
		}
		plan, req.Amount = p, p.Amount
	} else if req.Amount < b.MinAmount || req.Amount > b.MaxAmount {
		return Payment{}, fmt.Errorf("%w: amount must be between ₦%d and ₦%d", ErrInvalid, b.MinAmount/100, b.MaxAmount/100)
	}
	if err := checkCustomer(b, req.Customer); err != nil {
		return Payment{}, err
	}

	if p, err := s.byKey(ctx, s.db, req.IdempotencyKey); err == nil {
		return p, samePayment(p, req)
	} else if !errors.Is(err, ErrNotFound) {
		return Payment{}, err
	}

	name, err := s.provider.Validate(ctx, b, req.Customer)
	if err != nil {
		return Payment{}, err
	}

	p, created, err := s.hold(ctx, req, b, plan, name)
	if err != nil || !created {
		return p, err
	}

	res, err := s.provider.Pay(ctx, ProviderRequest{Reference: p.ID, Biller: b, PlanCode: plan.Code, Customer: req.Customer, Amount: p.Amount})
	if err != nil {
		// No answer: the money stays held and the payment pending for ops.
		return p, nil
	}
	switch res.Status {
	case ProviderSuccess:
		return s.finalize(ctx, p.ID, Success, res)
	case ProviderFailed:
		return s.finalize(ctx, p.ID, Refunded, res)
	default:
		return p, nil
	}
}

func samePayment(p Payment, req PayRequest) error {
	if p.WalletAccountID != req.WalletAccountID || p.BillerID != req.BillerID || p.Customer != req.Customer ||
		p.PlanCode != req.PlanCode || p.Amount != req.Amount {
		return ErrIdempotencyConflict
	}
	return nil
}

// Description is how a payment reads on the statement.
func Description(b Biller, plan, customer string) string {
	switch b.Category {
	case Airtime:
		return fmt.Sprintf("%s airtime · %s", b.Name, customer)
	case Data:
		return fmt.Sprintf("%s data %s · %s", b.Name, plan, customer)
	case Electricity:
		return fmt.Sprintf("%s · meter %s", b.Name, customer)
	case Education:
		return fmt.Sprintf("%s %s", b.Name, plan)
	case Betting, Transport:
		return fmt.Sprintf("%s top-up · %s", b.Name, customer)
	case Water, Government:
		return fmt.Sprintf("%s · %s", b.Name, customer)
	default:
		return fmt.Sprintf("%s %s · %s", b.Name, plan, customer)
	}
}

func (s *Service) hold(ctx context.Context, req PayRequest, b Biller, plan Plan, name string) (Payment, bool, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Payment{}, false, err
	}
	defer tx.Rollback(ctx)

	now := s.now()
	off, err := s.voucher(ctx, tx, req, b, now)
	if err != nil {
		return Payment{}, false, err
	}
	cashback, err := s.cashbackFor(ctx, b, req.Amount)
	if err != nil {
		return Payment{}, false, err
	}
	var id string
	err = tx.QueryRow(ctx, `
		insert into bill_payments (idempotency_key, wallet_account_id, biller_id, biller_name, category,
			plan_code, plan_name, customer, customer_name, amount, cashback, status, created_at, updated_at,
			voucher_id, voucher_amount)
		values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $12, 'pending', $11, $11, nullif($13, '')::uuid, $14)
		on conflict (idempotency_key) do nothing
		returning id`,
		req.IdempotencyKey, req.WalletAccountID, b.ID, b.Name, b.Category, plan.Code, plan.Name,
		req.Customer, name, req.Amount, now, cashback, req.VoucherID, off).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		// A concurrent request with the same key won the race.
		tx.Rollback(ctx)
		p, err := s.byKey(ctx, s.db, req.IdempotencyKey)
		if err != nil {
			return Payment{}, false, err
		}
		return p, false, samePayment(p, req)
	}
	if err != nil {
		return Payment{}, false, err
	}

	lines := []ledger.Line{ledger.Debit(req.WalletAccountID, req.Amount-off), ledger.Credit(s.sys.InFlight, req.Amount)}
	if off > 0 {
		rewards, err := rewardsAccount(ctx, tx)
		if err != nil {
			return Payment{}, false, err
		}
		lines = append(lines, ledger.Debit(rewards, off))
		if _, err := tx.Exec(ctx, `update vouchers set used_at = $2, used_ref = $3 where id = $1`,
			req.VoucherID, now, id); err != nil {
			return Payment{}, false, err
		}
	}
	if _, err := ledger.Post(ctx, tx, ledger.Journal{
		IdempotencyKey: "bill:" + id + ":hold",
		Kind:           "bill_payment",
		Description:    Description(b, plan.Name, req.Customer),
		Ref:            id,
		Lines:          lines,
	}); err != nil {
		return Payment{}, false, err
	}
	p, err := s.get(ctx, tx, id)
	if err != nil {
		return Payment{}, false, err
	}
	return p, true, tx.Commit(ctx)
}

// finalize posts the closing journal once and sets the final status.
func (s *Service) finalize(ctx context.Context, id string, to Status, res PayResult) (Payment, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Payment{}, err
	}
	defer tx.Rollback(ctx)

	p, err := scanOne(tx.QueryRow(ctx, `select `+columns+` from bill_payments where id = $1 for update`, id))
	if err != nil {
		return Payment{}, err
	}
	if p.Status != Pending {
		return p, nil
	}

	j := ledger.Journal{IdempotencyKey: "bill:" + id + ":" + string(to), Ref: id}
	b, _ := s.biller(p.BillerID)
	what := Description(b, p.PlanName, p.Customer)
	switch to {
	case Success:
		j.Kind, j.Description = "bill_settle", what
		j.Lines = []ledger.Line{ledger.Debit(s.sys.InFlight, p.Amount), ledger.Credit(s.sys.Settlement, p.Amount)}
	case Refunded:
		j.Kind, j.Description = "bill_refund", "Refund: "+what
		j.Lines = []ledger.Line{ledger.Debit(s.sys.InFlight, p.Amount), ledger.Credit(p.WalletAccountID, p.Amount-p.VoucherAmount)}
		if p.VoucherAmount > 0 {
			// The voucher's part goes back to the budget, and the voucher can be used again.
			rewards, err := rewardsAccount(ctx, tx)
			if err != nil {
				return Payment{}, err
			}
			j.Lines = append(j.Lines, ledger.Credit(rewards, p.VoucherAmount))
			if _, err := tx.Exec(ctx, `update vouchers set used_at = null, used_ref = null where used_ref = $1`, id); err != nil {
				return Payment{}, err
			}
		}
	default:
		return Payment{}, fmt.Errorf("bills: cannot finalize to %q", to)
	}
	if _, err := ledger.Post(ctx, tx, j); err != nil {
		return Payment{}, err
	}
	cashback := p.Cashback
	if to == Success && cashback > 0 {
		ok, err := s.withinCashbackBudget(ctx, tx, cashback)
		if err != nil {
			return Payment{}, err
		}
		if !ok {
			cashback = 0
		}
	}
	if to == Success && cashback > 0 {
		if err := s.payCashback(ctx, tx, p, what); err != nil {
			return Payment{}, err
		}
	} else {
		cashback = 0
	}
	_, err = tx.Exec(ctx, `
		update bill_payments set status = $2, token = $3, reference = $4, failure_reason = $5, updated_at = $6,
			cashback = $7
		where id = $1`, id, to, res.Token, res.Reference, res.Reason, s.now(), cashback)
	if err != nil {
		return Payment{}, err
	}
	if to == Refunded {
		if err := notify.Add(ctx, tx, p.WalletAccountID, "bill", "Payment refunded",
			fmt.Sprintf("%s didn't go through. %s is back in your wallet.", what, notify.Naira(p.Amount-p.VoucherAmount)), id); err != nil {
			return Payment{}, err
		}
	}
	p, err = s.get(ctx, tx, id)
	if err != nil {
		return Payment{}, err
	}
	return p, tx.Commit(ctx)
}

func rewardsAccount(ctx context.Context, tx pgx.Tx) (int64, error) {
	var id int64
	err := tx.QueryRow(ctx, `select id from accounts where code = 'system:rewards'`).Scan(&id)
	return id, err
}

// voucher checks and locks the voucher on a payment, and returns how much
// it takes off: its value, or the price less ₦1 if that's lower, so the
// customer always pays something.
func (s *Service) voucher(ctx context.Context, tx pgx.Tx, req PayRequest, b Biller, now time.Time) (int64, error) {
	if req.VoucherID == "" {
		return 0, nil
	}
	if !uuidRe.MatchString(req.VoucherID) {
		return 0, fmt.Errorf("%w: we couldn't find that voucher", ErrVoucher)
	}
	var category *string
	var amount, minSpend int64
	var expires time.Time
	var used *time.Time
	err := tx.QueryRow(ctx, `select category, amount, min_spend, expires_at, used_at from vouchers
		where id = $1 and wallet_account_id = $2 for update`, req.VoucherID, req.WalletAccountID).
		Scan(&category, &amount, &minSpend, &expires, &used)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return 0, fmt.Errorf("%w: we couldn't find that voucher", ErrVoucher)
	case err != nil:
		return 0, err
	case used != nil:
		return 0, fmt.Errorf("%w: that voucher has been used", ErrVoucher)
	case !now.Before(expires):
		return 0, fmt.Errorf("%w: that voucher has expired", ErrVoucher)
	case b.Category == Betting:
		return 0, fmt.Errorf("%w: vouchers can't be used on betting", ErrVoucher)
	case category != nil && *category != string(b.Category):
		return 0, fmt.Errorf("%w: that voucher is for %s", ErrVoucher, *category)
	case req.Amount < minSpend:
		return 0, fmt.Errorf("%w: that voucher needs a payment of at least %s", ErrVoucher, notify.Naira(minSpend))
	}
	return min(amount, req.Amount-100), nil
}

// payCashback credits the wallet from the marketing budget.
func (s *Service) payCashback(ctx context.Context, tx pgx.Tx, p Payment, what string) error {
	var budget int64
	if err := tx.QueryRow(ctx, `select id from accounts where code = 'system:cashback'`).Scan(&budget); err != nil {
		return err
	}
	_, err := ledger.Post(ctx, tx, ledger.Journal{
		IdempotencyKey: "bill:" + p.ID + ":cashback",
		Kind:           "cashback",
		Description:    "Cashback: " + what,
		Ref:            p.ID,
		Lines:          []ledger.Line{ledger.Debit(budget, p.Cashback), ledger.Credit(p.WalletAccountID, p.Cashback)},
	})
	return err
}

func (s *Service) Get(ctx context.Context, id string) (Payment, error) { return s.get(ctx, s.db, id) }

const columns = `id, idempotency_key, wallet_account_id, biller_id, biller_name, category, plan_code, plan_name,
	customer, customer_name, amount, cashback, voucher_amount, status, token, reference, failure_reason, created_at,
	updated_at`

var uuidRe = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

func (s *Service) get(ctx context.Context, db ledger.DB, id string) (Payment, error) {
	if !uuidRe.MatchString(id) {
		return Payment{}, ErrNotFound
	}
	return scanOne(db.QueryRow(ctx, `select `+columns+` from bill_payments where id = $1`, id))
}

func (s *Service) byKey(ctx context.Context, db ledger.DB, key string) (Payment, error) {
	return scanOne(db.QueryRow(ctx, `select `+columns+` from bill_payments where idempotency_key = $1`, key))
}

func scanOne(row pgx.Row) (Payment, error) {
	var p Payment
	err := row.Scan(&p.ID, &p.IdempotencyKey, &p.WalletAccountID, &p.BillerID, &p.BillerName, &p.Category,
		&p.PlanCode, &p.PlanName, &p.Customer, &p.CustomerName, &p.Amount, &p.Cashback, &p.VoucherAmount, &p.Status, &p.Token, &p.Reference,
		&p.FailureReason, &p.CreatedAt, &p.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return Payment{}, ErrNotFound
	}
	return p, err
}

// SpentSince totals a wallet's bill payments since t, excluding refunds.
func (s *Service) SpentSince(ctx context.Context, walletID int64, t time.Time) (int64, error) {
	var total int64
	err := s.db.QueryRow(ctx, `
		select coalesce(sum(amount), 0) from bill_payments
		where wallet_account_id = $1 and created_at >= $2 and status <> 'refunded'`, walletID, t).Scan(&total)
	return total, err
}

// Price is what a payment will cost: the plan's price for billers with
// plans, otherwise the amount asked for.
func (s *Service) Price(billerID, planCode string, amount int64) int64 {
	if b, ok := s.billers[billerID]; ok && len(b.Plans) > 0 {
		if p, ok := b.plan(planCode); ok {
			return p.Amount
		}
	}
	return amount
}
