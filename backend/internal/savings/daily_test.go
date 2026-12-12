package savings

import (
	"errors"
	"testing"
	"time"
)

func TestDailyProfitAndAutoSave(t *testing.T) {
	e := setup(t, 200_000_00)
	e.svc.DailyGoalProfit = true
	goal, err := e.svc.Create(e.ctx, CreateRequest{IdempotencyKey: "g", WalletAccountID: e.wallet, Kind: Goal,
		Name: "Rainy day", Amount: 73_000_00})
	if err != nil {
		t.Fatal(err)
	}
	locked, err := e.svc.Create(e.ctx, CreateRequest{IdempotencyKey: "l", WalletAccountID: e.wallet, Kind: Locked,
		Name: "Rent", LockDays: 90, Amount: 60_000_00})
	if err != nil {
		t.Fatal(err)
	}

	// ₦73,000 at 8% a year is ₦16 a day; locked plans wait for the month.
	day := time.Date(2026, 10, 1, 0, 0, 0, 0, Lagos)
	run, err := e.svc.DistributeDaily(e.ctx, day, 800)
	if err != nil || run.Pots != 1 || run.Total != 16_00 {
		t.Fatalf("daily: %v %+v", err, run)
	}
	if _, err := e.svc.DistributeDaily(e.ctx, day, 800); !errors.Is(err, ErrDeclared) {
		t.Fatalf("same day twice: %v", err)
	}
	g, _ := e.svc.Get(e.ctx, e.wallet, goal.ID)
	if g.Balance != 73_016_00 || g.ProfitEarned != 16_00 || g.ProfitLastDay != 16_00 {
		t.Fatalf("goal after a day = %+v", g)
	}
	// The next day compounds on the new balance.
	if run, _ := e.svc.DistributeDaily(e.ctx, day.AddDate(0, 0, 1), 800); run.Total != 16_00 {
		t.Fatalf("day 2: %+v", run)
	}
	// The month's run pays the locked plan only.
	month, err := e.svc.DistributeProfit(e.ctx, "2026-10", 800, 1200)
	if err != nil || month.Pots != 1 || month.Total != 600_00 {
		t.Fatalf("monthly: %v %+v", err, month)
	}
	l, _ := e.svc.Get(e.ctx, e.wallet, locked.ID)
	if l.ProfitEarned != 600_00 || l.ProfitLastDay != 0 {
		t.Fatalf("locked = %+v", l)
	}

	// Auto-save keeps ₦50,000 in the wallet and sweeps the rest, once a night.
	if _, err := e.svc.SetAutoSave(e.ctx, e.wallet, locked.ID, 0); !errors.Is(err, ErrInvalid) {
		t.Fatalf("auto-save into a locked plan: %v", err)
	}
	if a, err := e.svc.SetAutoSave(e.ctx, e.wallet, goal.ID, 50_000_00); err != nil || a.PotID != goal.ID {
		t.Fatalf("set: %v %+v", err, a)
	}
	night := time.Date(2026, 10, 2, 22, 0, 0, 0, Lagos)
	done, err := e.svc.RunAutoSave(e.ctx, night)
	if err != nil || len(done) != 1 || done[0].Amount != 17_000_00 {
		t.Fatalf("sweep: %v %+v", err, done)
	}
	if done, _ := e.svc.RunAutoSave(e.ctx, night); len(done) != 0 {
		t.Fatalf("swept twice: %+v", done)
	}
	if got := e.walletBalance(t); got != 50_000_00 {
		t.Fatalf("wallet = %d", got)
	}
	// Under ₦100 above the keep: nothing moves.
	if done, _ := e.svc.RunAutoSave(e.ctx, night.AddDate(0, 0, 1)); len(done) != 0 {
		t.Fatalf("swept nothing: %+v", done)
	}
	if a, _ := e.svc.SetAutoSave(e.ctx, e.wallet, "", 0); a.PotID != "" {
		t.Fatal("not off")
	}
	if a, _ := e.svc.AutoSaveSetting(e.ctx, e.wallet); a.PotID != "" {
		t.Fatalf("still on: %+v", a)
	}
	e.check(t)
}
