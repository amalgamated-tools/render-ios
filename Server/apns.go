package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"
)

// Push is one notification for one device.
type Push struct {
	Token      string
	Sandbox    bool
	CollapseID string
	Payload    []byte
}

// Pusher sends pushes. errGone means APNs no longer knows the device, so it should be dropped.
type Pusher interface {
	Send(ctx context.Context, p Push) error
}

var errGone = errors.New("device token is no longer valid")

// errTransient marks a failure worth retrying: a network error, a timeout, APNs throttling (429)
// or an APNs server error (5xx).
var errTransient = errors.New("transient")

const (
	apnsProduction = "https://api.push.apple.com"
	apnsSandbox    = "https://api.sandbox.push.apple.com"
)

// apnsClient authenticates with a token signed by the .p8 key, refreshed well inside the hour
// APNs allows, and sends over HTTP/2, which Go negotiates on its own for TLS.
type apnsClient struct {
	key        *ecdsa.PrivateKey
	keyID      string
	teamID     string
	topic      string // the app's bundle ID
	http       *http.Client
	production string
	sandbox    string

	mu       sync.Mutex
	token    string
	issuedAt time.Time
}

func newAPNsClient(p8PEM []byte, keyID, teamID, topic string) (*apnsClient, error) {
	block, _ := pem.Decode(p8PEM)
	if block == nil {
		return nil, errors.New("APNS_KEY is not a PEM .p8 key")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("APNS_KEY: %w", err)
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("APNS_KEY is not an EC key")
	}
	return &apnsClient{
		key: key, keyID: keyID, teamID: teamID, topic: topic,
		http:       &http.Client{Timeout: 15 * time.Second},
		production: apnsProduction, sandbox: apnsSandbox,
	}, nil
}

func (c *apnsClient) bearer(now time.Time) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && now.Sub(c.issuedAt) < 40*time.Minute {
		return c.token, nil
	}
	enc := base64.RawURLEncoding
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": c.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": c.teamID, "iat": now.Unix()})
	unsigned := enc.EncodeToString(header) + "." + enc.EncodeToString(claims)
	digest := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, digest[:])
	if err != nil {
		return "", err
	}
	// JWS wants the raw 32-byte r and s, not ASN.1.
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	c.token = unsigned + "." + enc.EncodeToString(sig)
	c.issuedAt = now
	return c.token, nil
}

func (c *apnsClient) Send(ctx context.Context, p Push) error {
	host := c.production
	if p.Sandbox {
		host = c.sandbox
	}
	bearer, err := c.bearer(time.Now())
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, host+"/3/device/"+p.Token, bytes.NewReader(p.Payload))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+bearer)
	req.Header.Set("apns-topic", c.topic)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	if p.CollapseID != "" {
		req.Header.Set("apns-collapse-id", p.CollapseID)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("%w: %w", errTransient, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return nil
	}
	var reason struct {
		Reason string `json:"reason"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&reason)
	if resp.StatusCode == http.StatusGone || reason.Reason == "BadDeviceToken" || reason.Reason == "Unregistered" {
		return errGone
	}
	err = fmt.Errorf("apns: status %d %s", resp.StatusCode, reason.Reason)
	if reason.Reason == "ExpiredProviderToken" {
		c.mu.Lock()
		c.token = ""
		c.mu.Unlock()
		// The next attempt signs a fresh token.
		return fmt.Errorf("%w: %w", errTransient, err)
	}
	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
		return fmt.Errorf("%w: %w", errTransient, err)
	}
	return err
}

// logPusher stands in when no APNs key is configured, so the relay can be deployed and receive
// deliveries before push is set up. It logs only that a push would have gone out.
type logPusher struct{ logf func(string, ...any) }

func (l logPusher) Send(_ context.Context, p Push) error {
	l.logf("apns not configured; would push event %s (sandbox=%t)", p.CollapseID, p.Sandbox)
	return nil
}
