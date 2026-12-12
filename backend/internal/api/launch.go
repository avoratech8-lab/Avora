package api

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"avora/backend/internal/kyc"
	"avora/backend/internal/settings"
)

// KYC onboarding.

func (s *Server) verifyKYC(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Type        string `json:"type"`
		Number      string `json:"number"`
		DateOfBirth string `json:"date_of_birth"` // YYYY-MM-DD
		Consent     bool   `json:"consent"`
		ConsentID   int64  `json:"consent_id"` // BVN only: from /v1/me/kyc/bvn/consent
		Code        string `json:"code"`       // the approval code NIBSS sent
	}
	if !readJSON(w, r, &body) {
		return
	}
	p := principal(r)
	st, err := s.KYC.Verify(r.Context(), kyc.VerifyRequest{
		UserID: p.UserID, WalletID: p.WalletID, Kind: body.Type, Number: body.Number,
		DateOfBirth: body.DateOfBirth, Consent: body.Consent, ConsentID: body.ConsentID, Code: body.Code,
	})
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

// startBVNConsent opens NIBSS's approval step for a BVN and lists where
// the code can go. The app then calls sendBVNCode, and sends the code with
// the BVN to POST /v1/me/kyc.
func (s *Server) startBVNConsent(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Number      string `json:"number"`
		DateOfBirth string `json:"date_of_birth"`
		Consent     bool   `json:"consent"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	c, err := s.KYC.StartBVN(r.Context(), kyc.StartBVNRequest{
		UserID: principal(r).UserID, Number: body.Number, DateOfBirth: body.DateOfBirth, Consent: body.Consent,
	})
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) sendBVNCode(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "No such approval.")
		return
	}
	var body struct {
		Mode string `json:"mode"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	c, err := s.KYC.SendBVNCode(r.Context(), principal(r).UserID, id, body.Mode)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (s *Server) submitAddress(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Address string `json:"address"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	st, err := s.KYC.SubmitAddress(r.Context(), principal(r).UserID, body.Address)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) kycReviews(w http.ResponseWriter, r *http.Request) {
	rs, err := s.KYC.Reviews(r.Context())
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"reviews": rs})
}

func (s *Server) kycDecide(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("user_id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "Not found.")
		return
	}
	var body struct {
		Outcome string `json:"outcome"` // clear or rejected
		Reason  string `json:"reason"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	if body.Outcome != "clear" && body.Outcome != "rejected" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Outcome must be clear or rejected.")
		return
	}
	st, err := s.KYC.Decide(r.Context(), id, body.Outcome == "clear", body.Reason)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) kycAddress(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("user_id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "Not found.")
		return
	}
	var body struct {
		Approve bool   `json:"approve"`
		Reason  string `json:"reason"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	st, err := s.KYC.ReviewAddress(r.Context(), id, body.Approve, body.Reason)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

// Settings.

func (s *Server) listSettings(w http.ResponseWriter, r *http.Request) {
	all, err := settings.List(r.Context(), s.DB)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"settings": all})
}

func (s *Server) getSetting(w http.ResponseWriter, r *http.Request) {
	st, err := settings.Get(r.Context(), s.DB, r.PathValue("key"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

// putSetting replaces a setting. Body: {"value": {...}, "reason": "..."};
// the X-Ops-Agent header says who.
func (s *Server) putSetting(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Value  json.RawMessage `json:"value"`
		Reason string          `json:"reason"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	st, err := settings.Put(r.Context(), s.DB, r.PathValue("key"), body.Value, agent(r), strings.TrimSpace(body.Reason))
	if err != nil {
		s.fail(w, err)
		return
	}
	s.Log.Info("setting changed", "key", st.Key, "by", agent(r))
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) settingHistory(w http.ResponseWriter, r *http.Request) {
	h, err := settings.History(r.Context(), s.DB, r.PathValue("key"))
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"history": h})
}

// Ops audit.

func agent(r *http.Request) string {
	a := strings.TrimSpace(r.Header.Get("X-Ops-Agent"))
	if len(a) > 80 {
		a = a[:80]
	}
	return a
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.status = code
	s.ResponseWriter.WriteHeader(code)
}

// audited needs X-Ops-Agent (who is acting) on every ops call and records
// the call: who, what, a hash of the body and the outcome. Bodies are
// hashed, not stored, so the audit log never holds customer data.
func (s *Server) audited(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if agent(r) == "" {
			writeError(w, http.StatusBadRequest, "agent_required", "Say who you are in the X-Ops-Agent header.")
			return
		}
		raw, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			writeError(w, http.StatusBadRequest, "bad_request", "Could not read body.")
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(raw))
		sum := sha256.Sum256(raw)
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next(rec, r)
		if _, err := s.DB.Exec(r.Context(), `insert into ops_audit (agent, method, path, body_sha256, status)
			values ($1, $2, $3, $4, $5)`, agent(r), r.Method, r.URL.Path, hex.EncodeToString(sum[:]), rec.status); err != nil {
			s.Log.Error("OPS AUDIT FAILED", "err", err, "agent", agent(r), "path", r.URL.Path)
		}
	}
}

// Hardening.

// secure adds headers every response needs: nothing here may be cached
// (balances, statements, card details) or sniffed as another type.
func (s *Server) secure(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Cache-Control", "no-store")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
		h.Set("Strict-Transport-Security", "max-age=63072000; includeSubDomains")
		next.ServeHTTP(w, r)
	})
}

// limiter is a fixed-window count of requests per client IP. It is per
// server: behind several servers each one allows the limit.
type limiter struct {
	mu     sync.Mutex
	limit  int
	window time.Time
	counts map[string]int
}

func newLimiter(perMinute int) *limiter {
	if perMinute <= 0 {
		perMinute = 30
	}
	return &limiter{limit: perMinute, counts: map[string]int{}}
}

func (l *limiter) allow(key string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if w := now.Truncate(time.Minute); !w.Equal(l.window) {
		l.window, l.counts = w, map[string]int{}
	}
	l.counts[key]++
	return l.counts[key] <= l.limit
}

func (s *Server) clientIP(r *http.Request) string {
	if s.TrustProxy {
		if f := r.Header.Get("X-Forwarded-For"); f != "" {
			// The last hop is the one our load balancer added.
			parts := strings.Split(f, ",")
			return strings.TrimSpace(parts[len(parts)-1])
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// limited caps requests per client IP on routes anyone can call, so no one
// can run up an SMS bill or guess codes across many phone numbers.
func (s *Server) limited(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.limiter.allow(s.clientIP(r), s.Now()) {
			w.Header().Set("Retry-After", "60")
			writeError(w, http.StatusTooManyRequests, "rate_limited", "Too many tries. Wait a minute and try again.")
			return
		}
		next(w, r)
	}
}
