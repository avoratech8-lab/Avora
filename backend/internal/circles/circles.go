// Package circles runs savings circles (ajo, esusu, adashe): 2 to 12 people
// on Avora each put in the same amount every week or month, and each round
// one of them takes the whole pot, in the order agreed when it started.
//
// The pot is its own ledger account. Contributions wait there until
// everyone has paid for the round, and then the pot goes to that round's
// member in the same transaction, so no organiser ever holds the money.
package circles

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
)

var (
	ErrInvalid   = errors.New("circles: invalid request")
	ErrNotFound  = errors.New("circles: not found")
	ErrState     = errors.New("circles: not possible now")
	ErrPaid      = errors.New("circles: already paid this round")
	ErrNotMember = errors.New("circles: not a member")
)

const (
	MinMembers = 2
	MaxMembers = 12
	MinAmount  = 500_00
	MaxAmount  = 1_000_000_00
)

var Frequencies = []string{"weekly", "monthly"}

type Member struct {
	UserID   int64  `json:"-"`
	WalletID int64  `json:"-"`
	Name     string `json:"name"`
	Tag      string `json:"tag"`
	Position int    `json:"position"`
	Status   string `json:"status"`   // invited, joined or declined
	Paid     bool   `json:"paid"`     // paid for the current round
	Received bool   `json:"received"` // has had their payout
	Autopay  bool   `json:"autopay"`
	You      bool   `json:"you"`
}

type Circle struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	Amount    int64      `json:"amount"` // each member, each round
	Frequency string     `json:"frequency"`
	Status    string     `json:"status"` // forming, active, done or cancelled
	Round     int        `json:"round"`  // 0 until it starts
	Rounds    int        `json:"rounds"` // one per member who joined
	Pot       int64      `json:"pot"`    // what each payout is
	Collected int64      `json:"collected"`
	PaidOut   int64      `json:"paid_out"`  // all payouts so far
	DueAt     *time.Time `json:"due_at"`    // this round's due date, while active
	PayoutTo  string     `json:"payout_to"` // this round's member, while active
	Creator   string     `json:"creator"`   // name (@tag)
	Mine      bool       `json:"mine"`      // the viewer started it
	MyTurn    int        `json:"my_turn"`   // the viewer's round, 0 if they haven't joined
	Members   []Member   `json:"members"`   // in payout order
	StartedAt *time.Time `json:"started_at"`
	CreatedAt time.Time  `json:"created_at"`
	accountID int64
	creatorID int64
	joined    []Member // members who joined, in payout order
}

// Invite is someone to ask into a circle.
type Invite struct {
	UserID   int64
	WalletID int64
}

type Service struct {
	db  *pgxpool.Pool
	Now func() time.Time
}

func NewService(db *pgxpool.Pool) *Service { return &Service{db: db, Now: time.Now} }

func who(name, tag string) string {
	if tag != "" {
		return fmt.Sprintf("%s (@%s)", name, tag)
	}
	return name
}

// dueAt is when round r (from 1) is due, for a circle that started at t.
func dueAt(t time.Time, frequency string, r int) time.Time {
	if frequency == "weekly" {
		return t.AddDate(0, 0, 7*(r-1))
	}
	return t.AddDate(0, r-1, 0)
}

// Create starts a circle with the creator as its first member and invites
// the others, in the payout order given.
func (s *Service) Create(ctx context.Context, creator, creatorWallet int64, name string, amount int64,
	frequency string, invites []Invite) (Circle, error) {
	name = strings.Join(strings.Fields(name), " ")
	if n := utf8.RuneCountInString(name); n == 0 || n > 40 {
		return Circle{}, fmt.Errorf("%w: give the circle a name of up to 40 characters", ErrInvalid)
	}
	if amount < MinAmount || amount > MaxAmount {
		return Circle{}, fmt.Errorf("%w: each contribution must be between %s and %s", ErrInvalid,
			notify.Naira(MinAmount), notify.Naira(MaxAmount))
	}
	if !slices.Contains(Frequencies, frequency) {
		return Circle{}, fmt.Errorf("%w: choose weekly or monthly", ErrInvalid)
	}
	if len(invites) < MinMembers-1 || len(invites) > MaxMembers-1 {
		return Circle{}, fmt.Errorf("%w: invite 1 to %d people", ErrInvalid, MaxMembers-1)
	}
	seen := map[int64]bool{creator: true}
	for _, in := range invites {
		if seen[in.UserID] {
			return Circle{}, fmt.Errorf("%w: each person can be invited once", ErrInvalid)
		}
		seen[in.UserID] = true
	}

	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Circle{}, err
	}
	defer tx.Rollback(ctx)
	var id string
	if err := tx.QueryRow(ctx, `select gen_random_uuid()::text`).Scan(&id); err != nil {
		return Circle{}, err
	}
	var acct int64
	if err := tx.QueryRow(ctx, `insert into accounts (code, kind) values ($1, 'liability') returning id`,
		"circle:"+id).Scan(&acct); err != nil {
		return Circle{}, err
	}
	if _, err := tx.Exec(ctx, `insert into circles (id, creator_user_id, account_id, name, amount, frequency, created_at)
		values ($1, $2, $3, $4, $5, $6, $7)`, id, creator, acct, name, amount, frequency, s.Now()); err != nil {
		return Circle{}, err
	}
	if _, err := tx.Exec(ctx, `insert into circle_members (circle_id, user_id, wallet_account_id, position, status)
		values ($1, $2, $3, 1, 'joined')`, id, creator, creatorWallet); err != nil {
		return Circle{}, err
	}
	var cname, ctag string
	if err := tx.QueryRow(ctx, `select name, coalesce(tag, '') from users where id = $1`, creator).
		Scan(&cname, &ctag); err != nil {
		return Circle{}, err
	}
	for i, in := range invites {
		if _, err := tx.Exec(ctx, `insert into circle_members (circle_id, user_id, wallet_account_id, position)
			values ($1, $2, $3, $4)`, id, in.UserID, in.WalletID, i+2); err != nil {
			return Circle{}, err
		}
		if err := notify.Add(ctx, tx, in.WalletID, "circle", fmt.Sprintf("%s invited you to a savings circle", who(cname, ctag)),
			fmt.Sprintf("%s: %s %s each, and you'd take the pot in round %d. Open it to join or decline.",
				name, notify.Naira(amount), frequency, i+2), id); err != nil {
			return Circle{}, err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return Circle{}, err
	}
	return s.Get(ctx, creator, id)
}

var uuidRe = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// Get returns a circle the viewer is in or was invited to.
func (s *Service) Get(ctx context.Context, viewer int64, id string) (Circle, error) {
	return s.get(ctx, s.db, viewer, id, false)
}

func (s *Service) get(ctx context.Context, db ledger.DB, viewer int64, id string, lock bool) (Circle, error) {
	if !uuidRe.MatchString(id) {
		return Circle{}, ErrNotFound
	}
	var c Circle
	var name, tag string
	q := `select c.id, c.name, c.amount, c.frequency, c.status, c.round, c.started_at, c.created_at, c.account_id,
		c.creator_user_id, u.name, coalesce(u.tag, '')
		from circles c join users u on u.id = c.creator_user_id where c.id = $1`
	if lock {
		q += ` for update of c`
	}
	err := db.QueryRow(ctx, q, id).Scan(&c.ID, &c.Name, &c.Amount, &c.Frequency, &c.Status, &c.Round, &c.StartedAt,
		&c.CreatedAt, &c.accountID, &c.creatorID, &name, &tag)
	if errors.Is(err, pgx.ErrNoRows) {
		return Circle{}, ErrNotFound
	}
	if err != nil {
		return Circle{}, err
	}
	c.Creator = who(name, tag)
	c.Mine = c.creatorID == viewer
	rows, err := db.Query(ctx, `
		select m.user_id, m.wallet_account_id, u.name, coalesce(u.tag, ''), m.position, m.status, m.autopay,
			exists (select 1 from circle_contributions x where x.circle_id = m.circle_id and x.round = $2 and x.user_id = m.user_id),
			exists (select 1 from circle_payouts p where p.circle_id = m.circle_id and p.user_id = m.user_id)
		from circle_members m join users u on u.id = m.user_id
		where m.circle_id = $1 order by m.position`, id, c.Round)
	if err != nil {
		return Circle{}, err
	}
	c.Members, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (Member, error) {
		var m Member
		err := r.Scan(&m.UserID, &m.WalletID, &m.Name, &m.Tag, &m.Position, &m.Status, &m.Autopay, &m.Paid, &m.Received)
		m.You = m.UserID == viewer
		if m.Name == "" {
			m.Name = "Avora customer"
		}
		return m, err
	})
	if err != nil {
		return Circle{}, err
	}
	in := false
	for _, m := range c.Members {
		in = in || m.You
		if m.Status == "joined" {
			c.joined = append(c.joined, m)
			if m.You {
				c.MyTurn = m.Position
			}
		}
	}
	if !in {
		return Circle{}, ErrNotFound
	}
	c.Rounds = len(c.joined)
	c.Pot = c.Amount * int64(c.Rounds)
	if c.Status == "active" {
		for _, m := range c.joined {
			if m.Paid {
				c.Collected += c.Amount
			}
			if m.Position == c.Round {
				c.PayoutTo = who(m.Name, m.Tag)
			}
		}
		d := dueAt(*c.StartedAt, c.Frequency, c.Round)
		c.DueAt = &d
	}
	err = db.QueryRow(ctx, `select coalesce(sum(amount), 0) from circle_payouts where circle_id = $1`, id).Scan(&c.PaidOut)
	return c, err
}

// List returns the circles the viewer is in or was invited to, newest
// first. Ones they declined are left out.
func (s *Service) List(ctx context.Context, viewer int64) ([]Circle, error) {
	rows, err := s.db.Query(ctx, `
		select m.circle_id::text from circle_members m join circles c on c.id = m.circle_id
		where m.user_id = $1 and m.status <> 'declined' and c.status <> 'cancelled'
		order by c.created_at desc`, viewer)
	if err != nil {
		return nil, err
	}
	ids, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, err
	}
	out := []Circle{}
	for _, id := range ids {
		c, err := s.Get(ctx, viewer, id)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, nil
}

// Respond joins or declines an invitation, while the circle is forming.
// Autopay pays each round from the wallet on its due date.
func (s *Service) Respond(ctx context.Context, viewer int64, id string, join, autopay bool) (Circle, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Circle{}, err
	}
	defer tx.Rollback(ctx)
	c, err := s.get(ctx, tx, viewer, id, true)
	if err != nil {
		return Circle{}, err
	}
	if c.Status != "forming" {
		return Circle{}, fmt.Errorf("%w: this circle has already started", ErrState)
	}
	status := "declined"
	if join {
		status = "joined"
	}
	tag, err := tx.Exec(ctx, `update circle_members set status = $3, autopay = $4
		where circle_id = $1 and user_id = $2 and status = 'invited'`, id, viewer, status, join && autopay)
	if err != nil {
		return Circle{}, err
	}
	if tag.RowsAffected() == 0 {
		return Circle{}, fmt.Errorf("%w: you've already answered", ErrState)
	}
	var me Member
	var creatorWallet int64
	for _, m := range c.Members {
		if m.You {
			me = m
		}
		if m.UserID == c.creatorID {
			creatorWallet = m.WalletID
		}
	}
	title := fmt.Sprintf("%s joined %s", who(me.Name, me.Tag), c.Name)
	if !join {
		title = fmt.Sprintf("%s declined %s", who(me.Name, me.Tag), c.Name)
	}
	if err := notify.Add(ctx, tx, creatorWallet, "circle", title, "Start the circle once everyone you need has joined.", id); err != nil {
		return Circle{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Circle{}, err
	}
	return s.Get(ctx, viewer, id)
}

// SetAutopay turns autopay on or off for the viewer.
func (s *Service) SetAutopay(ctx context.Context, viewer int64, id string, on bool) (Circle, error) {
	c, err := s.Get(ctx, viewer, id)
	if err != nil {
		return Circle{}, err
	}
	if c.MyTurn == 0 {
		return Circle{}, ErrNotMember
	}
	if c.Status == "done" || c.Status == "cancelled" {
		return Circle{}, fmt.Errorf("%w: this circle has ended", ErrState)
	}
	if _, err := s.db.Exec(ctx, `update circle_members set autopay = $3 where circle_id = $1 and user_id = $2`,
		id, viewer, on); err != nil {
		return Circle{}, err
	}
	return s.Get(ctx, viewer, id)
}

// Start begins round 1 with everyone who has joined, in their invited
// order. Anyone who hasn't answered is left out. Only the creator can.
func (s *Service) Start(ctx context.Context, viewer int64, id string) (Circle, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Circle{}, err
	}
	defer tx.Rollback(ctx)
	c, err := s.get(ctx, tx, viewer, id, true)
	if err != nil {
		return Circle{}, err
	}
	if !c.Mine {
		return Circle{}, fmt.Errorf("%w: only %s can start it", ErrState, c.Creator)
	}
	if c.Status != "forming" {
		return Circle{}, fmt.Errorf("%w: this circle has already started", ErrState)
	}
	if len(c.joined) < MinMembers {
		return Circle{}, fmt.Errorf("%w: at least one other person needs to join first", ErrState)
	}
	for _, m := range c.Members {
		if m.Status == "invited" {
			if _, err := tx.Exec(ctx, `update circle_members set status = 'declined', position = 0
				where circle_id = $1 and user_id = $2`, id, m.UserID); err != nil {
				return Circle{}, err
			}
		}
	}
	// Close the gaps left by people who didn't join: positions 1..n.
	for i, m := range c.joined {
		if _, err := tx.Exec(ctx, `update circle_members set position = $3 where circle_id = $1 and user_id = $2`,
			id, m.UserID, i+1); err != nil {
			return Circle{}, err
		}
	}
	now := s.Now()
	if _, err := tx.Exec(ctx, `update circles set status = 'active', round = 1, started_at = $2 where id = $1`,
		id, now); err != nil {
		return Circle{}, err
	}
	for i, m := range c.joined {
		body := fmt.Sprintf("Put in %s %s. Your turn to take the %s pot is round %d.", notify.Naira(c.Amount),
			c.Frequency, notify.Naira(c.Pot), i+1)
		if err := notify.Add(ctx, tx, m.WalletID, "circle", c.Name+" has started", body, id); err != nil {
			return Circle{}, err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return Circle{}, err
	}
	return s.Get(ctx, viewer, id)
}

// Cancel ends a circle that hasn't started. Only the creator can.
func (s *Service) Cancel(ctx context.Context, viewer int64, id string) error {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	c, err := s.get(ctx, tx, viewer, id, true)
	if err != nil {
		return err
	}
	if !c.Mine || c.Status != "forming" {
		return fmt.Errorf("%w: only a circle that hasn't started can be cancelled, by whoever started it", ErrState)
	}
	if _, err := tx.Exec(ctx, `update circles set status = 'cancelled' where id = $1`, id); err != nil {
		return err
	}
	for _, m := range c.Members {
		if !m.You && m.Status != "declined" {
			if err := notify.Add(ctx, tx, m.WalletID, "circle", c.Name+" was cancelled",
				"It hadn't started, so no money moved.", id); err != nil {
				return err
			}
		}
	}
	return tx.Commit(ctx)
}

// Contribute pays the viewer's share for the current round from their
// wallet. When it's the last share of the round, the pot goes to that
// round's member at once and the next round opens.
func (s *Service) Contribute(ctx context.Context, viewer int64, id string) (Circle, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Circle{}, err
	}
	defer tx.Rollback(ctx)
	c, err := s.get(ctx, tx, viewer, id, true)
	if err != nil {
		return Circle{}, err
	}
	if c.MyTurn == 0 {
		return Circle{}, ErrNotMember
	}
	if c.Status != "active" {
		return Circle{}, fmt.Errorf("%w: this circle isn't collecting right now", ErrState)
	}
	var me Member
	for _, m := range c.joined {
		if m.You {
			me = m
		}
	}
	if me.Paid {
		return Circle{}, ErrPaid
	}
	if err := s.pay(ctx, tx, &c, me); err != nil {
		return Circle{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Circle{}, err
	}
	return s.Get(ctx, viewer, id)
}

// pay records one member's contribution and, if the round is now full,
// pays it out. The circle row must be locked.
func (s *Service) pay(ctx context.Context, tx pgx.Tx, c *Circle, m Member) error {
	if _, err := ledger.Post(ctx, tx, ledger.Journal{
		IdempotencyKey: fmt.Sprintf("circle:%s:%d:%d", c.ID, c.Round, m.UserID),
		Kind:           "circle_contribution",
		Description:    fmt.Sprintf("%s circle, round %d", c.Name, c.Round),
		Ref:            c.ID,
		Lines:          []ledger.Line{ledger.Debit(m.WalletID, c.Amount), ledger.Credit(c.accountID, c.Amount)},
	}); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `insert into circle_contributions (circle_id, round, user_id, amount) values ($1, $2, $3, $4)`,
		c.ID, c.Round, m.UserID, c.Amount); err != nil {
		return err
	}
	var paid int
	if err := tx.QueryRow(ctx, `select count(*) from circle_contributions where circle_id = $1 and round = $2`,
		c.ID, c.Round).Scan(&paid); err != nil {
		return err
	}
	if paid < len(c.joined) {
		return nil
	}

	to := c.joined[c.Round-1]
	if _, err := ledger.Post(ctx, tx, ledger.Journal{
		IdempotencyKey: fmt.Sprintf("circle:%s:%d:payout", c.ID, c.Round),
		Kind:           "circle_payout",
		Description:    fmt.Sprintf("Payout from %s circle", c.Name),
		Ref:            c.ID,
		Lines:          []ledger.Line{ledger.Debit(c.accountID, c.Pot), ledger.Credit(to.WalletID, c.Pot)},
	}); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `insert into circle_payouts (circle_id, round, user_id, amount) values ($1, $2, $3, $4)`,
		c.ID, c.Round, to.UserID, c.Pot); err != nil {
		return err
	}
	if err := notify.Add(ctx, tx, to.WalletID, "money_in", fmt.Sprintf("%s received from %s", notify.Naira(c.Pot), c.Name),
		fmt.Sprintf("Everyone paid for round %d, so the pot is in your wallet.", c.Round), c.ID); err != nil {
		return err
	}
	next := c.Round + 1
	status := "active"
	if next > len(c.joined) {
		next, status = c.Round, "done"
	}
	if _, err := tx.Exec(ctx, `update circles set round = $2, status = $3 where id = $1`, c.ID, next, status); err != nil {
		return err
	}
	for _, m := range c.joined {
		if m.UserID == to.UserID {
			continue
		}
		body := fmt.Sprintf("%s took the %s pot. ", who(to.Name, to.Tag), notify.Naira(c.Pot))
		if status == "done" {
			body += "That was the last round, so the circle is complete."
		} else {
			body += fmt.Sprintf("Round %d is due %s.", next, dueAt(*c.StartedAt, c.Frequency, next).In(lagos).Format("Mon 2 Jan"))
		}
		if err := notify.Add(ctx, tx, m.WalletID, "circle", fmt.Sprintf("%s: round %d paid out", c.Name, c.Round), body, c.ID); err != nil {
			return err
		}
	}
	return nil
}

var lagos = time.FixedZone("WAT", 60*60)

// Due is one member's unpaid contribution to a round that is due.
type Due struct {
	CircleID string
	Name     string
	Round    int
	UserID   int64
	WalletID int64
	Amount   int64
}

// DueAutopays claims, once per round, each autopay member who hasn't paid
// a round that is now due.
func (s *Service) DueAutopays(ctx context.Context, limit int) ([]Due, error) {
	rows, err := s.db.Query(ctx, `
		with due as (
			select m.circle_id, m.user_id from circles c
			join circle_members m on m.circle_id = c.id and m.status = 'joined' and m.autopay and m.autopay_tried < c.round
			where c.status = 'active'
			  and (case when c.frequency = 'weekly' then c.started_at + make_interval(days => 7 * (c.round - 1))
			            else c.started_at + make_interval(months => c.round - 1) end) <= $1
			  and not exists (select 1 from circle_contributions x
			                  where x.circle_id = c.id and x.round = c.round and x.user_id = m.user_id)
			limit $2
			for update of m skip locked
		)
		update circle_members m set autopay_tried = c.round
		from due, circles c
		where m.circle_id = due.circle_id and m.user_id = due.user_id and c.id = m.circle_id
		returning c.id::text, c.name, c.round, m.user_id, m.wallet_account_id, c.amount`, s.Now(), limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (Due, error) {
		var d Due
		err := r.Scan(&d.CircleID, &d.Name, &d.Round, &d.UserID, &d.WalletID, &d.Amount)
		return d, err
	})
}

// Autopay pays a claimed contribution, if it's still owed for that round.
func (s *Service) Autopay(ctx context.Context, d Due) error {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	c, err := s.get(ctx, tx, d.UserID, d.CircleID, true)
	if err != nil {
		return err
	}
	if c.Status != "active" || c.Round != d.Round {
		return nil
	}
	for _, m := range c.joined {
		if m.UserID == d.UserID {
			if m.Paid {
				return nil
			}
			if err := s.pay(ctx, tx, &c, m); err != nil {
				return err
			}
			if err := notify.Add(ctx, tx, m.WalletID, "circle", fmt.Sprintf("%s paid into %s", notify.Naira(c.Amount), c.Name),
				fmt.Sprintf("Your round %d contribution went in automatically.", c.Round), c.ID); err != nil {
				return err
			}
			return tx.Commit(ctx)
		}
	}
	return nil
}
