// Package settings holds the numbers that marketing, compliance and ops
// change without a release: reward amounts and budgets, cashback rates,
// the referral bonus and the KYC tier limits. Each setting is a JSON
// document with built-in defaults; ops replace it through the ops API, and
// every change is kept with who made it and why.
package settings

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
)

var (
	ErrUnknown = errors.New("settings: unknown setting")
	ErrInvalid = errors.New("settings: invalid request")
)

// Validator is implemented by setting types that check their own values.
type Validator interface{ Validate() error }

type entry struct {
	def   func() any // a pointer to a fresh copy of the defaults
	about string
}

var (
	mu       sync.RWMutex
	registry = map[string]entry{}
)

// Register adds a setting. def returns a pointer to its default value; the
// pointed-to type should implement Validator.
func Register(key, about string, def func() any) {
	mu.Lock()
	defer mu.Unlock()
	registry[key] = entry{def: def, about: about}
}

func lookup(key string) (entry, error) {
	mu.RLock()
	defer mu.RUnlock()
	e, ok := registry[key]
	if !ok {
		return entry{}, fmt.Errorf("%w: %s", ErrUnknown, key)
	}
	return e, nil
}

// Load fills v (a pointer, already holding the defaults) from the stored
// setting, if there is one. Stored fields replace defaults; fields the
// stored document leaves out keep their default.
func Load(ctx context.Context, db ledger.DB, key string, v any) error {
	var raw []byte
	err := db.QueryRow(ctx, `select value from settings where key = $1`, key).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if err := json.Unmarshal(raw, v); err != nil {
		return fmt.Errorf("settings: stored %s is unreadable: %w", key, err)
	}
	return nil
}

// Setting is one setting as ops see it.
type Setting struct {
	Key       string     `json:"key"`
	About     string     `json:"about"`
	Value     any        `json:"value"`      // in effect now
	Default   any        `json:"default"`    //
	Custom    bool       `json:"custom"`     // false while the defaults apply
	UpdatedBy string     `json:"updated_by"` //
	UpdatedAt *time.Time `json:"updated_at"` //
}

// List is every setting with the value in effect.
func List(ctx context.Context, db ledger.DB) ([]Setting, error) {
	mu.RLock()
	keys := make([]string, 0, len(registry))
	for k := range registry {
		keys = append(keys, k)
	}
	mu.RUnlock()
	sort.Strings(keys)
	out := make([]Setting, 0, len(keys))
	for _, k := range keys {
		s, err := Get(ctx, db, k)
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, nil
}

// Get is one setting with the value in effect.
func Get(ctx context.Context, db ledger.DB, key string) (Setting, error) {
	e, err := lookup(key)
	if err != nil {
		return Setting{}, err
	}
	s := Setting{Key: key, About: e.about, Value: e.def(), Default: e.def()}
	var raw []byte
	var by string
	var at time.Time
	err = db.QueryRow(ctx, `select value, updated_by, updated_at from settings where key = $1`, key).Scan(&raw, &by, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return s, nil
	}
	if err != nil {
		return Setting{}, err
	}
	if err := json.Unmarshal(raw, s.Value); err != nil {
		return Setting{}, err
	}
	s.Custom, s.UpdatedBy, s.UpdatedAt = true, by, &at
	return s, nil
}

// Put replaces a setting. The new value is the whole document: it is
// decoded over the defaults, unknown fields are refused, and it must pass
// the type's own checks. by and reason go in the history.
func Put(ctx context.Context, db *pgxpool.Pool, key string, value json.RawMessage, by, reason string) (Setting, error) {
	e, err := lookup(key)
	if err != nil {
		return Setting{}, err
	}
	if by == "" || reason == "" {
		return Setting{}, fmt.Errorf("%w: say who you are and why you're changing it", ErrInvalid)
	}
	v := e.def()
	dec := json.NewDecoder(bytes.NewReader(value))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return Setting{}, fmt.Errorf("%w: %v", ErrInvalid, err)
	}
	if val, ok := v.(Validator); ok {
		if err := val.Validate(); err != nil {
			return Setting{}, fmt.Errorf("%w: %v", ErrInvalid, err)
		}
	}
	clean, err := json.Marshal(v)
	if err != nil {
		return Setting{}, err
	}
	tx, err := db.Begin(ctx)
	if err != nil {
		return Setting{}, err
	}
	defer tx.Rollback(ctx)
	var old []byte
	err = tx.QueryRow(ctx, `select value from settings where key = $1 for update`, key).Scan(&old)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Setting{}, err
	}
	if _, err := tx.Exec(ctx, `insert into settings (key, value, updated_by, updated_at) values ($1, $2, $3, now())
		on conflict (key) do update set value = excluded.value, updated_by = excluded.updated_by, updated_at = now()`,
		key, clean, by); err != nil {
		return Setting{}, err
	}
	if _, err := tx.Exec(ctx, `insert into settings_history (key, old_value, new_value, updated_by, reason)
		values ($1, $2, $3, $4, $5)`, key, old, clean, by, reason); err != nil {
		return Setting{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Setting{}, err
	}
	return Get(ctx, db, key)
}

// Change is one entry in a setting's history.
type Change struct {
	Old       json.RawMessage `json:"old"`
	New       json.RawMessage `json:"new"`
	UpdatedBy string          `json:"updated_by"`
	Reason    string          `json:"reason"`
	At        time.Time       `json:"at"`
}

// History is a setting's changes, newest first.
func History(ctx context.Context, db ledger.DB, key string) ([]Change, error) {
	if _, err := lookup(key); err != nil {
		return nil, err
	}
	rows, err := db.Query(ctx, `select coalesce(old_value, 'null'::jsonb), new_value, updated_by, reason, created_at
		from settings_history where key = $1 order by id desc limit 100`, key)
	if err != nil {
		return nil, err
	}
	out, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (Change, error) {
		var c Change
		var o, n []byte
		err := r.Scan(&o, &n, &c.UpdatedBy, &c.Reason, &c.At)
		c.Old, c.New = o, n
		return c, err
	})
	if out == nil {
		out = []Change{}
	}
	return out, err
}

// SpentThisMonth is how much a budget account has paid out since the start
// of the month, Lagos time. account is the account's code, such as
// system:cashback.
func SpentThisMonth(ctx context.Context, db ledger.DB, account string, now time.Time) (int64, error) {
	n := now.In(Lagos)
	start := time.Date(n.Year(), n.Month(), 1, 0, 0, 0, 0, Lagos)
	var spent int64
	err := db.QueryRow(ctx, `select coalesce(sum(amount), 0) from entries
		where account_id = (select id from accounts where code = $1) and amount > 0 and created_at >= $2`, account, start).Scan(&spent)
	return spent, err
}

// WithinBudget says whether paying amount more keeps a budget account
// under its monthly cap. A cap of 0 means no cap.
func WithinBudget(ctx context.Context, db ledger.DB, account string, amount, monthlyCap int64, now time.Time) (bool, error) {
	if monthlyCap <= 0 {
		return true, nil
	}
	spent, err := SpentThisMonth(ctx, db, account, now)
	if err != nil {
		return false, err
	}
	return spent+amount <= monthlyCap, nil
}

// Lagos is where months start.
var Lagos = time.FixedZone("WAT", 60*60)
