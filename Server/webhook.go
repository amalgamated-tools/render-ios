package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Render signs deliveries with the Standard Webhooks scheme (https://www.standardwebhooks.com):
// HMAC-SHA256 over "{webhook-id}.{webhook-timestamp}.{body}", keyed with the base64 part of the
// "whsec_" secret, sent as one or more space-separated "v1,<base64>" values.

// maxClockSkew is how far a delivery's send time may be from now. Standard Webhooks suggests five
// minutes. It's checked against Webhook-Timestamp, the send time, not the event's own timestamp:
// Render resends old events with a fresh send time.
const maxClockSkew = 5 * time.Minute

var (
	errMissingHeaders = errors.New("missing webhook headers")
	errStale          = errors.New("webhook timestamp outside the allowed window")
	errBadSignature   = errors.New("no matching webhook signature")
	errBadSecret      = errors.New("webhook secret is not in whsec_ form")
)

func signingKey(secret string) ([]byte, error) {
	encoded, ok := strings.CutPrefix(secret, "whsec_")
	if !ok {
		return nil, errBadSecret
	}
	key, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(key) == 0 {
		return nil, errBadSecret
	}
	return key, nil
}

func sign(key []byte, id, timestamp string, body []byte) string {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(id + "." + timestamp + "."))
	mac.Write(body)
	return base64.StdEncoding.EncodeToString(mac.Sum(nil))
}

// verifyWebhook checks a delivery's signature and freshness, returning its webhook ID, which is
// the event ID and stays the same across Render's retries.
func verifyWebhook(secret string, header http.Header, body []byte, now time.Time) (string, error) {
	id := header.Get("Webhook-Id")
	timestamp := header.Get("Webhook-Timestamp")
	signatures := header.Get("Webhook-Signature")
	if id == "" || timestamp == "" || signatures == "" {
		return "", errMissingHeaders
	}
	seconds, err := strconv.ParseInt(timestamp, 10, 64)
	if err != nil {
		return "", errStale
	}
	sent := time.Unix(seconds, 0)
	if sent.Before(now.Add(-maxClockSkew)) || sent.After(now.Add(maxClockSkew)) {
		return "", errStale
	}
	key, err := signingKey(secret)
	if err != nil {
		return "", err
	}
	expected := []byte(sign(key, id, timestamp, body))
	for _, candidate := range strings.Fields(signatures) {
		version, value, ok := strings.Cut(candidate, ",")
		if ok && version == "v1" && hmac.Equal([]byte(value), expected) {
			return id, nil
		}
	}
	return "", errBadSignature
}
