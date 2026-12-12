package smileid

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"avora/backend/internal/kyc"
)

// fake plays Smile ID's sandbox: it checks each request is signed or
// carries a token, and answers like the real API.
type fake struct {
	t       *testing.T
	bodies  map[string]map[string]any // last JSON body per path
	forms   map[string]map[string]string
	tokens  int
	aml     string // the status /v3/aml/sync answers
	idReply map[string]any
}

const (
	partner = "1234"
	key     = "secret-key"
	session = "sess-42"
)

func (f *fake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	reply := func(code int, v any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		json.NewEncoder(w).Encode(v)
	}
	if strings.HasPrefix(r.URL.Path, "/v3/") {
		if err := r.ParseMultipartForm(1 << 20); err != nil {
			f.t.Errorf("%s: not multipart: %v", r.URL.Path, err)
		}
		vals := map[string]string{}
		for k, v := range r.MultipartForm.Value {
			vals[k] = v[0]
		}
		f.forms[r.URL.Path] = vals
	} else {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			f.t.Fatal(err)
		}
		f.bodies[r.URL.Path] = body
		ts, _ := body["timestamp"].(string)
		if body["partner_id"] != partner || body["signature"] != Sign(key, partner, ts) {
			reply(http.StatusUnauthorized, map[string]any{"code": "2205", "error": "You are not authorized"})
			return
		}
	}
	switch r.URL.Path {
	case "/v1/totp_consent":
		if body := f.bodies[r.URL.Path]; body["id_number"] == "00000000000" {
			reply(http.StatusNotFound, map[string]any{"error": "BVN not found"})
			return
		}
		reply(200, map[string]any{"success": true, "session_id": session,
			"modes": []map[string]string{{"sms": "0803***4567"}, {"email": "a***@mail.com"}}})
	case "/v1/totp_consent/mode":
		reply(200, map[string]any{"success": true, "message": "OTP sent"})
	case "/v1/totp_consent/otp":
		if f.bodies[r.URL.Path]["otp"] != "654321" {
			reply(http.StatusBadRequest, map[string]any{"code": "2216", "error": "Invalid OTP"})
			return
		}
		reply(200, map[string]any{"success": true})
	case "/v1/id_verification":
		reply(200, f.idReply)
	case "/v3/token":
		if r.Header.Get("smileid-partner-id") != partner || r.Header.Get("smileid-api-key") != key {
			reply(http.StatusUnauthorized, map[string]any{"status": "error", "message": "bad key"})
			return
		}
		f.tokens++
		reply(200, map[string]any{"token": "jwt-1"})
	case "/v3/aml/sync":
		if r.Header.Get("SmileID-Token") != "jwt-1" || r.Header.Get("SmileID-Partner-ID") != partner {
			reply(http.StatusUnauthorized, map[string]any{"status": "error", "message": "no token"})
			return
		}
		out := map[string]any{"status": f.aml, "no_of_persons_found": 0, "people": []any{}}
		if f.aml == "block" {
			out["reason"] = "aml_match_found"
			out["no_of_persons_found"] = 1
			out["people"] = []any{map[string]any{"name": "Watch Listed",
				"sanctions": []any{map[string]any{"source_name": "UN"}}, "pep": map[string]any{"pep_level": 1}}}
		}
		reply(200, out)
	default:
		http.NotFound(w, r)
	}
}

func setup(t *testing.T) (*Client, *fake) {
	f := &fake{t: t, bodies: map[string]map[string]any{}, forms: map[string]map[string]string{}, aml: "clear"}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	c, err := New(Config{PartnerID: partner, APIKey: key, BaseURL: srv.URL, PrivacyURL: "https://avora.ng/privacy"})
	if err != nil {
		t.Fatal(err)
	}
	return c, f
}

func TestSign(t *testing.T) {
	// The documented scheme: base64(HMAC-SHA256(api key, timestamp + partner id + "sid_request")).
	if got := Sign("key", "1", "2026-01-01T00:00:00.000Z"); got != "C4mlEFF7ypZtnyp+sYY9vGb7iOAEzk823VF8h4JG/wc=" {
		t.Errorf("Sign = %s", got)
	}
}

func TestNewNeedsKeysAndPrivacyNotice(t *testing.T) {
	if _, err := New(Config{PartnerID: "1", APIKey: "k"}); err == nil {
		t.Error("no privacy URL should be refused")
	}
	if _, err := New(Config{APIKey: "k", PrivacyURL: "https://x"}); err == nil {
		t.Error("no partner id should be refused")
	}
	c, _ := New(Config{PartnerID: "1", APIKey: "k", PrivacyURL: "https://x"})
	if c.base != SandboxURL {
		t.Errorf("default base = %s", c.base)
	}
	c, _ = New(Config{PartnerID: "1", APIKey: "k", PrivacyURL: "https://x", Production: true})
	if c.base != ProductionURL {
		t.Errorf("production base = %s", c.base)
	}
}

func TestBVNConsentThenLookup(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	if _, _, err := c.StartConsent(ctx, "00000000000"); !errors.Is(err, kyc.ErrNotFound) {
		t.Errorf("unknown BVN: %v", err)
	}
	s, contacts, err := c.StartConsent(ctx, "22212345678")
	if err != nil || s != session || len(contacts) != 2 {
		t.Fatalf("start: %q %v %v", s, contacts, err)
	}
	if b := f.bodies["/v1/totp_consent"]; b["id_type"] != "BVN_MFA" || b["country"] != "NG" || b["id_number"] != "22212345678" {
		t.Errorf("start body: %v", b)
	}
	if err := c.SendCode(ctx, s, "sms"); err != nil {
		t.Fatal(err)
	}
	if b := f.bodies["/v1/totp_consent/mode"]; b["mode"] != "sms" || b["session_id"] != session {
		t.Errorf("mode body: %v", b)
	}
	if err := c.ConfirmCode(ctx, s, "111111"); !errors.Is(err, kyc.ErrBadCode) {
		t.Errorf("wrong code: %v", err)
	}
	if err := c.ConfirmCode(ctx, s, "654321"); err != nil {
		t.Fatal(err)
	}

	f.idReply = map[string]any{
		"ResultCode": "1012", "ResultText": "ID Number Validated", "SmileJobID": "000001",
		"FullName": "ADAEZE CHIOMA OKAFOR", "DOB": "1994-03-21", "PhoneNumber": "08031234567",
		"FullData": map[string]any{"firstName": "ADAEZE", "middleName": "CHIOMA", "lastName": "OKAFOR", "dateOfBirth": "21-Mar-1994"},
	}
	id, err := c.Lookup(ctx, kyc.LookupRequest{Kind: "bvn", Number: "22212345678", Session: s, UserRef: "avora-7"})
	if err != nil {
		t.Fatal(err)
	}
	if id.FullName() != "ADAEZE CHIOMA OKAFOR" || id.DateOfBirth.Format("2006-01-02") != "1994-03-21" || id.Phone != "08031234567" {
		t.Errorf("identity: %+v", id)
	}
	b := f.bodies["/v1/id_verification"]
	pp, _ := b["partner_params"].(map[string]any)
	if b["id_type"] != "BVN_MFA" || b["session_id"] != session || pp["user_id"] != "avora-7" || pp["job_type"] != float64(5) {
		t.Errorf("lookup body: %v", b)
	}
}

func TestNINLookup(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	// NIMC's field names, and no DOB at the top level.
	f.idReply = map[string]any{"ResultCode": "1012", "FullName": "Bola Ade",
		"FullData": map[string]any{"firstname": "Bola", "surname": "Ade", "birthdate": "05-11-1988", "telephoneno": "0809"}}
	id, err := c.Lookup(ctx, kyc.LookupRequest{Kind: "nin", Number: "12345678901"})
	if err != nil {
		t.Fatal(err)
	}
	if id.Name() != "Bola Ade" || id.DateOfBirth.Format("2006-01-02") != "1988-11-05" || id.Phone != "0809" {
		t.Errorf("identity: %+v", id)
	}
	if f.bodies["/v1/id_verification"]["id_type"] != "NIN_V2" {
		t.Errorf("id_type = %v", f.bodies["/v1/id_verification"]["id_type"])
	}
	f.idReply = map[string]any{"ResultCode": "1013", "ResultText": "ID Number Not Found"}
	if _, err := c.Lookup(ctx, kyc.LookupRequest{Kind: "nin", Number: "12345678901"}); !errors.Is(err, kyc.ErrNotFound) {
		t.Errorf("not found: %v", err)
	}
	f.idReply = map[string]any{"ResultCode": "1015", "ResultText": "ID Number Service Unavailable"}
	var apiErr *APIError
	if _, err := c.Lookup(ctx, kyc.LookupRequest{Kind: "nin", Number: "12345678901"}); !errors.As(err, &apiErr) || apiErr.Code != "1015" {
		t.Errorf("unavailable: %v", err)
	}
}

func TestBadKeyIsAnErrorNotAMismatch(t *testing.T) {
	c, _ := setup(t)
	c.cfg.APIKey = "wrong"
	_, err := c.Lookup(context.Background(), kyc.LookupRequest{Kind: "nin", Number: "12345678901"})
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != http.StatusUnauthorized || errors.Is(err, kyc.ErrNotFound) {
		t.Errorf("bad key: %v", err)
	}
}

func TestScreen(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	person := kyc.ScreenRequest{
		Identity: kyc.Identity{FirstName: "Adaeze", MiddleName: "Chioma", LastName: "Okafor", DateOfBirth: time.Date(1994, 3, 21, 0, 0, 0, 0, time.UTC)},
		Phone:    "+2348031234567", UserRef: "avora-7",
	}
	h, err := c.Screen(ctx, person)
	if err != nil || h.Match {
		t.Fatalf("clear: %+v %v", h, err)
	}
	form := f.forms["/v3/aml/sync"]
	if form["full_name"] != "Adaeze Chioma Okafor" || form["birth_year"] != "1994" || form["countries"] != `["NG"]` {
		t.Errorf("form: %v", form)
	}
	var consent, details map[string]any
	json.Unmarshal([]byte(form["consent"]), &consent)
	json.Unmarshal([]byte(form["user_details"]), &details)
	if consent["granted"] != true || consent["notice_privacy_policy_url"] != "https://avora.ng/privacy" {
		t.Errorf("consent: %v", consent)
	}
	if details["given_names"] != "Adaeze Chioma" || details["last_name"] != "Okafor" || details["phone_number"] != "+2348031234567" {
		t.Errorf("user_details: %v", details)
	}
	if f.forms["/v3/token"]["product"] != "one_time_aml" {
		t.Errorf("token form: %v", f.forms["/v3/token"])
	}

	f.aml = "block"
	h, err = c.Screen(ctx, person)
	if err != nil || !h.Match || h.List != "SANCTIONS+PEP" || !strings.Contains(h.Detail, "Watch Listed") {
		t.Errorf("block: %+v %v", h, err)
	}
	if f.tokens != 1 {
		t.Errorf("token fetched %d times, want 1 (reused)", f.tokens)
	}
	f.aml = "error"
	if _, err := c.Screen(ctx, person); err == nil {
		t.Error("an error status should be an error, not a clear")
	}
}
