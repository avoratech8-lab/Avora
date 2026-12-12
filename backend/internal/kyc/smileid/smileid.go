// Package smileid checks Nigerian BVNs and NINs and screens customers
// against sanctions and PEP lists through Smile ID.
//
// It implements the three kyc interfaces:
//
//   - kyc.BVNConsenter with Smile ID's BVN consent endpoints
//     (/v1/totp_consent, /mode and /otp). NIBSS sends the customer a code
//     on a phone or email their bank holds; the approved session then
//     unlocks the full record.
//   - kyc.Verifier with Enhanced KYC (/v1/id_verification), which answers
//     in the same call. BVNs go as BVN_MFA with the approved session; NINs
//     as NIN_V2.
//   - kyc.Screener with the synchronous one-time AML check
//     (/v3/aml/sync), authorised with a short-lived token from /v3/token.
//
// The v1 calls are signed with an HMAC of the timestamp and partner id, as
// Smile ID's REST API documents. Sandbox (testapi.smileidentity.com) and
// production keys are separate and can't be mixed.
//
// Nothing here is kyc-specific beyond the interfaces, so Dojah or another
// provider can stand in by implementing the same three.
package smileid

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"strings"
	"sync"
	"time"

	"avora/backend/internal/kyc"
)

const (
	SandboxURL    = "https://testapi.smileidentity.com"
	ProductionURL = "https://api.smileidentity.com"

	sdkName    = "rest_api"
	sdkVersion = "1.0.0"
)

// Config is what Smile ID gives a partner, plus Avora's privacy notice,
// which every check's consent record points to.
type Config struct {
	PartnerID  string
	APIKey     string
	Production bool   // production keys and api.smileidentity.com
	BaseURL    string // overrides the environment's URL (tests)
	PrivacyURL string // https URL of the privacy notice customers agree to

	HTTP *http.Client     // default: a client with a 30s timeout
	Now  func() time.Time // default: time.Now
}

type Client struct {
	cfg  Config
	base string

	mu       sync.Mutex
	token    string
	tokenExp time.Time
}

func New(cfg Config) (*Client, error) {
	switch {
	case cfg.PartnerID == "" || cfg.APIKey == "":
		return nil, errors.New("smileid: partner id and api key are needed")
	case !strings.HasPrefix(cfg.PrivacyURL, "https://"):
		return nil, errors.New("smileid: an https privacy notice URL is needed for the consent record")
	}
	if cfg.HTTP == nil {
		cfg.HTTP = &http.Client{Timeout: 30 * time.Second}
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	base := SandboxURL
	if cfg.Production {
		base = ProductionURL
	}
	if cfg.BaseURL != "" {
		base = strings.TrimRight(cfg.BaseURL, "/")
	}
	return &Client{cfg: cfg, base: base}, nil
}

// Sign is a v1 request signature: base64 HMAC-SHA256, keyed with the API
// key, of the timestamp, the partner id and "sid_request".
func Sign(apiKey, partnerID, timestamp string) string {
	m := hmac.New(sha256.New, []byte(apiKey))
	m.Write([]byte(timestamp + partnerID + "sid_request"))
	return base64.StdEncoding.EncodeToString(m.Sum(nil))
}

// signed is the authentication every v1 body carries.
func (c *Client) signed(body map[string]any) map[string]any {
	ts := c.cfg.Now().UTC().Format("2006-01-02T15:04:05.000Z")
	body["partner_id"] = c.cfg.PartnerID
	body["timestamp"] = ts
	body["signature"] = Sign(c.cfg.APIKey, c.cfg.PartnerID, ts)
	body["source_sdk"] = sdkName
	body["source_sdk_version"] = sdkVersion
	return body
}

// APIError is a refusal from Smile ID that isn't a plain "no record".
type APIError struct {
	Status int
	Code   string
	Text   string
}

func (e *APIError) Error() string {
	return strings.TrimSpace(fmt.Sprintf("smileid: %d %s %s", e.Status, e.Code, e.Text))
}

func (c *Client) postJSON(ctx context.Context, path string, body map[string]any, out any) error {
	b, err := json.Marshal(c.signed(body))
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+path, bytes.NewReader(b))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	return c.do(req, out)
}

func (c *Client) do(req *http.Request, out any) error {
	res, err := c.cfg.HTTP.Do(req)
	if err != nil {
		return fmt.Errorf("smileid: %w", err)
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 4<<20))
	if err != nil {
		return fmt.Errorf("smileid: %w", err)
	}
	if res.StatusCode/100 != 2 {
		var e struct {
			Code    any    `json:"code"`
			Error   string `json:"error"`
			Message string `json:"message"`
		}
		_ = json.Unmarshal(raw, &e)
		text := e.Error
		if text == "" {
			text = e.Message
		}
		code := ""
		if e.Code != nil {
			code = fmt.Sprint(e.Code)
		}
		return &APIError{Status: res.StatusCode, Code: code, Text: text}
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return fmt.Errorf("smileid: reading %s: %w", req.URL.Path, err)
	}
	return nil
}

// BVN consent.

type consentReply struct {
	Success   bool                `json:"success"`
	SessionID string              `json:"session_id"`
	Modes     []map[string]string `json:"modes"` // [{"sms": "0803***4567"}, {"email": "a***@b.com"}]
	Message   string              `json:"message"`
	Error     string              `json:"error"`
}

func (r consentReply) fail(step string) error {
	text := r.Error
	if text == "" {
		text = r.Message
	}
	return fmt.Errorf("smileid: bvn consent %s refused: %s", step, text)
}

func (c *Client) StartConsent(ctx context.Context, bvn string) (string, []kyc.Contact, error) {
	var r consentReply
	err := c.postJSON(ctx, "/v1/totp_consent", map[string]any{
		"country": "NG", "id_type": "BVN_MFA", "id_number": bvn,
	}, &r)
	if e := (*APIError)(nil); errors.As(err, &e) && e.Status == http.StatusNotFound {
		return "", nil, kyc.ErrNotFound
	}
	if err != nil {
		return "", nil, err
	}
	if !r.Success || r.SessionID == "" {
		return "", nil, r.fail("start")
	}
	var contacts []kyc.Contact
	for _, m := range r.Modes {
		for mode, to := range m {
			contacts = append(contacts, kyc.Contact{Mode: mode, To: to})
		}
	}
	return r.SessionID, contacts, nil
}

func (c *Client) SendCode(ctx context.Context, session, mode string) error {
	var r consentReply
	if err := c.postJSON(ctx, "/v1/totp_consent/mode", map[string]any{
		"country": "NG", "id_type": "BVN_MFA", "session_id": session, "mode": mode,
	}, &r); err != nil {
		return err
	}
	if !r.Success {
		return r.fail("send code")
	}
	return nil
}

func (c *Client) ConfirmCode(ctx context.Context, session, code string) error {
	var r consentReply
	err := c.postJSON(ctx, "/v1/totp_consent/otp", map[string]any{
		"country": "NG", "id_type": "BVN_MFA", "session_id": session, "otp": code,
	}, &r)
	if e := (*APIError)(nil); errors.As(err, &e) && e.Status/100 == 4 && e.Status != http.StatusUnauthorized && e.Status != http.StatusForbidden {
		return kyc.ErrBadCode
	}
	if err != nil {
		return err
	}
	if !r.Success {
		return kyc.ErrBadCode
	}
	return nil
}

// Enhanced KYC.

// Result codes from /v1/id_verification.
const (
	resultVerified    = "1012" // ID number found and details returned
	resultNotFound    = "1013" // no such ID number
	resultUnsupported = "1014"
	resultUnavailable = "1015" // the government source is down
	resultNotEnabled  = "1016" // the ID type isn't enabled on the account
)

type idReply struct {
	ResultCode  string         `json:"ResultCode"`
	ResultText  string         `json:"ResultText"`
	SmileJobID  string         `json:"SmileJobID"`
	FullName    string         `json:"FullName"`
	DOB         string         `json:"DOB"`
	PhoneNumber string         `json:"PhoneNumber"`
	FullData    map[string]any `json:"FullData"`
}

func (c *Client) Lookup(ctx context.Context, req kyc.LookupRequest) (kyc.Identity, error) {
	body := map[string]any{
		"country":   "NG",
		"id_number": req.Number,
		"partner_params": map[string]any{
			"job_id": jobID(), "user_id": req.UserRef, "job_type": 5,
		},
	}
	switch req.Kind {
	case "bvn":
		if req.Session != "" {
			body["id_type"] = "BVN_MFA"
			body["session_id"] = req.Session
		} else {
			body["id_type"] = "BVN"
		}
	case "nin":
		body["id_type"] = "NIN_V2"
	default:
		return kyc.Identity{}, fmt.Errorf("smileid: can't look up %q", req.Kind)
	}
	var r idReply
	if err := c.postJSON(ctx, "/v1/id_verification", body, &r); err != nil {
		return kyc.Identity{}, err
	}
	switch r.ResultCode {
	case resultVerified:
	case resultNotFound:
		return kyc.Identity{}, kyc.ErrNotFound
	default:
		return kyc.Identity{}, &APIError{Status: http.StatusOK, Code: r.ResultCode, Text: r.ResultText}
	}
	return identity(r)
}

// identity reads the person from a verified result. FullData's field
// names differ by source (NIBSS writes firstName and dateOfBirth, NIMC
// firstname and birthdate), so each is looked for under every name.
func identity(r idReply) (kyc.Identity, error) {
	id := kyc.Identity{
		FirstName:  pick(r.FullData, "firstName", "first_name", "firstname"),
		MiddleName: pick(r.FullData, "middleName", "middle_name", "middlename", "otherNames", "other_names"),
		LastName:   pick(r.FullData, "lastName", "last_name", "lastname", "surname"),
		Phone:      first(r.PhoneNumber, pick(r.FullData, "phoneNumber1", "phoneNumber", "phone_number", "telephoneno")),
	}
	if id.FirstName == "" || id.LastName == "" {
		// Fall back to the full name: first word, last word, the rest in
		// between.
		w := strings.Fields(r.FullName)
		if len(w) < 2 {
			return kyc.Identity{}, errors.New("smileid: the record has no full name")
		}
		id.FirstName, id.LastName, id.MiddleName = w[0], w[len(w)-1], strings.Join(w[1:len(w)-1], " ")
	}
	dob, err := parseDate(first(r.DOB, pick(r.FullData, "dateOfBirth", "date_of_birth", "birthdate", "dob")))
	if err != nil {
		return kyc.Identity{}, fmt.Errorf("smileid: date of birth: %w", err)
	}
	id.DateOfBirth = dob
	return id, nil
}

func pick(m map[string]any, keys ...string) string {
	for _, k := range keys {
		for mk, v := range m {
			if strings.EqualFold(mk, k) {
				if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
					return strings.TrimSpace(s)
				}
			}
		}
	}
	return ""
}

func first(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

var dateLayouts = []string{"2006-01-02", "02-01-2006", "02-Jan-2006", "2006/01/02", "02/01/2006", "2 Jan 2006", time.RFC3339}

func parseDate(s string) (time.Time, error) {
	for _, l := range dateLayouts {
		if t, err := time.Parse(l, s); err == nil {
			return time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC), nil
		}
	}
	return time.Time{}, fmt.Errorf("can't read %q", s)
}

func jobID() string {
	b := make([]byte, 12)
	rand.Read(b)
	return "avora-" + hex.EncodeToString(b)
}

// AML screening.

// v3 calls carry a token that lasts 15 minutes; a new one is fetched a
// minute early.
func (c *Client) bearer(ctx context.Context) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && c.cfg.Now().Before(c.tokenExp) {
		return c.token, nil
	}
	body, ctype, err := form(map[string]string{"product": "one_time_aml"})
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+"/v3/token", body)
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", ctype)
	req.Header.Set("smileid-partner-id", c.cfg.PartnerID)
	req.Header.Set("smileid-api-key", c.cfg.APIKey)
	var r struct {
		Token string `json:"token"`
	}
	if err := c.do(req, &r); err != nil {
		return "", err
	}
	if r.Token == "" {
		return "", errors.New("smileid: no token in the reply")
	}
	c.token, c.tokenExp = r.Token, c.cfg.Now().Add(14*time.Minute)
	return c.token, nil
}

func form(fields map[string]string) (io.Reader, string, error) {
	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	for k, v := range fields {
		if err := w.WriteField(k, v); err != nil {
			return nil, "", err
		}
	}
	if err := w.Close(); err != nil {
		return nil, "", err
	}
	return &buf, w.FormDataContentType(), nil
}

type amlPerson struct {
	Name      string            `json:"name"`
	Sanctions []json.RawMessage `json:"sanctions"`
	PEP       *struct {
		PEPLevel any `json:"pep_level"`
	} `json:"pep"`
	NewsSummary []json.RawMessage `json:"news_summary"`
}

type amlReply struct {
	Status           string      `json:"status"` // clear, block, attention, error
	Reason           *string     `json:"reason"`
	Message          string      `json:"message"`
	NoOfPersonsFound int         `json:"no_of_persons_found"`
	People           []amlPerson `json:"people"`
}

func (c *Client) Screen(ctx context.Context, req kyc.ScreenRequest) (kyc.Hit, error) {
	token, err := c.bearer(ctx)
	if err != nil {
		return kyc.Hit{}, err
	}
	details := map[string]string{"given_names": strings.TrimSpace(req.FirstName + " " + req.MiddleName), "last_name": req.LastName}
	if req.Phone != "" {
		details["phone_number"] = req.Phone
	}
	userDetails, _ := json.Marshal(details)
	consent, _ := json.Marshal(map[string]any{
		"granted": true, "granted_at": c.cfg.Now().UTC().Format(time.RFC3339),
		"notice_language": "EN", "notice_privacy_policy_url": c.cfg.PrivacyURL,
	})
	fields := map[string]string{
		"countries":    `["NG"]`,
		"full_name":    req.FullName(),
		"user_details": string(userDetails),
		"consent":      string(consent),
		"strict_match": "true",
		"user_id":      req.UserRef,
	}
	if !req.DateOfBirth.IsZero() {
		fields["birth_year"] = req.DateOfBirth.Format("2006")
	}
	body, ctype, err := form(fields)
	if err != nil {
		return kyc.Hit{}, err
	}
	hr, err := http.NewRequestWithContext(ctx, http.MethodPost, c.base+"/v3/aml/sync", body)
	if err != nil {
		return kyc.Hit{}, err
	}
	hr.Header.Set("Content-Type", ctype)
	hr.Header.Set("SmileID-Token", token)
	hr.Header.Set("SmileID-Partner-ID", c.cfg.PartnerID)
	hr.Header.Set("SmileID-Idempotency-Key", jobID())
	var r amlReply
	if err := c.do(hr, &r); err != nil {
		return kyc.Hit{}, err
	}
	switch r.Status {
	case "clear":
		return kyc.Hit{}, nil
	case "block", "attention":
		return hit(r), nil
	}
	return kyc.Hit{}, fmt.Errorf("smileid: aml check %s: %s", r.Status, r.Message)
}

// hit says which lists matched, for the compliance reviewer.
func hit(r amlReply) kyc.Hit {
	var lists []string
	add := func(l string) {
		for _, x := range lists {
			if x == l {
				return
			}
		}
		lists = append(lists, l)
	}
	var names []string
	for _, p := range r.People {
		if len(p.Sanctions) > 0 {
			add("SANCTIONS")
		}
		if p.PEP != nil && p.PEP.PEPLevel != nil {
			add("PEP")
		}
		if len(p.NewsSummary) > 0 {
			add("ADVERSE_MEDIA")
		}
		if p.Name != "" && len(names) < 3 {
			names = append(names, p.Name)
		}
	}
	if len(lists) == 0 {
		add("AML")
	}
	detail := fmt.Sprintf("Smile ID: %d possible match(es)", max(r.NoOfPersonsFound, len(r.People)))
	if r.Reason != nil && *r.Reason != "" {
		detail += ", " + *r.Reason
	}
	if len(names) > 0 {
		detail += ": " + strings.Join(names, "; ")
	}
	return kyc.Hit{Match: true, List: strings.Join(lists, "+"), Detail: detail}
}

var (
	_ kyc.Verifier     = (*Client)(nil)
	_ kyc.BVNConsenter = (*Client)(nil)
	_ kyc.Screener     = (*Client)(nil)
)
