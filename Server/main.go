// Command relay turns Render webhook deliveries into APNs pushes for the Render iOS app.
//
// Environment:
//
//	PUBLIC_URL        the relay's public base URL; webhooks point at PUBLIC_URL/hooks/{ownerId}.
//	                  Defaults to RENDER_EXTERNAL_URL, which Render sets for web services.
//	DATABASE_URL      Postgres connection string (omit to keep everything in memory)
//	SECRET_KEY        32 random bytes, base64, sealing webhook secrets at rest (required with DATABASE_URL)
//	APNS_KEY          contents of the .p8 auth key (omit to log pushes instead of sending them)
//	APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC   the key's ID, the Apple team ID and the app's bundle ID
//	RENDER_API_URL    defaults to https://api.render.com/v1
//	PORT              defaults to 10000
package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	publicURL := env("PUBLIC_URL", os.Getenv("RENDER_EXTERNAL_URL"))
	if publicURL == "" {
		log.Fatal("PUBLIC_URL (or RENDER_EXTERNAL_URL) is required")
	}

	var store Store = newMemoryStore()
	if url := os.Getenv("DATABASE_URL"); url != "" {
		seal, err := newSealer(os.Getenv("SECRET_KEY"))
		if err != nil {
			log.Fatal(err)
		}
		pg, err := openPostgres(ctx, url, seal)
		if err != nil {
			log.Fatalf("opening database: %v", err)
		}
		store = pg
	} else {
		log.Print("DATABASE_URL not set; keeping state in memory")
	}

	var pusher Pusher = logPusher{logf: log.Printf}
	if key := os.Getenv("APNS_KEY"); key != "" {
		apns, err := newAPNsClient([]byte(key), os.Getenv("APNS_KEY_ID"), os.Getenv("APNS_TEAM_ID"), os.Getenv("APNS_TOPIC"))
		if err != nil {
			log.Fatal(err)
		}
		pusher = apns
	} else {
		log.Print("APNS_KEY not set; pushes will be logged, not sent")
	}

	relay := &Relay{
		store:   store,
		render:  newRenderClient(env("RENDER_API_URL", "https://api.render.com/v1")),
		pusher:  pusher,
		baseURL: publicURL,
		now:     time.Now,
		logf:    log.Printf,
	}
	go relay.sweep(ctx)

	server := &http.Server{
		Addr:              ":" + env("PORT", "10000"),
		Handler:           relay.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
	}
	shutdownDone := make(chan struct{})
	go func() {
		defer close(shutdownDone)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		if err := server.Shutdown(shutdown); err != nil {
			// Requests still running when the time ran out are cut off; Render retries them.
			log.Printf("shutdown cut short: %v", err)
		}
	}()
	log.Printf("relay listening on %s", server.Addr)
	if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
	// ListenAndServe returns as soon as Shutdown starts; wait for in-flight deliveries to finish
	// so the pushes they start are counted before waiting on those.
	<-shutdownDone
	relay.sends.Wait()
}
