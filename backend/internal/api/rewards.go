package api

import (
	"net/http"

	"avora/backend/internal/rewards"
)

func (s *Server) getRewards(w http.ResponseWriter, r *http.Request) {
	sum, err := s.Rewards.Summary(r.Context(), principal(r).WalletID)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sum)
}

type rewardResult struct {
	rewards.Summary
	Prize rewards.Prize `json:"prize"`
}

func (s *Server) checkIn(w http.ResponseWriter, r *http.Request) {
	sum, prize, err := s.Rewards.CheckIn(r.Context(), principal(r).WalletID)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, rewardResult{sum, prize})
}

func (s *Server) claimTask(w http.ResponseWriter, r *http.Request) {
	sum, prize, err := s.Rewards.Claim(r.Context(), principal(r).WalletID, r.PathValue("id"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, rewardResult{sum, prize})
}
