package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"avora/backend/internal/notify"
	"avora/backend/internal/savings"
)

func (s *Server) getAutoSave(w http.ResponseWriter, r *http.Request) {
	a, err := s.Savings.AutoSaveSetting(r.Context(), principal(r).WalletID)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, a)
}

func (s *Server) setAutoSave(w http.ResponseWriter, r *http.Request) {
	var body savings.AutoSave
	if !readJSON(w, r, &body) {
		return
	}
	a, err := s.Savings.SetAutoSave(r.Context(), principal(r).WalletID, body.PotID, body.Keep)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, a)
}

// shareDailyProfit is the ops route for one day's goal-pot profit, for a
// day the nightly job missed.
func (s *Server) shareDailyProfit(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Day     string `json:"day"` // 2026-12-06
		RateBps int    `json:"rate_bps"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	day, err := time.ParseInLocation("2006-01-02", body.Day, savings.Lagos)
	if err != nil {
		s.fail(w, fmt.Errorf("%w: day is YYYY-MM-DD", savings.ErrInvalid))
		return
	}
	run, err := s.Savings.DistributeDaily(r.Context(), day, body.RateBps)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, run)
}

// RunNightly sweeps auto-save into pots for today, then shares yesterday's
// goal-pot profit at goalBps. Safe to call often: each happens once a day.
func (s *Server) RunNightly(ctx context.Context, goalBps int) (swept int, run savings.DailyRun, err error) {
	now := s.Now().In(savings.Lagos)
	if now.Hour() >= 21 { // sweep in the evening, after the day's spending
		done, err := s.Savings.RunAutoSave(ctx, now)
		for _, d := range done {
			if nerr := notify.Add(ctx, s.DB, d.WalletID, "savings", "Auto-saved "+notify.Naira(d.Amount),
				fmt.Sprintf("Moved to %s. It earns profit every day and you can take it out any time.", d.Pot.Name),
				d.Pot.ID); nerr != nil {
				s.Log.Error("notify auto-save", "wallet", d.WalletID, "err", nerr)
			}
		}
		swept = len(done)
		if err != nil {
			s.Log.Error("auto-save", "err", err)
		}
	}
	run, err = s.Savings.DistributeDaily(ctx, now.AddDate(0, 0, -1), goalBps)
	if errors.Is(err, savings.ErrDeclared) {
		err = nil
	}
	return swept, run, err
}
