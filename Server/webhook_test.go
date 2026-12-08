package main

import (
	"errors"
	"net/http"
	"testing"
	"time"
)

// The vector from the Standard Webhooks reference libraries' tests.
const (
	vectorSecret    = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
	vectorID        = "msg_p5jXN8AQM9LWM0D4loKWxJek"
	vectorTimestamp = "1614265330"
	vectorBody      = `{"test": 2432232314}`
	vectorSignature = "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="
)

var vectorTime = time.Unix(1614265330, 0)

func vectorHeaders(signature string) http.Header {
	h := http.Header{}
	h.Set("Webhook-Id", vectorID)
	h.Set("Webhook-Timestamp", vectorTimestamp)
	h.Set("Webhook-Signature", signature)
	return h
}

func TestVerifyWebhookMatchesStandardVector(t *testing.T) {
	id, err := verifyWebhook(vectorSecret, vectorHeaders(vectorSignature), []byte(vectorBody), vectorTime)
	if err != nil || id != vectorID {
		t.Fatalf("got %q, %v", id, err)
	}
}

func TestVerifyWebhookAcceptsAnyOfSeveralSignatures(t *testing.T) {
	// During a secret rotation the header carries one signature per secret.
	h := vectorHeaders("v1,bm90LXRoZS1yaWdodC1vbmU= " + vectorSignature)
	if _, err := verifyWebhook(vectorSecret, h, []byte(vectorBody), vectorTime); err != nil {
		t.Fatal(err)
	}
}

func TestVerifyWebhookRejects(t *testing.T) {
	cases := map[string]struct {
		secret string
		header http.Header
		body   string
		now    time.Time
		want   error
	}{
		"changed body":          {vectorSecret, vectorHeaders(vectorSignature), `{"test": 2432232315}`, vectorTime, errBadSignature},
		"other secret":          {"whsec_" + "c2VjcmV0LXRoYXQtaXMtbm90LXRoZS1zYW1l", vectorHeaders(vectorSignature), vectorBody, vectorTime, errBadSignature},
		"unknown version":       {vectorSecret, vectorHeaders("v2,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="), vectorBody, vectorTime, errBadSignature},
		"sent six minutes ago":  {vectorSecret, vectorHeaders(vectorSignature), vectorBody, vectorTime.Add(6 * time.Minute), errStale},
		"sent from the future":  {vectorSecret, vectorHeaders(vectorSignature), vectorBody, vectorTime.Add(-6 * time.Minute), errStale},
		"no signature":          {vectorSecret, vectorHeaders(""), vectorBody, vectorTime, errMissingHeaders},
		"secret without prefix": {"MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw", vectorHeaders(vectorSignature), vectorBody, vectorTime, errBadSecret},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := verifyWebhook(c.secret, c.header, []byte(c.body), c.now); !errors.Is(err, c.want) {
				t.Fatalf("got %v, want %v", err, c.want)
			}
		})
	}
}

func TestVerifyWebhookAllowsFourMinutesOfSkew(t *testing.T) {
	if _, err := verifyWebhook(vectorSecret, vectorHeaders(vectorSignature), []byte(vectorBody), vectorTime.Add(4*time.Minute)); err != nil {
		t.Fatal(err)
	}
}
