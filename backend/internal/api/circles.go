package api

import (
	"context"
	"errors"
	"net/http"

	"avora/backend/internal/circles"
	"avora/backend/internal/ledger"
	"avora/backend/internal/notify"
)

func (s *Server) listCircles(w http.ResponseWriter, r *http.Request) {
	list, err := s.Circles.List(r.Context(), principal(r).UserID)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"circles": list})
}

func (s *Server) createCircle(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name      string   `json:"name"`
		Amount    int64    `json:"amount"`
		Frequency string   `json:"frequency"`
		People    []string `json:"people"` // @tags or phone numbers, in payout order after you
	}
	if !readJSON(w, r, &body) {
		return
	}
	p := principal(r)
	var invites []circles.Invite
	for _, to := range body.People {
		who, err := s.P2P.Find(r.Context(), p.UserID, to)
		if err != nil {
			s.fail(w, err)
			return
		}
		invites = append(invites, circles.Invite{UserID: who.UserID(), WalletID: who.WalletID()})
	}
	c, err := s.Circles.Create(r.Context(), p.UserID, p.WalletID, body.Name, body.Amount, body.Frequency, invites)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) getCircle(w http.ResponseWriter, r *http.Request) {
	c, err := s.Circles.Get(r.Context(), principal(r).UserID, r.PathValue("id"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

// joinCircle accepts an invitation. Turning on autopay needs the PIN,
// because each round then leaves the wallet without asking.
func (s *Server) joinCircle(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Autopay bool   `json:"autopay"`
		PIN     string `json:"pin"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	p := principal(r)
	if err := s.Auth.CheckPIN(r.Context(), p.UserID, body.PIN); err != nil {
		s.fail(w, err)
		return
	}
	c, err := s.Circles.Respond(r.Context(), p.UserID, r.PathValue("id"), true, body.Autopay)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) declineCircle(w http.ResponseWriter, r *http.Request) {
	c, err := s.Circles.Respond(r.Context(), principal(r).UserID, r.PathValue("id"), false, false)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) startCircle(w http.ResponseWriter, r *http.Request) {
	c, err := s.Circles.Start(r.Context(), principal(r).UserID, r.PathValue("id"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) cancelCircle(w http.ResponseWriter, r *http.Request) {
	if err := s.Circles.Cancel(r.Context(), principal(r).UserID, r.PathValue("id")); err != nil {
		s.fail(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) circleAutopay(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Autopay bool   `json:"autopay"`
		PIN     string `json:"pin"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	p := principal(r)
	if body.Autopay {
		if err := s.Auth.CheckPIN(r.Context(), p.UserID, body.PIN); err != nil {
			s.fail(w, err)
			return
		}
	}
	c, err := s.Circles.SetAutopay(r.Context(), p.UserID, r.PathValue("id"), body.Autopay)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

// payCircle puts in the viewer's share for the current round.
func (s *Server) payCircle(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PIN string `json:"pin"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	ctx := r.Context()
	p := principal(r)
	if err := s.Auth.CheckPIN(ctx, p.UserID, body.PIN); err != nil {
		s.fail(w, err)
		return
	}
	if err := s.notFrozen(ctx, p.UserID); err != nil {
		s.fail(w, err)
		return
	}
	c, err := s.Circles.Contribute(ctx, p.UserID, r.PathValue("id"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

// notFrozen refuses when the customer has frozen their account. Money
// into a circle goes on to other people, so a freeze stops it too.
func (s *Server) notFrozen(ctx context.Context, userID int64) error {
	fz, err := s.Auth.Frozen(ctx, userID)
	if err != nil {
		return err
	}
	if fz.Frozen {
		return &limitError{"account_frozen",
			"Your account is frozen, so no money can leave it. Unfreeze it with your PIN under Me → Security."}
	}
	return nil
}

// RunCircleAutopays pays every autopay contribution that is due. Run it
// every minute. Each member is tried once per round: if their wallet is
// short, they're told and can pay by hand.
func (s *Server) RunCircleAutopays(ctx context.Context) (int, error) {
	due, err := s.Circles.DueAutopays(ctx, 100)
	if err != nil {
		return 0, err
	}
	for _, d := range due {
		err := s.notFrozen(ctx, d.UserID)
		if err == nil {
			err = s.Circles.Autopay(ctx, d)
		}
		if err == nil {
			continue
		}
		msg := "It didn't go through."
		var limit *limitError
		switch {
		case errors.As(err, &limit):
			msg = limit.msg
		case errors.Is(err, ledger.ErrInsufficientFunds):
			msg = "Your balance was too low."
		default:
			s.Log.Error("circle autopay", "circle", d.CircleID, "user", d.UserID, "err", err)
		}
		s.notifyCircle(ctx, d, msg)
	}
	return len(due), nil
}

func (s *Server) notifyCircle(ctx context.Context, d circles.Due, msg string) {
	if err := notify.Add(ctx, s.DB, d.WalletID, "circle", d.Name+": contribution didn't go",
		msg+" Add money and pay your share from the circle so the round can pay out.", d.CircleID); err != nil {
		s.Log.Error("notify circle", "circle", d.CircleID, "err", err)
	}
}

func (s *Server) earnings(w http.ResponseWriter, r *http.Request) {
	e, err := s.Insights.Earnings(r.Context(), principal(r).WalletID)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, e)
}
