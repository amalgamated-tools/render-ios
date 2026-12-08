package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// fakeRenderAPI serves /owners and /webhooks in pages of 100 with cursors, as Render does.
func fakeRenderAPI(t *testing.T, owners []string, hooks map[string]string, adminCred string) *renderClient {
	page := func(w http.ResponseWriter, r *http.Request, kind string, items []map[string]string) {
		start := 0
		if c := r.URL.Query().Get("cursor"); c != "" {
			fmt.Sscanf(c, "c%d", &start)
			start++
		}
		var out []map[string]any
		for i := start; i < len(items) && len(out) < 100; i++ {
			out = append(out, map[string]any{"cursor": fmt.Sprintf("c%d", i), kind: items[i]})
		}
		_ = json.NewEncoder(w).Encode(out)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		cred := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if cred == "bad" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/owners":
			var items []map[string]string
			for _, id := range owners {
				items = append(items, map[string]string{"id": id})
			}
			page(w, r, "owner", items)
		case "/webhooks":
			if cred != adminCred {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			var items []map[string]string
			for url, s := range hooks {
				items = append(items, map[string]string{"url": url, "secret": s})
			}
			page(w, r, "webhook", items)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)
	return newRenderClient(server.URL)
}

func TestIsMemberFollowsCursors(t *testing.T) {
	var owners []string
	for i := range 150 {
		owners = append(owners, fmt.Sprintf("tea-%03d", i))
	}
	c := fakeRenderAPI(t, owners, nil, "")
	for id, want := range map[string]bool{"tea-000": true, "tea-149": true, "tea-150": false} {
		got, err := c.IsMember(context.Background(), "ok", id)
		if err != nil || got != want {
			t.Fatalf("%s: got %v, %v", id, got, err)
		}
	}
	if got, err := c.IsMember(context.Background(), "bad", "tea-000"); got || err != nil {
		t.Fatalf("rejected credential: got %v, %v", got, err)
	}
}

func TestWebhookSecret(t *testing.T) {
	c := fakeRenderAPI(t, nil, map[string]string{"https://other/hooks/x": "whsec_other", "https://relay/hooks/tea-1": "whsec_ours"}, "admin")
	got, err := c.WebhookSecret(context.Background(), "admin", "tea-1", "https://relay/hooks/tea-1")
	if err != nil || got != "whsec_ours" {
		t.Fatalf("got %q, %v", got, err)
	}
	if _, err := c.WebhookSecret(context.Background(), "admin", "tea-1", "https://relay/hooks/tea-2"); !errors.Is(err, errNoWebhook) {
		t.Fatalf("missing webhook: %v", err)
	}
	if _, err := c.WebhookSecret(context.Background(), "member", "tea-1", "https://relay/hooks/tea-1"); !errors.Is(err, errUnauthorized) {
		t.Fatalf("member: %v", err)
	}
}

func TestSealerRoundTripsAndRejectsTampering(t *testing.T) {
	key := base64.StdEncoding.EncodeToString(make([]byte, 32))
	s, err := newSealer(key)
	if err != nil {
		t.Fatal(err)
	}
	sealed, _ := s.seal("whsec_abc")
	if strings.Contains(string(sealed), "whsec_abc") {
		t.Fatal("sealed value holds the plain secret")
	}
	if got, err := s.open(sealed); err != nil || got != "whsec_abc" {
		t.Fatalf("got %q, %v", got, err)
	}
	sealed[len(sealed)-1] ^= 1
	if _, err := s.open(sealed); err == nil {
		t.Fatal("opened a tampered value")
	}
	if _, err := newSealer("c2hvcnQ="); err == nil {
		t.Fatal("accepted a short key")
	}
}

func testAPNs(t *testing.T, handler http.HandlerFunc) (*apnsClient, *ecdsa.PrivateKey) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	p8 := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	c, err := newAPNsClient(p8, "KEY123", "TEAM456", "com.example.app")
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	c.production, c.sandbox = server.URL+"/prod", server.URL+"/sandbox"
	return c, key
}

func TestAPNsRequestIsSignedAndRouted(t *testing.T) {
	var seen *http.Request
	c, key := testAPNs(t, func(w http.ResponseWriter, r *http.Request) { seen = r })
	if err := c.Send(context.Background(), Push{Token: "abcd", Sandbox: true, CollapseID: "evt-1", Payload: []byte(`{}`)}); err != nil {
		t.Fatal(err)
	}
	if seen.URL.Path != "/sandbox/3/device/abcd" || seen.Header.Get("apns-topic") != "com.example.app" || seen.Header.Get("apns-collapse-id") != "evt-1" {
		t.Fatalf("request %s %v", seen.URL.Path, seen.Header)
	}
	parts := strings.Split(strings.TrimPrefix(seen.Header.Get("authorization"), "bearer "), ".")
	if len(parts) != 3 {
		t.Fatalf("not a JWT: %v", parts)
	}
	header, _ := base64.RawURLEncoding.DecodeString(parts[0])
	claims, _ := base64.RawURLEncoding.DecodeString(parts[1])
	if !strings.Contains(string(header), `"kid":"KEY123"`) || !strings.Contains(string(claims), `"iss":"TEAM456"`) {
		t.Fatalf("header %s claims %s", header, claims)
	}
	sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if len(sig) != 64 || !ecdsa.Verify(&key.PublicKey, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("JWT signature doesn't verify against the key")
	}
}

func TestAPNsReusesTheTokenThenRefreshesIt(t *testing.T) {
	c, _ := testAPNs(t, func(http.ResponseWriter, *http.Request) {})
	start := time.Now()
	first, _ := c.bearer(start)
	again, _ := c.bearer(start.Add(30 * time.Minute))
	later, _ := c.bearer(start.Add(45 * time.Minute))
	if first != again || first == later {
		t.Fatal("token not reused within 40 minutes, or not refreshed after")
	}
}

func TestAPNsErrors(t *testing.T) {
	for status, reason := range map[int]string{410: "Unregistered", 400: "BadDeviceToken"} {
		c, _ := testAPNs(t, func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(status)
			fmt.Fprintf(w, `{"reason":%q}`, reason)
		})
		if err := c.Send(context.Background(), Push{Token: "abcd"}); !errors.Is(err, errGone) {
			t.Fatalf("%s: %v", reason, err)
		}
	}
	c, _ := testAPNs(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(429)
		fmt.Fprint(w, `{"reason":"TooManyRequests"}`)
	})
	if err := c.Send(context.Background(), Push{Token: "abcd"}); err == nil || errors.Is(err, errGone) || !errors.Is(err, errTransient) {
		t.Fatalf("a busy APNs should be retried, not drop the device: %v", err)
	}
	for status, want := range map[int]bool{500: true, 503: true, 400: false, 403: false} {
		c, _ := testAPNs(t, func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(status)
			fmt.Fprint(w, `{"reason":"Something"}`)
		})
		if err := c.Send(context.Background(), Push{Token: "abcd"}); errors.Is(err, errTransient) != want {
			t.Fatalf("status %d: transient=%v, want %v (%v)", status, !want, want, err)
		}
	}
}
