// Command api runs the Avora backend with the sandbox bank rail.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"avora/backend/internal/api"
	"avora/backend/internal/auth"
	"avora/backend/internal/bills"
	"avora/backend/internal/cards"
	"avora/backend/internal/circles"
	"avora/backend/internal/disputes"
	"avora/backend/internal/insights"
	"avora/backend/internal/kyc"
	"avora/backend/internal/kyc/smileid"
	"avora/backend/internal/ledger"
	"avora/backend/internal/migrate"
	"avora/backend/internal/p2p"
	"avora/backend/internal/rails"
	"avora/backend/internal/referrals"
	"avora/backend/internal/rewards"
	"avora/backend/internal/savings"
	"avora/backend/internal/schedules"
	"avora/backend/internal/splits"
	"avora/backend/internal/support"
	"avora/backend/internal/transfers"
	"avora/backend/internal/wallets"
)

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(log); err != nil {
		log.Error("exit", "err", err)
		os.Exit(1)
	}
}

func run(log *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	dbURL := os.Getenv("DATABASE_URL")
	if dbURL == "" {
		return errors.New("DATABASE_URL is required")
	}
	secret, authSecret, opsKey := os.Getenv("WEBHOOK_SECRET"), os.Getenv("AUTH_SECRET"), os.Getenv("OPS_KEY")
	if secret == "" || len(authSecret) < 32 || len(opsKey) < 32 {
		return errors.New("WEBHOOK_SECRET, AUTH_SECRET (32+ chars) and OPS_KEY (32+ chars) are required")
	}
	addr := ":" + envOr("PORT", "8080")
	production := os.Getenv("APP_ENV") == "production"
	if err := launchChecks(production); err != nil {
		return err
	}

	pool, err := pgxpool.New(ctx, dbURL)
	if err != nil {
		return err
	}
	defer pool.Close()
	if err := migrate.Up(ctx, pool); err != nil {
		return err
	}
	sys, err := wallets.LoadSystem(ctx, pool)
	if err != nil {
		return err
	}

	rail := rails.NewSandbox()
	svc := transfers.NewService(pool, rail, sys, transfers.DefaultConfig())
	authSvc := auth.NewService(pool, logSMS{log}, auth.DefaultConfig([]byte(authSecret)), sandboxNUBAN)
	savingsSvc, err := savings.NewService(ctx, pool, savings.DefaultRates())
	if err == nil {
		// Goal pots share profit daily unless SAVINGS_DAILY=off.
		savingsSvc.DailyGoalProfit = os.Getenv("SAVINGS_DAILY") != "off"
	}
	if err != nil {
		return err
	}
	refSvc, err := referrals.NewService(ctx, pool, referrals.DefaultConfig())
	if err != nil {
		return err
	}
	idProvider, err := kycProvider(production)
	if err != nil {
		return err
	}
	kycSvc := kyc.NewService(pool, idProvider)
	// NIBSS releases a full BVN record only after the holder approves with
	// a code; KYC_BVN_CONSENT=off is for local tests of old app builds.
	kycSvc.RequireBVNConsent = os.Getenv("KYC_BVN_CONSENT") != "off" || production
	if k := os.Getenv("KYC_HASH_KEY"); k != "" {
		kycSvc.HashKey([]byte(k))
	} else {
		// Derived, so sandbox servers need no extra setup. Production must
		// set its own (launchChecks), since changing it later would let a
		// verified ID open a second account.
		kycSvc.HashKey(derive(authSecret, "kyc-id-hash"))
	}
	kycSvc.OnVerified = refSvc.Verified
	billSvc := bills.NewService(pool, bills.Sandbox{}, sys)
	if os.Getenv("BETTING") == "off" {
		billSvc.Disable(bills.Betting)
	}
	srv := &api.Server{
		DB:            pool,
		Rail:          rail,
		System:        sys,
		Transfers:     svc,
		Bills:         billSvc,
		Savings:       savingsSvc,
		KYC:           kycSvc,
		Referrals:     refSvc,
		Support:       support.NewService(pool),
		P2P:           p2p.NewService(pool),
		Insights:      insights.NewService(pool),
		Schedules:     schedules.NewService(pool),
		Splits:        splits.NewService(pool),
		Circles:       circles.NewService(pool),
		Rewards:       rewards.NewService(pool),
		Disputes:      disputes.NewService(pool),
		Cards:         cards.NewService(pool, sys, derive(authSecret, "card-numbers")),
		Sandbox:       os.Getenv("SANDBOX") != "off" && !production,
		TrustProxy:    os.Getenv("TRUST_PROXY") == "on",
		Auth:          authSvc,
		WebhookSecret: secret,
		OpsKey:        opsKey,
		Log:           log,
	}

	go every(ctx, 30*time.Second, func() {
		if n, err := svc.RequeryDue(ctx, 100); err != nil {
			log.Error("requery", "err", err)
		} else if n > 0 {
			log.Info("requeried transfers", "count", n)
		}
	})
	go every(ctx, time.Minute, func() {
		if n, err := srv.RunSchedules(ctx); err != nil {
			log.Error("scheduled payments", "err", err)
		} else if n > 0 {
			log.Info("ran scheduled payments", "count", n)
		}
		if n, err := srv.RunCircleAutopays(ctx); err != nil {
			log.Error("circle autopay", "err", err)
		} else if n > 0 {
			log.Info("ran circle autopays", "count", n)
		}
	})
	go every(ctx, 15*time.Minute, func() {
		if !srv.Savings.DailyGoalProfit {
			return
		}
		swept, run, err := srv.RunNightly(ctx, srv.Savings.Rates().GoalBps)
		if err != nil {
			log.Error("nightly savings", "err", err)
		} else if swept > 0 || run.Pots > 0 {
			log.Info("nightly savings", "auto_saved", swept, "day", run.Day, "pots", run.Pots, "profit", run.Total)
		}
	})
	go every(ctx, time.Hour, func() {
		if err := ledger.Check(ctx, pool); err != nil {
			log.Error("LEDGER CHECK FAILED", "err", err)
		}
	})

	httpSrv := &http.Server{
		Addr:              addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    64 << 10,
	}
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		httpSrv.Shutdown(shutdown)
	}()
	log.Info("listening", "addr", addr, "rail", "sandbox")
	if err := httpSrv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func every(ctx context.Context, d time.Duration, f func()) {
	t := time.NewTicker(d)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			f()
		}
	}
}

// logSMS writes codes to the log instead of texting them. Sandbox only:
// production must use a real SMS/WhatsApp provider and never log codes.
type logSMS struct{ log *slog.Logger }

func (l logSMS) Send(_ context.Context, phone, msg string) error {
	l.log.Warn("SANDBOX SMS", "to", phone, "message", msg)
	return nil
}

// sandboxNUBAN stands in for the partner bank's account-number API.
func sandboxNUBAN(context.Context, string) (string, error) {
	n, err := rand.Int(rand.Reader, big.NewInt(1_000_000_000))
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("9%09d", n.Int64()), nil
}

// launchChecks refuses to run with real money while anything is still a
// sandbox stand-in. Each check names what to do about it.
func launchChecks(production bool) error {
	if !production {
		return nil
	}
	var missing []string
	if len(os.Getenv("KYC_HASH_KEY")) < 32 {
		missing = append(missing, "KYC_HASH_KEY (32+ chars, never changed once set)")
	}
	if os.Getenv("SANDBOX") != "off" {
		missing = append(missing, "SANDBOX=off")
	}
	if !strings.Contains(os.Getenv("DATABASE_URL"), "sslmode=verify-full") {
		missing = append(missing, "DATABASE_URL with sslmode=verify-full")
	}
	if os.Getenv("KYC_PROVIDER") != "smileid" || os.Getenv("SMILEID_ENV") != "production" {
		missing = append(missing, "KYC_PROVIDER=smileid with SMILEID_ENV=production keys (kyc.Sandbox or Smile ID's test API is in use)")
	}
	// These are built in only as sandboxes today. Wire the real provider
	// in main and drop its line here.
	missing = append(missing,
		"a real partner bank rail (rails.Sandbox is in use)",
		"a real SMS provider (codes are only logged)",
		"a real bill aggregator (bills.Sandbox is in use)",
	)
	return fmt.Errorf("APP_ENV=production but not ready for real money; still needed: %s", strings.Join(missing, "; "))
}

// kycProvider is who checks BVNs and NINs and screens customers, from
// KYC_PROVIDER: "sandbox" (the default; fixed fake records) or "smileid".
// Smile ID needs SMILEID_PARTNER_ID, SMILEID_API_KEY and
// SMILEID_PRIVACY_URL; SMILEID_ENV=production switches from Smile ID's
// test API to the live one. Another provider (Dojah, say) slots in here
// by implementing kyc.Verifier, kyc.BVNConsenter and kyc.Screener.
func kycProvider(production bool) (kyc.Verifier, error) {
	switch p := envOr("KYC_PROVIDER", "sandbox"); p {
	case "sandbox":
		return kyc.Sandbox{}, nil
	case "smileid":
		env := envOr("SMILEID_ENV", "sandbox")
		if env != "sandbox" && env != "production" {
			return nil, fmt.Errorf("SMILEID_ENV must be sandbox or production, not %q", env)
		}
		if production != (env == "production") {
			return nil, fmt.Errorf("SMILEID_ENV=%s doesn't match APP_ENV: live money needs live Smile ID keys, and test servers mustn't use them", env)
		}
		return smileid.New(smileid.Config{
			PartnerID:  os.Getenv("SMILEID_PARTNER_ID"),
			APIKey:     os.Getenv("SMILEID_API_KEY"),
			Production: env == "production",
			PrivacyURL: os.Getenv("SMILEID_PRIVACY_URL"),
		})
	default:
		return nil, fmt.Errorf("KYC_PROVIDER must be sandbox or smileid, not %q", p)
	}
}

// derive makes a separate key for each use from one secret, so a leak of
// one can't be used for another.
func derive(secret, use string) []byte {
	m := hmac.New(sha256.New, []byte(secret))
	m.Write([]byte(use))
	return m.Sum(nil)
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
