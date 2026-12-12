package api_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/bcrypt"

	"avora/backend/internal/api"
	"avora/backend/internal/auth"
	"avora/backend/internal/bills"
	"avora/backend/internal/cards"
	"avora/backend/internal/circles"
	"avora/backend/internal/disputes"
	"avora/backend/internal/insights"
	"avora/backend/internal/kyc"
	"avora/backend/internal/p2p"
	"avora/backend/internal/rails"
	"avora/backend/internal/referrals"
	"avora/backend/internal/rewards"
	"avora/backend/internal/savings"
	"avora/backend/internal/schedules"
	"avora/backend/internal/splits"
	"avora/backend/internal/support"
	"avora/backend/internal/testdb"
	"avora/backend/internal/transfers"
	"avora/backend/internal/wallets"
)

const (
	secret = "test-secret"
	opsKey = "ops-key-ops-key-ops-key-ops-key-1"
)

type fakeSMS struct {
	mu   sync.Mutex
	last string
}

func (f *fakeSMS) Send(_ context.Context, _, msg string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.last = regexp.MustCompile(`\d{6}`).FindString(msg)
	return nil
}

type client struct {
	t      *testing.T
	srv    *httptest.Server
	sms    *fakeSMS
	token  string
	device string
}

func newServer(t *testing.T) (*httptest.Server, *fakeSMS) {
	t.Helper()
	srv, sms, _ := newAPI(t)
	return srv, sms
}

// newAPI also returns the server itself, for tests that run its background
// jobs.
func newAPI(t *testing.T) (*httptest.Server, *fakeSMS, *api.Server) {
	t.Helper()
	ctx := context.Background()
	pool := testdb.New(t)
	sys, err := wallets.LoadSystem(ctx, pool)
	if err != nil {
		t.Fatal(err)
	}
	rail := rails.NewSandbox()
	tcfg := transfers.DefaultConfig()
	tcfg.FreeTransfersPerMonth = 0
	acfg := auth.DefaultConfig([]byte("auth-secret-auth-secret-auth-secret"))
	acfg.BcryptCost = bcrypt.MinCost
	sms := &fakeSMS{}
	nubans := []string{"9000000001", "9000000002", "9000000003", "9000000004"}
	sav, err := savings.NewService(ctx, pool, savings.DefaultRates())
	if err != nil {
		t.Fatal(err)
	}
	ref, err := referrals.NewService(ctx, pool, referrals.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	k := kyc.NewService(pool, kyc.Sandbox{})
	k.OnVerified = ref.Verified
	s := &api.Server{
		Savings:   sav,
		KYC:       k,
		Referrals: ref,
		Support:   support.NewService(pool),
		P2P:       p2p.NewService(pool),
		Insights:  insights.NewService(pool),
		Schedules: schedules.NewService(pool),
		Splits:    splits.NewService(pool),
		Circles:   circles.NewService(pool),
		Rewards:   rewards.NewService(pool),
		Disputes:  disputes.NewService(pool),
		Cards:     cards.NewService(pool, sys, []byte("card-secret")),
		Sandbox:   true,
		DB:        pool, Rail: rail, System: sys,
		Transfers: transfers.NewService(pool, rail, sys, tcfg),
		Bills:     bills.NewService(pool, bills.Sandbox{}, sys),
		Auth: auth.NewService(pool, sms, acfg, func(context.Context, string) (string, error) {
			n := nubans[0]
			nubans = nubans[1:]
			return n, nil
		}),
		WebhookSecret: secret,
		OpsKey:        opsKey,
		Log:           slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
	srv := httptest.NewServer(s.Handler())
	t.Cleanup(srv.Close)
	return srv, sms, s
}

func (c *client) call(method, path string, body any, headers map[string]string) (int, map[string]any) {
	c.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		json.NewEncoder(&buf).Encode(body)
	}
	req, _ := http.NewRequest(method, c.srv.URL+path, &buf)
	if c.device != "" {
		req.Header.Set("X-Device-ID", c.device)
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		c.t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

func (c *client) signIn(phone, pin string) map[string]any {
	c.t.Helper()
	code, ch := c.call("POST", "/v1/auth/otp", map[string]string{"phone": phone}, nil)
	if code != http.StatusOK {
		c.t.Fatalf("otp: %d %v", code, ch)
	}
	code, s := c.call("POST", "/v1/auth/verify", map[string]string{
		"challenge_id": ch["challenge_id"].(string), "code": c.sms.last, "pin": pin}, nil)
	if code != http.StatusOK {
		c.t.Fatalf("verify: %d %v", code, s)
	}
	c.token = s["token"].(string)
	return s
}

func credit(t *testing.T, srv *httptest.Server, session, nuban string, amount int64) {
	t.Helper()
	body, _ := json.Marshal(map[string]any{"session_id": session, "account_number": nuban, "amount": amount, "sender_name": "TUNDE"})
	req, _ := http.NewRequest("POST", srv.URL+"/v1/webhooks/inbound-credit", bytes.NewReader(body))
	req.Header.Set("X-Signature", api.Sign(secret, body))
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("credit: %v %v", resp.StatusCode, err)
	}
	resp.Body.Close()
}

func TestSignUpFundAndTransfer(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}

	if code, _ := ada.call("GET", "/v1/me/wallet", nil, nil); code != http.StatusUnauthorized {
		t.Errorf("wallet before sign-in: %d", code)
	}
	ada.signIn("08031234567", "482915")

	code, w := ada.call("GET", "/v1/me/wallet", nil, nil)
	if code != http.StatusOK || w["account_number"] != "9000000001" {
		t.Fatalf("wallet: %d %v", code, w)
	}

	// An unsigned webhook is rejected; a signed one credits the wallet.
	if code, _ := (&client{t: t, srv: srv}).call("POST", "/v1/webhooks/inbound-credit",
		map[string]any{"session_id": "S0", "account_number": "9000000001", "amount": 1}, nil); code != http.StatusUnauthorized {
		t.Errorf("unsigned webhook: %d", code)
	}
	credit(t, srv, "S1", "9000000001", 20_000_00)

	code, ne := ada.call("POST", "/v1/name-enquiry", map[string]string{"bank_code": "058", "account_number": "0123456781"}, nil)
	if code != http.StatusOK || ne["account_name"] == "" {
		t.Fatalf("name enquiry: %d %v", code, ne)
	}

	code, q := ada.call("GET", "/v1/transfers/quote?amount=500000", nil, nil)
	if code != http.StatusOK || q["fee"] != float64(10_00) || q["total"] != float64(5_010_00) {
		t.Fatalf("quote: %d %v", code, q)
	}

	body := map[string]any{"bank_code": "058", "account_number": "0123456781", "amount": 5_000_00, "pin": "000001"}
	if code, e := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "t1"}); code != http.StatusUnauthorized {
		t.Errorf("wrong PIN: %d %v", code, e)
	}
	body["pin"] = "482915"
	code, tr := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "t1"})
	if code != http.StatusOK || tr["status"] != "delivered" {
		t.Fatalf("transfer: %d %v", code, tr)
	}
	transferID := tr["id"].(string)

	// Sandbox declines account numbers ending in 0: money comes back.
	body["account_number"] = "0123456780"
	code, tr = ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "t2"})
	if code != http.StatusOK || tr["status"] != "refunded" {
		t.Fatalf("declined transfer: %d %v", code, tr)
	}

	_, w = ada.call("GET", "/v1/me/wallet", nil, nil)
	if want := float64(20_000_00 - 50_00 - 5_000_00 - 10_00); w["balance"] != want {
		t.Errorf("balance = %v, want %v", w["balance"], want)
	}
	if code, st := ada.call("GET", "/v1/me/statement", nil, nil); code != http.StatusOK || len(st["lines"].([]any)) != 4 {
		t.Errorf("statement: %d %v", code, st)
	}

	// Within the daily limit but more than the balance.
	body["amount"] = 40_000_00
	if code, _ := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "t3"}); code != http.StatusUnprocessableEntity {
		t.Errorf("overspend: %d", code)
	}

	// Another user can't see Ada's transfer, and Ada's token fails on another phone.
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08099999999", "570264")
	if code, _ := bola.call("GET", "/v1/transfers/"+transferID, nil, nil); code != http.StatusNotFound {
		t.Errorf("other user's transfer: %d", code)
	}
	stolen := &client{t: t, srv: srv, token: ada.token, device: "thief-phone"}
	if code, _ := stolen.call("GET", "/v1/me/wallet", nil, nil); code != http.StatusUnauthorized {
		t.Errorf("token on another device: %d", code)
	}
}

func TestNewDeviceLimit(t *testing.T) {
	srv, sms := newServer(t)
	first := &client{t: t, srv: srv, sms: sms, device: "old-phone"}
	first.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 100_000_00)

	newPhone := &client{t: t, srv: srv, sms: sms, device: "new-phone"}
	s := newPhone.signIn("08031234567", "482915")
	if s["new_device"] != true {
		t.Fatalf("session = %v", s)
	}
	body := map[string]any{"bank_code": "058", "account_number": "0123456781", "amount": 15_000_00, "pin": "482915"}
	if code, tr := newPhone.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "a"}); code != http.StatusOK {
		t.Fatalf("first transfer: %d %v", code, tr)
	}
	body["amount"] = 6_000_00
	if code, e := newPhone.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "b"}); code != http.StatusForbidden {
		t.Errorf("over new-device limit: %d %v", code, e)
	}
	// The original phone has no new-phone cap (only the daily tier limit).
	body["amount"] = 30_000_00
	if code, e := first.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "c"}); code != http.StatusOK {
		t.Errorf("old phone transfer: %d %v", code, e)
	}
}

func TestBills(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 9_000_00)

	code, list := ada.call("GET", "/v1/bills/billers", nil, nil)
	if code != http.StatusOK || len(list["billers"].([]any)) < 10 {
		t.Fatalf("billers: %d %v", code, list)
	}
	code, v := ada.call("POST", "/v1/bills/validate", map[string]string{"biller_id": "ikedc", "customer": "45123456781"}, nil)
	if code != http.StatusOK || v["customer_name"] == "" {
		t.Fatalf("validate: %d %v", code, v)
	}
	if code, _ := ada.call("POST", "/v1/bills/validate", map[string]string{"biller_id": "ikedc", "customer": "45123456788"}, nil); code != http.StatusNotFound {
		t.Errorf("unknown meter: %d", code)
	}

	body := map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-2gb-7d", "customer": "08031234567", "pin": "000001"}
	if code, _ := ada.call("POST", "/v1/bills/payments", body, map[string]string{"Idempotency-Key": "b1"}); code != http.StatusUnauthorized {
		t.Errorf("wrong PIN: %d", code)
	}
	body["pin"] = "482915"
	code, pay := ada.call("POST", "/v1/bills/payments", body, map[string]string{"Idempotency-Key": "b1"})
	if code != http.StatusOK || pay["status"] != "success" || pay["amount"] != float64(1_500_00) ||
		pay["cashback"] != float64(60_00) {
		t.Fatalf("pay: %d %v", code, pay)
	}
	if code, again := ada.call("GET", "/v1/bills/payments/"+pay["id"].(string), nil, nil); code != http.StatusOK || again["id"] != pay["id"] {
		t.Errorf("get: %d %v", code, again)
	}
	_, w := ada.call("GET", "/v1/me/wallet", nil, nil)
	if w["balance"] != float64(7_560_00) { // ₦60 cashback on ₦1,500 of data
		t.Errorf("balance = %v", w["balance"])
	}

	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08099999999", "570264")
	if code, _ := bola.call("GET", "/v1/bills/payments/"+pay["id"].(string), nil, nil); code != http.StatusNotFound {
		t.Errorf("other user's payment: %d", code)
	}
}

func TestNewDeviceLimitCountsBills(t *testing.T) {
	srv, sms := newServer(t)
	first := &client{t: t, srv: srv, sms: sms, device: "old-phone"}
	first.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 100_000_00)

	newPhone := &client{t: t, srv: srv, sms: sms, device: "new-phone"}
	newPhone.signIn("08031234567", "482915")
	tv := map[string]any{"biller_id": "dstv", "plan_code": "dstv-compact", "customer": "1234567891", "pin": "482915"}
	if code, e := newPhone.call("POST", "/v1/bills/payments", tv, map[string]string{"Idempotency-Key": "tv"}); code != http.StatusOK {
		t.Fatalf("tv: %d %v", code, e)
	}
	body := map[string]any{"bank_code": "058", "account_number": "0123456781", "amount": 2_000_00, "pin": "482915"}
	if code, e := newPhone.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "t"}); code != http.StatusForbidden {
		t.Errorf("transfer over limit after bills: %d %v", code, e)
	}
	// The plan's price counts, whatever amount the client sends.
	tv["plan_code"], tv["amount"] = "dstv-premium", 1
	if code, e := newPhone.call("POST", "/v1/bills/payments", tv, map[string]string{"Idempotency-Key": "tv2"}); code != http.StatusForbidden {
		t.Errorf("premium over limit: %d %v", code, e)
	}
}

func TestSavings(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 9_000_00)

	code, list := ada.call("GET", "/v1/savings", nil, nil)
	if code != http.StatusOK || len(list["pots"].([]any)) != 0 || list["rates"] == nil {
		t.Fatalf("list: %d %v", code, list)
	}
	code, pot := ada.call("POST", "/v1/savings", map[string]any{"kind": "goal", "name": "Laptop", "target": 500_000_00, "amount": 2_000_00},
		map[string]string{"Idempotency-Key": "p1"})
	if code != http.StatusOK || pot["balance"] != float64(2_000_00) {
		t.Fatalf("create: %d %v", code, pot)
	}
	id := pot["id"].(string)
	if code, pot = ada.call("POST", "/v1/savings/"+id+"/deposit", map[string]any{"amount": 1_000_00}, map[string]string{"Idempotency-Key": "d1"}); code != http.StatusOK || pot["balance"] != float64(3_000_00) {
		t.Fatalf("deposit: %d %v", code, pot)
	}
	if code, pot = ada.call("POST", "/v1/savings/"+id+"/withdraw", map[string]any{"amount": 500_00}, map[string]string{"Idempotency-Key": "w1"}); code != http.StatusOK || pot["balance"] != float64(2_500_00) {
		t.Fatalf("withdraw: %d %v", code, pot)
	}

	code, locked := ada.call("POST", "/v1/savings", map[string]any{"kind": "locked", "name": "Rent", "lock_days": 30, "amount": 5_000_00},
		map[string]string{"Idempotency-Key": "p2"})
	if code != http.StatusOK || locked["expected_rate_bps"] != float64(1000) {
		t.Fatalf("locked: %d %v", code, locked)
	}
	if code, e := ada.call("POST", "/v1/savings/"+locked["id"].(string)+"/withdraw", map[string]any{}, map[string]string{"Idempotency-Key": "w2"}); code != http.StatusConflict || e["error"].(map[string]any)["code"] != "savings_locked" {
		t.Errorf("early withdraw: %d %v", code, e)
	}

	ops := &client{t: t, srv: srv}
	body := map[string]any{"period": "2026-10", "goal_rate_bps": 800, "locked_rate_bps": 1000}
	if code, _ := ops.call("POST", "/v1/ops/savings/profit", body, nil); code != http.StatusUnauthorized {
		t.Errorf("profit without key: %d", code)
	}
	if code, run := ops.call("POST", "/v1/ops/savings/profit", body, map[string]string{"X-Ops-Key": opsKey, "X-Ops-Agent": "test-agent"}); code != http.StatusOK || run["pots"] != float64(2) {
		t.Errorf("profit: %d %v", code, run)
	}
	daily := map[string]any{"day": "2026-10-31", "rate_bps": 3650} // ₦2,519.17 at 36.5% is ₦2.51 a day
	if code, run := ops.call("POST", "/v1/ops/savings/daily-profit", daily, map[string]string{"X-Ops-Key": opsKey, "X-Ops-Agent": "test-agent"}); code != http.StatusOK || run["total"] != float64(2_51) {
		t.Errorf("daily profit: %d %v", code, run)
	}
	if _, list := ada.call("GET", "/v1/savings", nil, nil); list["pots"].([]any)[1].(map[string]any)["profit_last_day"] != float64(2_51) {
		t.Errorf("profit_last_day: %v", list["pots"])
	}
	if code, a := ada.call("PUT", "/v1/me/autosave", map[string]any{"pot_id": id, "keep": 1_000_00}, nil); code != http.StatusOK || a["pot_id"] != id {
		t.Errorf("auto-save: %d %v", code, a)
	}
	if code, a := ada.call("PUT", "/v1/me/autosave", map[string]any{"pot_id": locked["id"], "keep": 0}, nil); code != http.StatusBadRequest {
		t.Errorf("auto-save into locked: %d %v", code, a)
	}
	if _, a := ada.call("GET", "/v1/me/autosave", nil, nil); a["keep"] != float64(1_000_00) {
		t.Errorf("get auto-save: %v", a)
	}

	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08099999999", "570264")
	if code, _ := bola.call("POST", "/v1/savings/"+id+"/withdraw", map[string]any{"amount": 1}, map[string]string{"Idempotency-Key": "x"}); code != http.StatusNotFound {
		t.Errorf("other user's pot: %d", code)
	}
}

func TestKYCRaisesTheDailyLimit(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 300_000_00)

	code, st := ada.call("GET", "/v1/me/kyc", nil, nil)
	if code != http.StatusOK || st["tier"] != float64(1) {
		t.Fatalf("kyc: %d %v", code, st)
	}
	body := map[string]any{"bank_code": "058", "account_number": "0123456781", "amount": 50_000_00, "pin": "482915"}
	if code, e := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "a"}); code != http.StatusOK {
		t.Fatalf("up to the limit: %d %v", code, e)
	}
	body["amount"] = 100
	if code, e := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "b"}); code != http.StatusForbidden ||
		e["error"].(map[string]any)["code"] != "daily_limit" {
		t.Fatalf("over tier 1: %d %v", code, e)
	}

	if code, e := ada.call("POST", "/v1/me/kyc", kycBody("bvn", "123"), nil); code != http.StatusBadRequest ||
		e["error"].(map[string]any)["message"] != "BVN must be 11 digits." {
		t.Errorf("short bvn: %d %v", code, e)
	}
	if code, _ := ada.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345670"), nil); code != http.StatusUnprocessableEntity {
		t.Errorf("mismatched bvn: %d", code)
	}
	code, st = ada.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil)
	if code != http.StatusOK || st["tier"] != float64(2) || st["bvn_verified"] != true {
		t.Fatalf("bvn: %d %v", code, st)
	}
	if code, e := ada.call("POST", "/v1/transfers", body, map[string]string{"Idempotency-Key": "b"}); code != http.StatusOK {
		t.Errorf("after tier 2: %d %v", code, e)
	}
	if _, st = ada.call("POST", "/v1/me/kyc", kycBody("nin", "12345678901"), nil); st["tier"] != float64(3) {
		t.Errorf("nin: %v", st)
	}

	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	titles := []string{}
	for _, x := range n["notifications"].([]any) {
		titles = append(titles, x.(map[string]any)["title"].(string))
	}
	want := []string{"You're now on Tier 3", "Transfer delivered", "You're now on Tier 2", "Transfer delivered", "₦299,950.00 received"}
	if strings.Join(titles, "|") != strings.Join(want, "|") || n["unread"] != float64(5) {
		t.Errorf("notifications = %v (unread %v)", titles, n["unread"])
	}
	if code, _ := ada.call("POST", "/v1/me/notifications/read", nil, nil); code != http.StatusNoContent {
		t.Errorf("read: %d", code)
	}
	if _, n = ada.call("GET", "/v1/me/notifications", nil, nil); n["unread"] != float64(0) {
		t.Errorf("unread after read = %v", n["unread"])
	}
}

func TestChangePINAndDevices(t *testing.T) {
	srv, sms := newServer(t)
	old := &client{t: t, srv: srv, sms: sms, device: "old-phone"}
	old.signIn("08031234567", "482915")
	thief := &client{t: t, srv: srv, sms: sms, device: "other-phone"}
	thief.signIn("08031234567", "482915")

	code, ds := old.call("GET", "/v1/me/devices", nil, nil)
	list := ds["devices"].([]any)
	if code != http.StatusOK || len(list) != 2 || list[0].(map[string]any)["this_phone"] != true {
		t.Fatalf("devices: %d %v", code, ds)
	}
	if code, _ := old.call("POST", "/v1/me/pin/verify", map[string]string{"pin": "482915"}, nil); code != http.StatusNoContent {
		t.Errorf("verify pin: %d", code)
	}
	if code, _ := old.call("POST", "/v1/me/pin", map[string]string{"old_pin": "000001", "new_pin": "582047"}, nil); code != http.StatusUnauthorized {
		t.Errorf("wrong old pin: %d", code)
	}
	if code, _ := old.call("POST", "/v1/me/pin", map[string]string{"old_pin": "482915", "new_pin": "123456"}, nil); code != http.StatusBadRequest {
		t.Errorf("weak new pin: %d", code)
	}
	if code, _ := old.call("POST", "/v1/me/pin", map[string]string{"old_pin": "482915", "new_pin": "582047"}, nil); code != http.StatusNoContent {
		t.Fatalf("change pin: %d", code)
	}
	// Changing the PIN signs out every other phone.
	if code, _ := thief.call("GET", "/v1/me/wallet", nil, nil); code != http.StatusUnauthorized {
		t.Errorf("other phone after PIN change: %d", code)
	}
	if code, _ := old.call("GET", "/v1/me/wallet", nil, nil); code != http.StatusOK {
		t.Errorf("this phone after PIN change: %d", code)
	}

	thief.signIn("08031234567", "582047")
	_, ds = old.call("GET", "/v1/me/devices", nil, nil)
	list = ds["devices"].([]any)
	thisID := list[0].(map[string]any)["id"].(float64)
	otherID := list[1].(map[string]any)["id"].(float64)
	if code, _ := old.call("DELETE", fmt.Sprintf("/v1/me/devices/%d", int(thisID)), nil, nil); code != http.StatusConflict {
		t.Errorf("remove this phone: %d", code)
	}
	if code, _ := old.call("DELETE", fmt.Sprintf("/v1/me/devices/%d", int(otherID)), nil, nil); code != http.StatusNoContent {
		t.Fatalf("remove other phone: %d", code)
	}
	if code, _ := thief.call("GET", "/v1/me/wallet", nil, nil); code != http.StatusUnauthorized {
		t.Errorf("removed phone: %d", code)
	}
	// Someone else can't remove Ada's phones.
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08099999999", "570264")
	if code, _ := bola.call("DELETE", fmt.Sprintf("/v1/me/devices/%d", int(thisID)), nil, nil); code != http.StatusNotFound {
		t.Errorf("other user's device: %d", code)
	}
	_, n := old.call("GET", "/v1/me/notifications", nil, nil)
	if len(n["notifications"].([]any)) < 2 {
		t.Errorf("expected new-phone and PIN notifications: %v", n)
	}
}

func TestOpsRoutesNeedKey(t *testing.T) {
	srv, _ := newServer(t)
	c := &client{t: t, srv: srv}
	path := "/v1/ops/transfers/00000000-0000-0000-0000-000000000000/resolve"
	if code, _ := c.call("POST", path, map[string]string{"outcome": "refunded"}, nil); code != http.StatusUnauthorized {
		t.Errorf("no key: %d", code)
	}
	if code, _ := c.call("POST", path, map[string]string{"outcome": "refunded"}, map[string]string{"X-Ops-Key": opsKey, "X-Ops-Agent": "test-agent"}); code != http.StatusNotFound {
		t.Errorf("with key: %d", code)
	}
}

func TestReferralPaysWhenTheFriendVerifies(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	_, sum := ada.call("GET", "/v1/me/referrals", nil, nil)
	code, _ := sum["code"].(string)
	if len(code) != 8 || !strings.HasPrefix(code, "AV") {
		t.Fatalf("code = %q", code)
	}
	if _, again := ada.call("GET", "/v1/me/referrals", nil, nil); again["code"] != code {
		t.Fatalf("code changed: %v", again["code"])
	}
	if c, e := ada.call("POST", "/v1/me/referrals", map[string]string{"code": code}, nil); c != http.StatusBadRequest {
		t.Errorf("own code: %d %v", c, e)
	}

	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	if c, _ := bola.call("POST", "/v1/me/referrals", map[string]string{"code": "AVNOPE22"}, nil); c != http.StatusNotFound {
		t.Errorf("unknown code: %d", c)
	}
	if c, e := bola.call("POST", "/v1/me/referrals", map[string]string{"code": strings.ToLower(code)}, nil); c != http.StatusOK ||
		e["joined_with"] != code || e["can_add_code"] != false {
		t.Fatalf("join: %d %v", c, e)
	}
	if c, _ := bola.call("POST", "/v1/me/referrals", map[string]string{"code": code}, nil); c != http.StatusConflict {
		t.Errorf("second join: %d", c)
	}
	if _, sum = ada.call("GET", "/v1/me/referrals", nil, nil); sum["invited"] != float64(1) || sum["earned"] != float64(0) {
		t.Fatalf("before verify: %v", sum)
	}

	// Verifying twice (BVN then NIN) pays once.
	if c, e := bola.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil); c != http.StatusOK {
		t.Fatalf("bvn: %d %v", c, e)
	}
	bola.call("POST", "/v1/me/kyc", kycBody("nin", "12345678901"), nil)
	if _, sum = ada.call("GET", "/v1/me/referrals", nil, nil); sum["rewarded"] != float64(1) || sum["earned"] != float64(500_00) {
		t.Fatalf("after verify: %v", sum)
	}
	if _, w := ada.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(500_00) {
		t.Errorf("balance = %v", w["balance"])
	}
	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["title"] != "₦500.00 referral reward" {
		t.Errorf("notification = %v", first)
	}
}

func TestSupportChatBotAndAgent(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")

	if c, a := ada.call("GET", "/v1/help/articles", nil, nil); c != http.StatusOK || len(a["articles"].([]any)) < 5 {
		t.Fatalf("articles: %d", c)
	}
	_, m := ada.call("POST", "/v1/support/messages", map[string]string{"body": "My transfer hasn't arrived"}, nil)
	msgs := m["messages"].([]any)
	if len(msgs) != 2 || !strings.HasPrefix(msgs[1].(map[string]any)["body"].(string), "My transfer hasn't arrived") {
		t.Fatalf("bot answer: %v", msgs)
	}
	_, m = ada.call("POST", "/v1/support/messages", map[string]string{"body": "let me speak to an agent"}, nil)
	if last := m["messages"].([]any)[3].(map[string]any); !strings.Contains(last["body"].(string), "support team") {
		t.Errorf("handoff: %v", last)
	}
	if c, _ := ada.call("POST", "/v1/support/messages", map[string]string{"body": "  "}, nil); c != http.StatusBadRequest {
		t.Errorf("empty: %d", c)
	}

	// Ada's user id is 1 in a fresh database.
	if c, _ := ada.call("POST", "/v1/ops/support/1/reply", map[string]string{"body": "Hi Ada, looking now."}, nil); c != http.StatusUnauthorized {
		t.Errorf("reply without ops key: %d", c)
	}
	if c, e := ada.call("POST", "/v1/ops/support/1/reply", map[string]string{"body": "Hi Ada, looking now."},
		map[string]string{"X-Ops-Key": opsKey, "X-Ops-Agent": "test-agent"}); c != http.StatusNoContent {
		t.Fatalf("reply: %d %v", c, e)
	}
	_, m = ada.call("GET", "/v1/support/messages", nil, nil)
	if last := m["messages"].([]any)[4].(map[string]any); last["sender"] != "agent" {
		t.Errorf("agent message: %v", last)
	}
	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["title"] != "Support replied" {
		t.Errorf("notification = %v", first)
	}
}

func TestAvoraTagsAndFreeInstantTransfers(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")

	if c, e := ada.call("PATCH", "/v1/me/profile", map[string]string{"name": "Ada  Obi", "tag": "@Ada_O"}, nil); c != http.StatusOK ||
		e["tag"] != "ada_o" || e["name"] != "Ada Obi" {
		t.Fatalf("profile: %d %v", c, e)
	}
	if c, _ := bola.call("PATCH", "/v1/me/profile", map[string]string{"tag": "ada_o"}, nil); c != http.StatusConflict {
		t.Errorf("taken tag: %d", c)
	}
	if c, _ := bola.call("PATCH", "/v1/me/profile", map[string]string{"tag": "support"}, nil); c != http.StatusConflict {
		t.Errorf("reserved tag: %d", c)
	}
	if c, _ := bola.call("PATCH", "/v1/me/profile", map[string]string{"tag": "9x"}, nil); c != http.StatusBadRequest {
		t.Errorf("bad tag: %d", c)
	}
	bola.call("PATCH", "/v1/me/profile", map[string]string{"name": "Bola", "tag": "bola"}, nil)

	if c, p := ada.call("GET", "/v1/p2p/find?q=%40BOLA", nil, nil); c != http.StatusOK || p["name"] != "Bola" || p["phone"] != "0802 *** 4567" {
		t.Fatalf("find by tag: %d %v", c, p)
	}
	if c, p := ada.call("GET", "/v1/p2p/find?q=0802+123+4567", nil, nil); c != http.StatusOK || p["tag"] != "bola" {
		t.Fatalf("find by phone: %d %v", c, p)
	}
	if c, _ := ada.call("GET", "/v1/p2p/find?q=%40nobody", nil, nil); c != http.StatusNotFound {
		t.Errorf("unknown: %d", c)
	}
	if c, _ := ada.call("GET", "/v1/p2p/find?q=%40ada_o", nil, nil); c != http.StatusBadRequest {
		t.Errorf("self: %d", c)
	}

	body := map[string]any{"to": "@bola", "amount": 5_000_00, "note": "Suya", "pin": "482915"}
	key := map[string]string{"Idempotency-Key": "p1"}
	c, tr := ada.call("POST", "/v1/p2p", body, key)
	if c != http.StatusOK || tr["direction"] != "out" {
		t.Fatalf("send: %d %v", c, tr)
	}
	if _, again := ada.call("POST", "/v1/p2p", body, key); again["id"] != tr["id"] {
		t.Errorf("retry sent twice: %v", again["id"])
	}
	body["amount"] = 1_000_000_00
	if c, _ := ada.call("POST", "/v1/p2p", body, map[string]string{"Idempotency-Key": "p2"}); c != http.StatusForbidden {
		t.Errorf("over the daily limit: %d", c)
	}
	body["amount"] = 20_000_00
	if c, _ := ada.call("POST", "/v1/p2p", body, map[string]string{"Idempotency-Key": "p3"}); c != http.StatusUnprocessableEntity {
		t.Errorf("not enough money: %d", c)
	}

	// Free and instant: Ada paid exactly ₦5,000 (her ₦20,000 credit had ₦50 EMTL), Bola has it already.
	if _, w := ada.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(14_950_00) {
		t.Errorf("ada balance = %v", w["balance"])
	}
	if _, w := bola.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(5_000_00) {
		t.Errorf("bola balance = %v", w["balance"])
	}
	_, st := bola.call("GET", "/v1/me/statement", nil, nil)
	if l := st["lines"].([]any)[0].(map[string]any); l["kind"] != "p2p_in" || l["description"] != "From Ada Obi (@ada_o)" {
		t.Errorf("bola's line = %v", l)
	}
	_, st = ada.call("GET", "/v1/me/statement", nil, nil)
	if l := st["lines"].([]any)[0].(map[string]any); l["kind"] != "p2p_out" || l["description"] != "To Bola (@bola)" {
		t.Errorf("ada's line = %v", l)
	}
	if c, got := bola.call("GET", "/v1/p2p/"+tr["id"].(string), nil, nil); c != http.StatusOK || got["direction"] != "in" || got["note"] != "Suya" {
		t.Errorf("bola's receipt: %d %v", c, got)
	}
	_, n := bola.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["body"] != "From Ada Obi (@ada_o): Suya" {
		t.Errorf("notification = %v", first)
	}
}

func TestInsightsAndBudgets(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)

	if code, _ := ada.call("PUT", "/v1/me/budgets/shoes", map[string]any{"amount": 1_000_00}, nil); code != http.StatusBadRequest {
		t.Errorf("unknown category: %d", code)
	}
	ada.call("PUT", "/v1/me/budgets/data", map[string]any{"amount": 1_800_00}, nil)
	ada.call("PUT", "/v1/me/budgets/tv", map[string]any{"amount": 5_000_00}, nil)
	code, b := ada.call("PUT", "/v1/me/budgets/all", map[string]any{"amount": 2_000_00}, nil)
	if code != http.StatusOK || len(b["budgets"].(map[string]any)) != 3 {
		t.Fatalf("budgets: %d %v", code, b)
	}

	pay := func(key string, body map[string]any) {
		t.Helper()
		body["pin"] = "482915"
		if code, p := ada.call("POST", "/v1/bills/payments", body, map[string]string{"Idempotency-Key": key}); code != http.StatusOK {
			t.Fatalf("pay %s: %d %v", key, code, p)
		}
	}
	pay("d", map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-2gb-7d", "customer": "08031234567"})
	pay("a", map[string]any{"biller_id": "glo-airtime", "customer": "08051234567", "amount": 1_000_00})
	pay("x", map[string]any{"biller_id": "glo-airtime", "customer": "08051234560", "amount": 500_00}) // declined

	code, m := ada.call("GET", "/v1/me/insights", nil, nil)
	if code != http.StatusOK {
		t.Fatalf("insights: %d %v", code, m)
	}
	// ₦20,000 in less ₦50 stamp duty, plus ₦60 (4% on MTN data) and ₦60 (6% on Glo airtime) cashback.
	if m["money_in"] != float64(20_070_00) || m["money_out"] != float64(2_500_00) || m["cashback"] != float64(120_00) ||
		m["budget"] != float64(2_000_00) {
		t.Fatalf("totals: %v", m)
	}
	cats := m["categories"].([]any)
	got := []string{}
	for _, c := range cats {
		c := c.(map[string]any)
		got = append(got, fmt.Sprintf("%s %v/%v ×%v", c["category"], c["amount"], c["budget"], c["count"]))
	}
	if want := []string{"data 150000/180000 ×1", "airtime 100000/0 ×2", "tv 0/500000 ×0"}; !slices.Equal(got, want) {
		t.Fatalf("categories = %v, want %v", got, want)
	}
	if code, _ := ada.call("GET", "/v1/me/insights?month=October", nil, nil); code != http.StatusBadRequest {
		t.Errorf("bad month: %d", code)
	}

	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	titles := map[string]int{}
	for _, x := range n["notifications"].([]any) {
		titles[x.(map[string]any)["title"].(string)]++
	}
	if titles["80% of your data budget used"] != 1 || titles["You've reached your monthly budget"] != 1 {
		t.Fatalf("notifications = %v", titles)
	}
}

func TestCardsAndRoundUps(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)

	_, pot := ada.call("POST", "/v1/savings", map[string]any{"kind": "goal", "name": "Change jar"}, map[string]string{"Idempotency-Key": "pot"})
	if code, ru := ada.call("PUT", "/v1/me/roundup", map[string]any{"pot_id": pot["id"], "step": 100_00}, nil); code != http.StatusOK || ru["pot_id"] != pot["id"] {
		t.Fatalf("round-up: %d %v", code, ru)
	}

	code, c := ada.call("POST", "/v1/cards", map[string]any{"name": "Online"}, nil)
	if code != http.StatusOK || c["status"] != "active" {
		t.Fatalf("create card: %d %v", code, c)
	}
	id := c["id"].(string)
	if code, _ := ada.call("POST", "/v1/cards/"+id+"/details", map[string]any{"pin": "000001"}, nil); code != http.StatusUnauthorized {
		t.Errorf("details with a wrong PIN: %d", code)
	}
	if code, d := ada.call("POST", "/v1/cards/"+id+"/details", map[string]any{"pin": "482915"}, nil); code != http.StatusOK || len(d["number"].(string)) != 16 {
		t.Errorf("details: %d %v", code, d)
	}

	charge := func(key string, amount int64) map[string]any {
		t.Helper()
		_, p := ada.call("POST", "/v1/sandbox/cards/"+id+"/charge", map[string]any{"merchant": "Jumia", "amount": amount},
			map[string]string{"Idempotency-Key": key})
		return p
	}
	if p := charge("c1", 2_450_00); p["status"] != "approved" {
		t.Fatalf("charge: %v", p)
	}
	ada.call("POST", "/v1/cards/"+id+"/freeze", map[string]any{"frozen": true}, nil)
	if p := charge("c2", 1_000_00); p["status"] != "declined" {
		t.Fatalf("frozen charge: %v", p)
	}

	// ₦2,450 rounds up to ₦2,500, so ₦50 goes to the jar.
	_, w := ada.call("GET", "/v1/me/wallet", nil, nil)
	if w["balance"] != float64(20_000_00-50_00-2_450_00-50_00) {
		t.Errorf("balance = %v", w["balance"])
	}
	_, pots := ada.call("GET", "/v1/savings", nil, nil)
	if b := pots["pots"].([]any)[0].(map[string]any)["balance"]; b != float64(50_00) {
		t.Errorf("jar = %v", b)
	}
	_, m := ada.call("GET", "/v1/me/insights", nil, nil)
	cat := m["categories"].([]any)[0].(map[string]any)
	if cat["category"] != "cards" || cat["amount"] != float64(2_450_00) || m["saved"] != float64(50_00) {
		t.Errorf("insights: %v", m)
	}

	other := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	other.signIn("08099999999", "570264")
	if code, _ := other.call("POST", "/v1/cards/"+id+"/freeze", map[string]any{"frozen": false}, nil); code != http.StatusNotFound {
		t.Errorf("someone else's card: %d", code)
	}
	if code, _ := ada.call("POST", "/v1/cards/"+id+"/terminate", map[string]any{"pin": "482915"}, nil); code != http.StatusNoContent {
		t.Errorf("terminate: %d", code)
	}
	if _, list := ada.call("GET", "/v1/cards", nil, nil); len(list["cards"].([]any)) != 0 || list["max"] != float64(3) {
		t.Errorf("cards after terminate: %v", list)
	}
}

func TestScheduledPayments(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	bola.call("PATCH", "/v1/me/profile", map[string]string{"name": "Bola", "tag": "bola"}, nil)

	create := func(body map[string]any) (int, map[string]any) {
		t.Helper()
		body["pin"] = "482915"
		return ada.call("POST", "/v1/schedules", body, nil)
	}
	if code, _ := create(map[string]any{"kind": "avora", "name": "Rent", "amount": 1_000_00, "frequency": "yearly",
		"target": map[string]any{"to": "@bola"}}); code != http.StatusBadRequest {
		t.Errorf("bad frequency: %d", code)
	}
	if code, _ := create(map[string]any{"kind": "avora", "name": "Rent", "amount": 1_000_00, "frequency": "weekly",
		"target": map[string]any{"to": "@nobody"}}); code != http.StatusNotFound {
		t.Errorf("unknown payee: %d", code)
	}
	if code, _ := create(map[string]any{"kind": "transfer", "name": "Mum", "amount": 1_000_00, "frequency": "monthly",
		"target": map[string]any{"bank_code": "058", "account_number": "0123456788"}}); code != http.StatusNotFound {
		t.Errorf("unknown account: %d", code)
	}

	code, pocket := create(map[string]any{"kind": "avora", "name": "Pocket money", "amount": 3_000_00, "frequency": "weekly",
		"target": map[string]any{"to": "@BOLA"}})
	if code != http.StatusOK || pocket["status"] != "active" || pocket["target"].(map[string]any)["to"] != "@bola" ||
		pocket["target"].(map[string]any)["account_name"] != "Bola" {
		t.Fatalf("create: %d %v", code, pocket)
	}
	run := func(id string) map[string]any {
		t.Helper()
		code, sc := ada.call("POST", "/v1/sandbox/schedules/"+id+"/run", nil, nil)
		if code != http.StatusOK {
			t.Fatalf("run: %d %v", code, sc)
		}
		return sc
	}
	sc := run(pocket["id"].(string))
	if sc["last_ok"] != true || sc["runs"] != float64(1) || sc["next_run"] == pocket["next_run"] {
		t.Errorf("after a run: %v", sc)
	}
	if _, w := bola.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(3_000_00) {
		t.Errorf("bola balance = %v", w["balance"])
	}
	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["kind"] != "schedule" ||
		first["title"] != "Scheduled: ₦3,000.00 for Pocket money" {
		t.Errorf("notification = %v", first)
	}

	_, pot := ada.call("POST", "/v1/savings", map[string]any{"kind": "goal", "name": "Laptop"}, map[string]string{"Idempotency-Key": "pot"})
	code, save := create(map[string]any{"kind": "savings", "name": "Laptop", "amount": 2_000_00, "frequency": "daily",
		"target": map[string]any{"pot_id": pot["id"]}})
	if code != http.StatusOK {
		t.Fatalf("savings schedule: %d %v", code, save)
	}
	if sc := run(save["id"].(string)); sc["last_ok"] != true {
		t.Errorf("save: %v", sc)
	}

	// The balance is now ₦14,950: too little for ₦40,000, which is also under the ₦50,000 limit.
	_, big := create(map[string]any{"kind": "avora", "name": "Car", "amount": 40_000_00, "frequency": "once",
		"target": map[string]any{"to": "@bola"}})
	if sc := run(big["id"].(string)); sc["last_ok"] != false || sc["last_message"] != "Your balance was too low." || sc["status"] != "done" {
		t.Errorf("short: %v", sc)
	}
	_, n = ada.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["title"] != "Car didn't go" {
		t.Errorf("failure notification = %v", first)
	}
	credit(t, srv, "S2", "9000000001", 60_000_00)
	_, huge := create(map[string]any{"kind": "transfer", "name": "Landlord", "amount": 49_000_00, "frequency": "monthly",
		"target": map[string]any{"bank_code": "058", "account_number": "0123456781"}})
	if sc := run(huge["id"].(string)); sc["last_ok"] != false || !strings.HasPrefix(sc["last_message"].(string), "Tier 1 accounts") {
		t.Errorf("over the limit: %v", sc)
	}

	id := pocket["id"].(string)
	if code, sc := ada.call("POST", "/v1/schedules/"+id+"/pause", map[string]any{"paused": true}, nil); code != http.StatusOK || sc["status"] != "paused" {
		t.Errorf("pause: %d %v", code, sc)
	}
	if code, _ := ada.call("POST", "/v1/sandbox/schedules/"+id+"/run", nil, nil); code == http.StatusOK {
		t.Errorf("ran a paused schedule")
	}
	if code, _ := bola.call("DELETE", "/v1/schedules/"+id, nil, nil); code != http.StatusNotFound {
		t.Errorf("someone else's schedule: %d", code)
	}
	if code, _ := ada.call("DELETE", "/v1/schedules/"+id, nil, nil); code != http.StatusNoContent {
		t.Errorf("cancel: %d", code)
	}
	if _, list := ada.call("GET", "/v1/schedules", nil, nil); len(list["schedules"].([]any)) != 3 {
		t.Errorf("list = %v", list)
	}
}

func TestSplitBills(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	ada.call("PATCH", "/v1/me/profile", map[string]string{"name": "Ada", "tag": "ada"}, nil)
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	credit(t, srv, "S1", "9000000002", 10_000_00)
	bola.call("PATCH", "/v1/me/profile", map[string]string{"name": "Bola", "tag": "bola"}, nil)
	chidi := &client{t: t, srv: srv, sms: sms, device: "chidi-phone"}
	chidi.signIn("08051234567", "604817")
	chidi.call("PATCH", "/v1/me/profile", map[string]string{"name": "Chidi", "tag": "chidi"}, nil)

	split := func(people ...map[string]any) (int, map[string]any) {
		return ada.call("POST", "/v1/splits", map[string]any{"title": "Dinner", "total": 9_000_00, "people": people}, nil)
	}
	if code, _ := split(map[string]any{"to": "@bola", "amount": 6_000_00}, map[string]any{"to": "@chidi", "amount": 6_000_00}); code != http.StatusBadRequest {
		t.Errorf("shares over the total: %d", code)
	}
	if code, _ := split(map[string]any{"to": "@bola", "amount": 1_000_00}, map[string]any{"to": "@bola", "amount": 1_000_00}); code != http.StatusBadRequest {
		t.Errorf("asked twice: %d", code)
	}
	code, sp := split(map[string]any{"to": "@bola", "amount": 3_000_00}, map[string]any{"to": "0805 123 4567", "amount": 3_000_00})
	if code != http.StatusOK || len(sp["shares"].([]any)) != 2 || sp["mine"] != true {
		t.Fatalf("split: %d %v", code, sp)
	}
	id := sp["id"].(string)

	_, n := bola.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["kind"] != "split" || first["ref"] != id {
		t.Errorf("bola's notification = %v", first)
	}
	if code, _ := bola.call("POST", "/v1/splits/"+id+"/pay", map[string]any{"pin": "000001"}, nil); code != http.StatusUnauthorized {
		t.Errorf("wrong PIN: %d", code)
	}
	code, paid := bola.call("POST", "/v1/splits/"+id+"/pay", map[string]any{"pin": "593816"}, nil)
	if code != http.StatusOK || paid["collected"] != float64(3_000_00) || paid["mine"] != false {
		t.Fatalf("pay: %d %v", code, paid)
	}
	if code, _ := bola.call("POST", "/v1/splits/"+id+"/pay", map[string]any{"pin": "593816"}, nil); code != http.StatusConflict {
		t.Errorf("paid twice: %d", code)
	}
	if code, _ := chidi.call("POST", "/v1/splits/"+id+"/decline", nil, nil); code != http.StatusOK {
		t.Errorf("decline: %d", code)
	}
	if _, w := ada.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(3_000_00) {
		t.Errorf("ada balance = %v", w["balance"])
	}
	_, n = ada.call("GET", "/v1/me/notifications", nil, nil)
	var titles []string
	for _, x := range n["notifications"].([]any) {
		if m := x.(map[string]any); m["kind"] == "split" {
			titles = append(titles, m["title"].(string))
		}
	}
	if len(titles) != 2 {
		t.Errorf("ada's split notifications = %v", titles)
	}
	_, got := ada.call("GET", "/v1/splits/"+id, nil, nil)
	statuses := map[string]any{}
	for _, x := range got["shares"].([]any) {
		m := x.(map[string]any)
		statuses[m["tag"].(string)] = m["status"]
	}
	if statuses["bola"] != "paid" || statuses["chidi"] != "declined" {
		t.Errorf("shares = %v", statuses)
	}
	if _, list := chidi.call("GET", "/v1/splits", nil, nil); len(list["splits"].([]any)) != 1 {
		t.Errorf("chidi's list = %v", list)
	}

	other := &client{t: t, srv: srv, sms: sms, device: "dayo-phone"}
	other.signIn("08099999999", "570264")
	if code, _ := other.call("GET", "/v1/splits/"+id, nil, nil); code != http.StatusNotFound {
		t.Errorf("outsider: %d", code)
	}
}

func TestSavingsCircles(t *testing.T) {
	srv, sms, s := newAPI(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	ada.call("PATCH", "/v1/me/profile", map[string]string{"name": "Ada", "tag": "ada"}, nil)
	credit(t, srv, "S1", "9000000001", 20_000_00)
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	bola.call("PATCH", "/v1/me/profile", map[string]string{"name": "Bola", "tag": "bola"}, nil)
	credit(t, srv, "S2", "9000000002", 20_000_00)
	chidi := &client{t: t, srv: srv, sms: sms, device: "chidi-phone"}
	chidi.signIn("08051234567", "604817")
	chidi.call("PATCH", "/v1/me/profile", map[string]string{"name": "Chidi", "tag": "chidi"}, nil)
	dayo := &client{t: t, srv: srv, sms: sms, device: "dayo-phone"}
	dayo.signIn("08061234567", "715928")
	dayo.call("PATCH", "/v1/me/profile", map[string]string{"name": "Dayo", "tag": "dayo"}, nil)

	create := func(amount int64, people ...string) (int, map[string]any) {
		return ada.call("POST", "/v1/circles", map[string]any{"name": "Office ajo", "amount": amount,
			"frequency": "weekly", "people": people}, nil)
	}
	if code, _ := create(100_00, "@bola"); code != http.StatusBadRequest {
		t.Errorf("under the minimum: %d", code)
	}
	if code, _ := create(5_000_00, "@bola", "@bola"); code != http.StatusBadRequest {
		t.Errorf("invited twice: %d", code)
	}
	code, c := create(5_000_00, "@bola", "@chidi", "@dayo")
	if code != http.StatusOK || c["status"] != "forming" || len(c["members"].([]any)) != 4 || c["my_turn"] != float64(1) {
		t.Fatalf("create: %d %v", code, c)
	}
	id := c["id"].(string)

	if code, _ := ada.call("POST", "/v1/circles/"+id+"/start", nil, nil); code != http.StatusConflict {
		t.Errorf("start with nobody joined: %d", code)
	}
	if code, _ := bola.call("POST", "/v1/circles/"+id+"/join", map[string]any{"pin": "000001"}, nil); code != http.StatusUnauthorized {
		t.Errorf("join with a wrong PIN: %d", code)
	}
	if code, _ := bola.call("POST", "/v1/circles/"+id+"/join", map[string]any{"pin": "593816"}, nil); code != http.StatusOK {
		t.Fatalf("bola joins: %d", code)
	}
	// Chidi turns on autopay but has no money; Dayo never answers.
	if code, _ := chidi.call("POST", "/v1/circles/"+id+"/join", map[string]any{"pin": "604817", "autopay": true}, nil); code != http.StatusOK {
		t.Fatalf("chidi joins: %d", code)
	}
	if code, _ := bola.call("POST", "/v1/circles/"+id+"/start", nil, nil); code != http.StatusConflict {
		t.Errorf("a member starts it: %d", code)
	}
	code, c = ada.call("POST", "/v1/circles/"+id+"/start", nil, nil)
	if code != http.StatusOK || c["status"] != "active" || c["round"] != float64(1) || c["rounds"] != float64(3) ||
		c["pot"] != float64(15_000_00) || c["payout_to"] != "Ada (@ada)" {
		t.Fatalf("start: %d %v", code, c)
	}
	if code, _ := dayo.call("GET", "/v1/circles/"+id, nil, nil); code != http.StatusOK {
		t.Errorf("dayo can still see it: %d", code)
	}
	if code, _ := dayo.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "715928"}, nil); code != http.StatusForbidden {
		t.Errorf("dayo pays without joining: %d", code)
	}

	// Round 1 is due now. Chidi's autopay fails once, and isn't retried.
	if n, err := s.RunCircleAutopays(context.Background()); err != nil || n != 1 {
		t.Fatalf("autopay: %d %v", n, err)
	}
	if n, _ := s.RunCircleAutopays(context.Background()); n != 0 {
		t.Errorf("autopay retried in the same round: %d", n)
	}
	_, n := chidi.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); first["kind"] != "circle" ||
		!strings.Contains(first["body"].(string), "too low") {
		t.Errorf("chidi's notification = %v", first)
	}

	if code, c := ada.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "482915"}, nil); code != http.StatusOK ||
		c["collected"] != float64(5_000_00) {
		t.Fatalf("ada pays: %d %v", code, c)
	}
	if code, _ := ada.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "482915"}, nil); code != http.StatusConflict {
		t.Errorf("ada pays twice: %d", code)
	}
	bola.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "593816"}, nil)
	if code, _ := chidi.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "604817"}, nil); code != http.StatusUnprocessableEntity {
		t.Errorf("chidi pays with no money: %d", code)
	}
	credit(t, srv, "S3", "9000000003", 20_000_00)
	code, c = chidi.call("POST", "/v1/circles/"+id+"/pay", map[string]any{"pin": "604817"}, nil)
	if code != http.StatusOK || c["round"] != float64(2) || c["paid_out"] != float64(15_000_00) || c["payout_to"] != "Bola (@bola)" {
		t.Fatalf("round 1 pays out: %d %v", code, c)
	}
	// Ada had 20,000 less the ₦50 levy, put in 5,000 and took 15,000.
	if _, w := ada.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(29_950_00) {
		t.Errorf("ada balance = %v", w["balance"])
	}
	_, m := ada.call("GET", "/v1/me/insights", nil, nil)
	if m["saved"] != float64(-10_000_00) || m["money_out"] != float64(0) {
		t.Errorf("insights count the circle as saving: saved %v, out %v", m["saved"], m["money_out"])
	}
	if code, list := bola.call("GET", "/v1/circles", nil, nil); code != http.StatusOK || len(list["circles"].([]any)) != 1 {
		t.Errorf("bola's circles: %d %v", code, list)
	}
	if code := ada.callStatus("POST", "/v1/circles/"+id+"/cancel"); code != http.StatusConflict {
		t.Errorf("cancel an active circle: %d", code)
	}
}

func (c *client) callStatus(method, path string) int {
	c.t.Helper()
	code, _ := c.call(method, path, nil, nil)
	return code
}

func TestSpendAndSaveAndEarnings(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)
	_, pot := ada.call("POST", "/v1/savings", map[string]any{"kind": "goal", "name": "Rent"},
		map[string]string{"Idempotency-Key": "pot-1"})

	if code, _ := ada.call("PUT", "/v1/me/roundup", map[string]any{"pot_id": pot["id"], "step": 0, "percent": 0}, nil); code != http.StatusBadRequest {
		t.Errorf("neither: %d", code)
	}
	if code, _ := ada.call("PUT", "/v1/me/roundup", map[string]any{"pot_id": pot["id"], "percent": 11}, nil); code != http.StatusBadRequest {
		t.Errorf("over 10%%: %d", code)
	}
	code, ru := ada.call("PUT", "/v1/me/roundup", map[string]any{"pot_id": pot["id"], "step": 0, "percent": 5}, nil)
	if code != http.StatusOK || ru["percent"] != float64(5) || ru["step"] != float64(0) {
		t.Fatalf("spend & save: %d %v", code, ru)
	}
	// ₦1,000 of MTN airtime earns ₦40 cashback and saves ₦50.
	code, pay := ada.call("POST", "/v1/bills/payments", map[string]any{"biller_id": "mtn-airtime", "customer": "08031234567",
		"amount": 1_000_00, "pin": "482915"}, map[string]string{"Idempotency-Key": "bill-1"})
	if code != http.StatusOK {
		t.Fatalf("airtime: %d %v", code, pay)
	}
	_, list := ada.call("GET", "/v1/savings", nil, nil)
	if got := list["pots"].([]any)[0].(map[string]any)["balance"]; got != float64(50_00) {
		t.Errorf("pot after spend & save = %v", got)
	}
	code, e := ada.call("GET", "/v1/me/earnings", nil, nil)
	if code != http.StatusOK || e["today"] != float64(40_00) || e["month"] != float64(40_00) ||
		e["by_source"].(map[string]any)["cashback"] != float64(40_00) {
		t.Errorf("earnings: %d %v", code, e)
	}
}

func TestReportWrongAccountAndScam(t *testing.T) {
	srv, sms := newServer(t)
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 20_000_00)
	_, tr := ada.call("POST", "/v1/transfers", map[string]any{"bank_code": "058", "account_number": "0123456781",
		"amount": 5_000_00, "pin": "482915"}, map[string]string{"Idempotency-Key": "t-1"})
	code, d := ada.call("POST", "/v1/disputes", map[string]any{"ref": tr["id"], "reason": "wrong_account"}, nil)
	if code != http.StatusOK || d["reason"] != "wrong_account" {
		t.Fatalf("wrong account: %d %v", code, d)
	}
	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	if first := n["notifications"].([]any)[0].(map[string]any); !strings.Contains(first["body"].(string), "receiving bank") {
		t.Errorf("notification = %v", first)
	}
}

func TestRewards(t *testing.T) {
	srv, sms, s := newAPI(t)
	now := time.Date(2026, 12, 7, 9, 0, 0, 0, time.UTC)
	s.Rewards.Now = func() time.Time { return now }
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	credit(t, srv, "S1", "9000000001", 5_000_00)
	balance := func() float64 {
		_, w := ada.call("GET", "/v1/me/wallet", nil, nil)
		return w["balance"].(float64)
	}

	// Seven days in a row: ₦100 cash, then a ₦200 data voucher on day 7.
	for day := 1; day <= 7; day++ {
		code, r := ada.call("POST", "/v1/rewards/checkin", nil, nil)
		if code != http.StatusOK || r["streak"] != float64(day) || r["checked_in_today"] != true {
			t.Fatalf("day %d: %d %v", day, code, r)
		}
		if code, _ := ada.call("POST", "/v1/rewards/checkin", nil, nil); code != http.StatusConflict {
			t.Fatalf("twice on day %d: %d", day, code)
		}
		now = now.AddDate(0, 0, 1)
	}
	if got := balance(); got != float64(5_000_00+100_00) {
		t.Errorf("balance after a week = %v", got)
	}
	// The streak starts again after day 7, and after a missed day.
	if _, r := ada.call("POST", "/v1/rewards/checkin", nil, nil); r["streak"] != float64(1) {
		t.Errorf("day 8: %v", r)
	}
	now = now.AddDate(0, 0, 2)
	if _, r := ada.call("GET", "/v1/rewards", nil, nil); r["streak"] != float64(0) || r["checked_in_today"] != false {
		t.Errorf("after a gap: %v", r)
	}

	// Tasks: the welcome voucher is ready, the first bill isn't done yet.
	if code, _ := ada.call("POST", "/v1/rewards/tasks/first_bill/claim", nil, nil); code != http.StatusConflict {
		t.Errorf("claim undone task: %d", code)
	}
	if code, _ := ada.call("POST", "/v1/rewards/tasks/nope/claim", nil, nil); code != http.StatusNotFound {
		t.Errorf("unknown task: %d", code)
	}
	code, r := ada.call("POST", "/v1/rewards/tasks/welcome/claim", nil, nil)
	if code != http.StatusOK || r["prize"].(map[string]any)["voucher"] != float64(100_00) {
		t.Fatalf("welcome: %d %v", code, r)
	}
	if code, _ := ada.call("POST", "/v1/rewards/tasks/welcome/claim", nil, nil); code != http.StatusConflict {
		t.Errorf("claim twice: %d", code)
	}
	vouchers := r["vouchers"].([]any)
	if len(vouchers) != 2 {
		t.Fatalf("vouchers: %v", vouchers)
	}
	// Soonest to expire first: the day-7 voucher, ₦200 off data of ₦1,000 or more.
	week := vouchers[0].(map[string]any)
	if week["amount"] != float64(200_00) || week["category"] != "data" || week["min_spend"] != float64(1_000_00) {
		t.Fatalf("week voucher: %v", week)
	}

	pay := func(key string, body map[string]any) (int, map[string]any) {
		body["pin"] = "482915"
		return ada.call("POST", "/v1/bills/payments", body, map[string]string{"Idempotency-Key": key})
	}
	// Wrong category, and under the minimum spend.
	if code, e := pay("v1", map[string]any{"biller_id": "mtn-airtime", "customer": "08031234567", "amount": 1_000_00,
		"voucher_id": week["id"]}); code != http.StatusUnprocessableEntity || e["error"].(map[string]any)["code"] != "voucher" {
		t.Errorf("airtime with a data voucher: %d %v", code, e)
	}
	if code, _ := pay("v2", map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-1gb-1d", "customer": "08031234567",
		"voucher_id": week["id"]}); code != http.StatusUnprocessableEntity {
		t.Errorf("under minimum spend: %d", code)
	}

	// A declined bill gives the voucher back.
	before := balance()
	code, p := pay("v3", map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-2gb-7d", "customer": "08031234560",
		"voucher_id": week["id"]})
	if code != http.StatusOK || p["status"] != "refunded" {
		t.Fatalf("declined: %d %v", code, p)
	}
	if got := balance(); got != before {
		t.Errorf("balance after refund = %v, want %v", got, before)
	}
	// ₦1,500 of data costs ₦1,300 with the voucher, and cashback is still 4% of ₦1,500.
	code, p = pay("v4", map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-2gb-7d", "customer": "08031234567",
		"voucher_id": week["id"]})
	if code != http.StatusOK || p["status"] != "success" || p["voucher_amount"] != float64(200_00) || p["cashback"] != float64(60_00) {
		t.Fatalf("with voucher: %d %v", code, p)
	}
	if got := balance(); got != before-1_300_00+60_00 {
		t.Errorf("balance with voucher = %v, want %v", got, before-1_300_00+60_00)
	}
	if code, _ := pay("v5", map[string]any{"biller_id": "mtn-data", "plan_code": "mtn-2gb-7d", "customer": "08031234567",
		"voucher_id": week["id"]}); code != http.StatusUnprocessableEntity {
		t.Errorf("voucher used twice: %d", code)
	}

	// Rewards this month: ₦110 of check-in cash and the ₦200 voucher.
	_, r = ada.call("GET", "/v1/rewards", nil, nil)
	if r["rewards_month"] != float64(110_00+200_00) || len(r["vouchers"].([]any)) != 1 || r["cashback_month"] != float64(60_00) {
		t.Errorf("summary: %v", r)
	}
	if _, e := ada.call("GET", "/v1/me/earnings", nil, nil); e["by_source"].(map[string]any)["rewards"] != float64(310_00) {
		t.Errorf("earnings: %v", e)
	}
	if code, r = ada.call("POST", "/v1/rewards/tasks/first_bill/claim", nil, nil); code != http.StatusOK {
		t.Errorf("first bill: %d %v", code, r)
	}

	// The books still balance, and the budget paid out what the wallet got.
	var sum, budget int64
	s.DB.QueryRow(context.Background(), `select coalesce(sum(amount), 0) from entries`).Scan(&sum)
	s.DB.QueryRow(context.Background(), `select balance from accounts where code = 'system:rewards'`).Scan(&budget)
	if sum != 0 {
		t.Errorf("entries sum to %d", sum)
	}
	if budget != 110_00+200_00 && budget != -(110_00+200_00) {
		t.Errorf("rewards account = %d", budget)
	}
}

func kycBody(kind, number string) map[string]any {
	return map[string]any{"type": kind, "number": number, "date_of_birth": "1990-01-01", "consent": true}
}
