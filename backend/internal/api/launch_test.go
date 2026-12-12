package api_test

import (
	"avora/backend/internal/kyc"
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"avora/backend/internal/api"
)

var ops = map[string]string{"X-Ops-Key": opsKey, "X-Ops-Agent": "test-agent"}

func errCode(m map[string]any) string {
	e, _ := m["error"].(map[string]any)
	c, _ := e["code"].(string)
	return c
}

func TestSettingsChangeRewardsAndCashback(t *testing.T) {
	srv, sms := newServer(t)
	op := &client{t: t, srv: srv}
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")

	code, all := op.call("GET", "/v1/ops/settings", nil, ops)
	if code != http.StatusOK {
		t.Fatalf("list: %d %v", code, all)
	}
	var keys []string
	for _, s := range all["settings"].([]any) {
		keys = append(keys, s.(map[string]any)["key"].(string))
	}
	if strings.Join(keys, ",") != "cashback,kyc_tiers,referrals,rewards" {
		t.Errorf("keys = %v", keys)
	}
	if code, _ := op.call("GET", "/v1/ops/settings", nil, map[string]string{"X-Ops-Key": opsKey}); code != http.StatusBadRequest {
		t.Errorf("no agent: %d", code)
	}

	put := func(key string, value any, reason string) (int, map[string]any) {
		return op.call("PUT", "/v1/ops/settings/"+key, map[string]any{"value": value, "reason": reason}, ops)
	}
	prizes := []map[string]any{{"cash": 50_00}, {"cash": 10_00}, {"cash": 10_00}, {"cash": 10_00}, {"cash": 10_00}, {"cash": 10_00},
		{"voucher": 200_00, "category": "data", "min_spend": 1_000_00}}
	rewards := map[string]any{"enabled": true, "checkin_prizes": prizes, "voucher_days": 7}
	if code, e := put("rewards", rewards, ""); code != http.StatusBadRequest {
		t.Errorf("no reason: %d %v", code, e)
	}
	prizes[0]["cash"] = 2_000_000_00
	if code, e := put("rewards", rewards, "typo"); code != http.StatusBadRequest || !strings.Contains(e["error"].(map[string]any)["message"].(string), "at most") {
		t.Errorf("huge prize: %d %v", code, e)
	}
	if code, e := put("rewards", map[string]any{"enabled": true, "bonus": 1}, "x"); code != http.StatusBadRequest {
		t.Errorf("unknown field: %d %v", code, e)
	}
	if code, _ := put("nope", map[string]any{}, "x"); code != http.StatusNotFound {
		t.Errorf("unknown key: %d", code)
	}
	prizes[0]["cash"] = 50_00
	code, st := put("rewards", rewards, "Launch budget agreed with marketing")
	if code != http.StatusOK || st["custom"] != true || st["updated_by"] != "test-agent" {
		t.Fatalf("put rewards: %d %v", code, st)
	}
	// Fields left out keep their defaults.
	if v := st["value"].(map[string]any); v["task_prizes"] == nil || v["voucher_days"] != float64(7) {
		t.Errorf("value = %v", v)
	}

	code, r := ada.call("POST", "/v1/rewards/checkin", nil, nil)
	if code != http.StatusOK || r["prize"].(map[string]any)["cash"] != float64(50_00) {
		t.Fatalf("checkin: %d %v", code, r)
	}

	// A spent budget pauses prizes and says so.
	rewards["monthly_budget"] = 50_00
	if code, _ := put("rewards", rewards, "Budget cut"); code != http.StatusOK {
		t.Fatal("budget")
	}
	if _, r := ada.call("GET", "/v1/rewards", nil, nil); r["paused"] != true {
		t.Errorf("paused = %v", r["paused"])
	}
	if code, e := ada.call("POST", "/v1/rewards/tasks/tag/claim", nil, nil); code != http.StatusConflict ||
		(errCode(e) != "task_not_done" && errCode(e) != "rewards_paused") {
		t.Errorf("claim while paused: %d %v", code, e)
	}

	// Cashback rates by biller.
	if code, e := put("cashback", map[string]any{"enabled": true, "max_per_payment": 300_00, "rates": map[string]int{"mtn-airtime": 5_000}}, "x"); code != http.StatusBadRequest {
		t.Errorf("50%% cashback: %d %v", code, e)
	}
	if code, _ := put("cashback", map[string]any{"enabled": true, "max_per_payment": 300_00, "rates": map[string]int{"mtn-airtime": 0}},
		"MTN commission cut"); code != http.StatusOK {
		t.Fatal("cashback")
	}
	_, b := ada.call("GET", "/v1/bills/billers", nil, nil)
	for _, x := range b["billers"].([]any) {
		bl := x.(map[string]any)
		if bl["id"] == "mtn-airtime" && bl["cashback_bps"] != float64(0) {
			t.Errorf("mtn airtime = %v", bl["cashback_bps"])
		}
		if bl["id"] == "glo-airtime" && bl["cashback_bps"] != float64(600) {
			t.Errorf("glo airtime = %v", bl["cashback_bps"])
		}
	}

	_, h := op.call("GET", "/v1/ops/settings/rewards/history", nil, ops)
	if hs := h["history"].([]any); len(hs) != 2 || hs[0].(map[string]any)["reason"] != "Budget cut" {
		t.Errorf("history = %v", h)
	}
}

func TestKYCOnboarding(t *testing.T) {
	srv, sms := newServer(t)
	op := &client{t: t, srv: srv}
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	chidi := &client{t: t, srv: srv, sms: sms, device: "chidi-phone"}
	chidi.signIn("08051234567", "384756")

	// A name that looks like staff is refused before and after KYC.
	if code, _ := ada.call("PATCH", "/v1/me/profile", map[string]string{"name": "Avora Support"}, nil); code != http.StatusBadRequest {
		t.Errorf("staff name: %d", code)
	}
	body := kycBody("bvn", "22212345678")
	body["consent"] = false
	if code, _ := ada.call("POST", "/v1/me/kyc", body, nil); code != http.StatusBadRequest {
		t.Errorf("no consent: %d", code)
	}
	body = kycBody("bvn", "22212345678")
	body["date_of_birth"] = "1991-01-01"
	if code, e := ada.call("POST", "/v1/me/kyc", body, nil); code != http.StatusUnprocessableEntity || errCode(e) != "kyc_mismatch" {
		t.Errorf("wrong birthday: %d %v", code, e)
	}
	code, st := ada.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil)
	if code != http.StatusOK || st["tier"] != float64(2) || st["legal_name"] != "Sandbox Customer" || st["tries_left"] != float64(4) {
		t.Fatalf("bvn: %d %v", code, st)
	}
	if next := st["next"].(map[string]any); next["tier"] != float64(3) || next["needs"] != "BVN and NIN" {
		t.Errorf("next = %v", next)
	}
	// The verified name is the account name and can't be changed.
	if _, p := ada.call("GET", "/v1/me/profile", nil, nil); p["name"] != "Sandbox Customer" {
		t.Errorf("profile = %v", p)
	}
	if code, e := ada.call("PATCH", "/v1/me/profile", map[string]string{"name": "Someone Else"}, nil); code != http.StatusConflict || errCode(e) != "name_locked" {
		t.Errorf("rename: %d %v", code, e)
	}
	if code, _ := ada.call("PATCH", "/v1/me/profile", map[string]string{"tag": "ada"}, nil); code != http.StatusOK {
		t.Errorf("tag still works: %d", code)
	}

	// One BVN, one account.
	if code, e := bola.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil); code != http.StatusConflict || errCode(e) != "kyc_duplicate" {
		t.Errorf("duplicate: %d %v", code, e)
	}
	// Failed tries run out for the day.
	for range 4 {
		bola.call("POST", "/v1/me/kyc", kycBody("nin", "11111111110"), nil)
	}
	if code, e := bola.call("POST", "/v1/me/kyc", kycBody("nin", "11111111112"), nil); code != http.StatusTooManyRequests {
		t.Errorf("too many: %d %v", code, e)
	}

	// A screening hit goes to compliance instead of raising the tier.
	code, st = chidi.call("POST", "/v1/me/kyc", kycBody("bvn", "33312345677"), nil)
	if code != http.StatusOK || st["tier"] != float64(1) || st["review"] != "review" {
		t.Fatalf("screening hit: %d %v", code, st)
	}
	if code, e := chidi.call("POST", "/v1/me/kyc", kycBody("nin", "12345678901"), nil); code != http.StatusConflict || errCode(e) != "kyc_review" {
		t.Errorf("verify in review: %d %v", code, e)
	}
	_, rv := op.call("GET", "/v1/ops/kyc/reviews", nil, ops)
	reviews := rv["reviews"].([]any)
	if len(reviews) != 1 || reviews[0].(map[string]any)["legal_name"] != "Watch Listed" {
		t.Fatalf("reviews = %v", rv)
	}
	id := int(reviews[0].(map[string]any)["user_id"].(float64))
	path := "/v1/ops/kyc/" + itoa(id) + "/review"
	if code, _ := op.call("POST", path, map[string]string{"outcome": "clear"}, ops); code != http.StatusBadRequest {
		t.Errorf("no reason: %d", code)
	}
	if code, st := op.call("POST", path, map[string]string{"outcome": "clear", "reason": "Different date of birth from the listed person"}, ops); code != http.StatusOK || st["tier"] != float64(2) {
		t.Errorf("clear: %d %v", code, st)
	}

	// The address step, for when a tier needs it.
	if code, e := bola.call("POST", "/v1/me/kyc/address", map[string]string{"address": "12 Allen Avenue, Ikeja, Lagos"}, nil); code != http.StatusConflict {
		t.Errorf("address before an ID: %d %v", code, e)
	}
	if code, st := ada.call("POST", "/v1/me/kyc/address", map[string]string{"address": "12 Allen Avenue, Ikeja, Lagos"}, nil); code != http.StatusOK || st["address_status"] != "pending" {
		t.Fatalf("address: %d %v", code, st)
	}
}

func TestBalanceCapOnMoneyIn(t *testing.T) {
	srv, sms := newServer(t)
	op := &client{t: t, srv: srv}
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	bola.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil)
	credit(t, srv, "S1", "9000000002", 100_000_00)

	// Tier 1 holds up to ₦300,000.
	credit(t, srv, "S2", "9000000001", 299_000_00)
	if code := rawCredit(t, srv, "S3", "9000000001", 2_000_00); code != http.StatusUnprocessableEntity {
		t.Fatalf("over the cap: %d", code)
	}
	if code := rawCredit(t, srv, "S3", "9000000001", 2_000_00); code != http.StatusUnprocessableEntity {
		t.Fatalf("retry: %d", code)
	}
	_, n := ada.call("GET", "/v1/me/notifications", nil, nil)
	sentBack := 0
	for _, x := range n["notifications"].([]any) {
		if strings.HasPrefix(x.(map[string]any)["title"].(string), "We sent back") {
			sentBack++
		}
	}
	if sentBack != 1 {
		t.Errorf("sent-back notices = %d", sentBack)
	}
	if _, w := ada.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(299_000_00-50_00) {
		t.Errorf("balance = %v", w["balance"])
	}

	// Avora payments too.
	code, e := bola.call("POST", "/v1/p2p", map[string]any{"to": "08031234567", "amount": 5_000_00, "pin": "593816"},
		map[string]string{"Idempotency-Key": "p1"})
	if code != http.StatusUnprocessableEntity || errCode(e) != "recipient_limit" {
		t.Fatalf("p2p over the cap: %d %v", code, e)
	}
	if _, w := bola.call("GET", "/v1/me/wallet", nil, nil); w["balance"] != float64(100_000_00-50_00) {
		t.Errorf("bola balance = %v", w["balance"])
	}

	// Compliance can switch the cap off.
	_, cur := op.call("GET", "/v1/ops/settings/kyc_tiers", nil, ops)
	v := cur["value"].(map[string]any)
	v["enforce_max_balance"] = false
	if code, e := op.call("PUT", "/v1/ops/settings/kyc_tiers", map[string]any{"value": v, "reason": "Partner bank enforces it"}, ops); code != http.StatusOK {
		t.Fatalf("put: %d %v", code, e)
	}
	if code := rawCredit(t, srv, "S3", "9000000001", 2_000_00); code != http.StatusOK {
		t.Errorf("after switching off: %d", code)
	}
	// A bad policy is refused.
	v["tiers"].([]any)[1].(map[string]any)["requires"] = []string{"passport"}
	if code, _ := op.call("PUT", "/v1/ops/settings/kyc_tiers", map[string]any{"value": v, "reason": "x"}, ops); code != http.StatusBadRequest {
		t.Errorf("unknown requirement: %d", code)
	}
}

func TestSecurityHeadersAndRateLimit(t *testing.T) {
	srv, _ := newServer(t)
	resp, err := http.Get(srv.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	for h, want := range map[string]string{"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY"} {
		if got := resp.Header.Get(h); got != want {
			t.Errorf("%s = %q", h, got)
		}
	}
	last := 0
	for range 31 {
		r, err := http.Get(srv.URL + "/v1/help/articles")
		if err != nil {
			t.Fatal(err)
		}
		r.Body.Close()
		last = r.StatusCode
	}
	if last != http.StatusTooManyRequests {
		t.Errorf("31st request: %d", last)
	}
}

func rawCredit(t *testing.T, srv *httptest.Server, session, nuban string, amount int64) int {
	t.Helper()
	body, _ := json.Marshal(map[string]any{"session_id": session, "account_number": nuban, "amount": amount, "sender_name": "TUNDE"})
	req, _ := http.NewRequest("POST", srv.URL+"/v1/webhooks/inbound-credit", bytes.NewReader(body))
	req.Header.Set("X-Signature", api.Sign(secret, body))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

func TestBVNApprovalCode(t *testing.T) {
	srv, sms, s := newAPI(t)
	s.KYC.RequireBVNConsent = true
	ada := &client{t: t, srv: srv, sms: sms, device: "ada-phone"}
	ada.signIn("08031234567", "482915")

	if _, st := ada.call("GET", "/v1/me/kyc", nil, nil); st["bvn_needs_code"] != true {
		t.Errorf("status should say a BVN needs a code: %v", st)
	}
	// A BVN without the approval step is turned back; a NIN isn't affected.
	if code, e := ada.call("POST", "/v1/me/kyc", kycBody("bvn", "22212345678"), nil); code != http.StatusPreconditionRequired || errCode(e) != "kyc_code_needed" {
		t.Fatalf("no code: %d %v", code, e)
	}

	start := map[string]any{"number": "22212345678", "date_of_birth": "1990-01-01", "consent": true}
	code, c := ada.call("POST", "/v1/me/kyc/bvn/consent", start, nil)
	if code != http.StatusOK || len(c["contacts"].([]any)) != 2 {
		t.Fatalf("start: %d %v", code, c)
	}
	id := itoa(int(c["consent_id"].(float64)))
	verify := kycBody("bvn", "22212345678")
	verify["consent_id"] = c["consent_id"]
	verify["code"] = kyc.SandboxCode

	// The code must be sent before it can be checked.
	if code, e := ada.call("POST", "/v1/me/kyc", verify, nil); code != http.StatusConflict || errCode(e) != "kyc_not_ready" {
		t.Errorf("before sending: %d %v", code, e)
	}
	if code, _ := ada.call("POST", "/v1/me/kyc/bvn/consent/"+id+"/send", map[string]string{"mode": "carrier-pigeon"}, nil); code != http.StatusBadRequest {
		t.Errorf("unknown mode: %d", code)
	}
	code, sent := ada.call("POST", "/v1/me/kyc/bvn/consent/"+id+"/send", map[string]string{"mode": "sms"}, nil)
	if code != http.StatusOK || sent["sent_to"] != "0803***5678" {
		t.Fatalf("send: %d %v", code, sent)
	}

	// Someone else can't use Ada's approval.
	bola := &client{t: t, srv: srv, sms: sms, device: "bola-phone"}
	bola.signIn("08021234567", "593816")
	if code, e := bola.call("POST", "/v1/me/kyc", verify, nil); code != http.StatusUnprocessableEntity || errCode(e) != "kyc_bad_code" {
		t.Errorf("another account: %d %v", code, e)
	}
	// Nor can it unlock a different BVN.
	other := kycBody("bvn", "22212345679")
	other["consent_id"], other["code"] = c["consent_id"], kyc.SandboxCode
	if code, _ := ada.call("POST", "/v1/me/kyc", other, nil); code != http.StatusBadRequest {
		t.Errorf("different BVN: %d", code)
	}
	// A wrong code counts as a failed try.
	wrong := kycBody("bvn", "22212345678")
	wrong["consent_id"], wrong["code"] = c["consent_id"], "000000"
	if code, e := ada.call("POST", "/v1/me/kyc", wrong, nil); code != http.StatusUnprocessableEntity || errCode(e) != "kyc_bad_code" {
		t.Errorf("wrong code: %d %v", code, e)
	}
	code, st := ada.call("POST", "/v1/me/kyc", verify, nil)
	if code != http.StatusOK || st["tier"] != float64(2) || st["legal_name"] != "Sandbox Customer" || st["tries_left"] != float64(4) {
		t.Fatalf("verified: %d %v", code, st)
	}
	// An approval works once.
	if code, _ := ada.call("POST", "/v1/me/kyc/bvn/consent/"+id+"/send", map[string]string{"mode": "sms"}, nil); code != http.StatusUnprocessableEntity {
		t.Errorf("reuse: %d", code)
	}
	// A verified BVN needs no new approval.
	if code, _ := ada.call("POST", "/v1/me/kyc/bvn/consent", start, nil); code != http.StatusConflict {
		t.Errorf("start again after verifying: %d", code)
	}
	// One BVN, one account, checked before NIBSS is asked to send anything.
	if code, e := bola.call("POST", "/v1/me/kyc/bvn/consent", start, nil); code != http.StatusConflict || errCode(e) != "kyc_duplicate" {
		t.Errorf("duplicate: %d %v", code, e)
	}
	// A BVN with no record fails at the start.
	start["number"] = "22212345670"
	if code, e := bola.call("POST", "/v1/me/kyc/bvn/consent", start, nil); code != http.StatusUnprocessableEntity || errCode(e) != "kyc_mismatch" {
		t.Errorf("no record: %d %v", code, e)
	}
}
