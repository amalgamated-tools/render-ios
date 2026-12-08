package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	owner   = "tea-test0000000000000000"
	admin   = "rnd_admin"
	member  = "rnd_member"
	outside = "rnd_outsider"
	secret  = "whsec_" + "c2lnbmluZy1rZXktZm9yLXRoZS1yZWxheS10ZXN0cw=="
	tokenA  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	tokenB  = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	base    = "https://relay.example"
)

// fakeRender treats admin and member as in the workspace, and only admin as able to read webhooks.
type fakeRender struct {
	webhookURL string // "" when the admin hasn't created the webhook
	credsSeen  []string
	mu         sync.Mutex
}

func (f *fakeRender) IsMember(_ context.Context, cred, ownerID string) (bool, error) {
	f.mu.Lock()
	f.credsSeen = append(f.credsSeen, cred)
	f.mu.Unlock()
	return ownerID == owner && (cred == admin || cred == member), nil
}

func (f *fakeRender) WebhookSecret(_ context.Context, cred, ownerID, hookURL string) (string, error) {
	if cred != admin {
		return "", errUnauthorized
	}
	if f.webhookURL != hookURL {
		return "", errNoWebhook
	}
	return secret, nil
}

type fakePusher struct {
	mu   sync.Mutex
	sent []Push
	gone map[string]bool
	// flaky counts the transient failures left for a token before it succeeds.
	flaky map[string]int
	// hang makes sends to a token wait until their context ends.
	hang map[string]bool
}

func (f *fakePusher) Send(ctx context.Context, p Push) error {
	f.mu.Lock()
	hang := f.hang[p.Token]
	f.mu.Unlock()
	if hang {
		<-ctx.Done()
		return fmt.Errorf("%w: %w", errTransient, ctx.Err())
	}
	if err := ctx.Err(); err != nil {
		// A real request fails at once on an expired deadline.
		return fmt.Errorf("%w: %w", errTransient, err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.flaky[p.Token] > 0 {
		f.flaky[p.Token]--
		return fmt.Errorf("%w: apns: status 503", errTransient)
	}
	f.sent = append(f.sent, p)
	if f.gone[p.Token] {
		return errGone
	}
	return nil
}

func (f *fakePusher) tokens() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for _, p := range f.sent {
		out = append(out, p.Token)
	}
	return out
}

type harness struct {
	t      *testing.T
	relay  *Relay
	store  *memoryStore
	render *fakeRender
	pusher *fakePusher
	now    time.Time
}

func newHarness(t *testing.T) *harness {
	h := &harness{
		t:      t,
		store:  newMemoryStore(),
		render: &fakeRender{webhookURL: base + "/hooks/" + owner},
		pusher: &fakePusher{gone: map[string]bool{}, flaky: map[string]int{}, hang: map[string]bool{}},
		now:    time.Unix(1_750_000_000, 0),
	}
	h.relay = &Relay{store: h.store, render: h.render, pusher: h.pusher, baseURL: base + "/", now: func() time.Time { return h.now }, logf: t.Logf}
	return h
}

func (h *harness) do(method, path, cred string, body any) *httptest.ResponseRecorder {
	var reader *bytes.Reader
	if body != nil {
		data, _ := json.Marshal(body)
		reader = bytes.NewReader(data)
	} else {
		reader = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, path, reader)
	if cred != "" {
		req.Header.Set("Authorization", "Bearer "+cred)
	}
	rec := httptest.NewRecorder()
	h.relay.Handler().ServeHTTP(rec, req)
	return rec
}

func (h *harness) expect(rec *httptest.ResponseRecorder, status int) {
	h.t.Helper()
	if rec.Code != status {
		h.t.Fatalf("status %d, want %d: %s", rec.Code, status, rec.Body.String())
	}
}

func (h *harness) enable() {
	h.t.Helper()
	h.expect(h.do("PUT", "/workspaces/"+owner, admin, nil), http.StatusNoContent)
}

func (h *harness) register(cred, token string, services ...string) *httptest.ResponseRecorder {
	return h.do("PUT", "/workspaces/"+owner+"/devices/"+token, cred, deviceRequest{ServiceIDs: services})
}

// deliver signs and posts a webhook body the way Render does.
func (h *harness) deliver(eventID, eventType, serviceID, status string) *httptest.ResponseRecorder {
	body, _ := json.Marshal(map[string]any{
		"type":      eventType,
		"timestamp": "2025-02-25T16:22:19.979294509Z",
		"data":      map[string]string{"id": eventID, "serviceId": serviceID, "serviceName": "secret-project-name", "status": status},
	})
	key, _ := signingKey(secret)
	ts := strconv.FormatInt(h.now.Unix(), 10)
	req := httptest.NewRequest("POST", "/hooks/"+owner, bytes.NewReader(body))
	req.Header.Set("Webhook-Id", eventID)
	req.Header.Set("Webhook-Timestamp", ts)
	req.Header.Set("Webhook-Signature", "v1,"+sign(key, eventID, ts, body))
	rec := httptest.NewRecorder()
	h.relay.Handler().ServeHTTP(rec, req)
	h.relay.sends.Wait()
	return rec
}

func TestEnableReadsTheSecretWithTheAdminsCredential(t *testing.T) {
	h := newHarness(t)
	h.enable()
	got, _ := h.store.WorkspaceSecret(context.Background(), owner)
	if got != secret {
		t.Fatalf("stored %q", got)
	}
}

func TestEnableRefusals(t *testing.T) {
	h := newHarness(t)
	h.expect(h.do("PUT", "/workspaces/"+owner, "", nil), http.StatusUnauthorized)
	h.expect(h.do("PUT", "/workspaces/"+owner, outside, nil), http.StatusForbidden)
	h.expect(h.do("PUT", "/workspaces/"+owner, member, nil), http.StatusForbidden)
	h.render.webhookURL = "https://somewhere-else.example/hooks/" + owner
	h.expect(h.do("PUT", "/workspaces/"+owner, admin, nil), http.StatusConflict)
	if got, _ := h.store.WorkspaceSecret(context.Background(), owner); got != "" {
		t.Fatal("a refused enable stored a secret")
	}
}

func TestStatusTellsAMemberWhetherPushIsOn(t *testing.T) {
	h := newHarness(t)
	var status struct{ Enabled bool }
	_ = json.Unmarshal(h.do("GET", "/workspaces/"+owner, member, nil).Body.Bytes(), &status)
	if status.Enabled {
		t.Fatal("enabled before the admin turned it on")
	}
	h.enable()
	_ = json.Unmarshal(h.do("GET", "/workspaces/"+owner, member, nil).Body.Bytes(), &status)
	if !status.Enabled {
		t.Fatal("not enabled after the admin turned it on")
	}
	h.expect(h.do("GET", "/workspaces/"+owner, outside, nil), http.StatusForbidden)
}

func TestRegisterNeedsMembershipAndAnEnabledWorkspace(t *testing.T) {
	h := newHarness(t)
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusConflict)
	h.enable()
	h.expect(h.register(outside, tokenA, "srv-1"), http.StatusForbidden)
	h.expect(h.register(member, "not-hex", "srv-1"), http.StatusBadRequest)
	h.expect(h.register(member, tokenA, "srv 1"), http.StatusBadRequest)
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
}

func TestFailureReachesOnlyDevicesWatchingTheService(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1", "srv-2"), http.StatusNoContent)
	h.expect(h.register(admin, tokenB, "srv-2"), http.StatusNoContent)

	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusNoContent)
	if got := h.pusher.tokens(); len(got) != 1 || got[0] != tokenA {
		t.Fatalf("pushed to %v", got)
	}
	push := h.pusher.sent[0]
	if push.CollapseID != "evt-1" {
		t.Fatalf("collapse ID %q", push.CollapseID)
	}
	if strings.Contains(string(push.Payload), "secret-project-name") {
		t.Fatal("the service name went into the push")
	}
	var payload struct {
		APS       map[string]any `json:"aps"`
		ServiceID string         `json:"serviceID"`
		EventID   string         `json:"eventID"`
		OwnerID   string         `json:"ownerID"`
	}
	_ = json.Unmarshal(push.Payload, &payload)
	if payload.APS["mutable-content"] != float64(1) || payload.ServiceID != "srv-1" || payload.EventID != "evt-1" || payload.OwnerID != owner {
		t.Fatalf("payload %s", push.Payload)
	}
	// Decoding ignores key case, so the exact keys the app's router reads are checked as text.
	for _, key := range []string{`"serviceID":`, `"eventID":`, `"ownerID":`} {
		if !strings.Contains(string(push.Payload), key) {
			t.Fatalf("payload %s is missing %s", push.Payload, key)
		}
	}
}

func TestOnlyFailuresArePushed(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	for i, c := range []struct{ typ, status string }{
		{"deploy_ended", "succeeded"},
		{"deploy_ended", "canceled"},
		{"deploy_started", ""},
		{"build_ended", "failed"}, // the app doesn't alert on these yet
		{"deploy_ended", "failed"},
		{"service_suspended", ""},
	} {
		h.expect(h.deliver(fmt.Sprintf("evt-%d", i), c.typ, "srv-1", c.status), http.StatusNoContent)
	}
	if got := len(h.pusher.sent); got != 2 {
		t.Fatalf("%d pushes, want 2", got)
	}
}

func TestRetriedDeliveryPushesOnce(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusNoContent)
	h.now = h.now.Add(time.Minute)
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusNoContent)
	if got := len(h.pusher.sent); got != 1 {
		t.Fatalf("%d pushes, want 1", got)
	}
}

// flakyDevices fails the first device lookup, the way a dropped database connection would.
type flakyDevices struct {
	*memoryStore
	failed bool
}

func (f *flakyDevices) DevicesWatching(ctx context.Context, ownerID, serviceID string, since time.Time) ([]Device, error) {
	if !f.failed {
		f.failed = true
		return nil, errors.New("connection reset")
	}
	return f.memoryStore.DevicesWatching(ctx, ownerID, serviceID, since)
}

func TestFailedDeviceLookupLeavesTheRetryToPush(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.relay.store = &flakyDevices{memoryStore: h.store}
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusInternalServerError)
	h.now = h.now.Add(time.Minute)
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusNoContent)
	if got := len(h.pusher.sent); got != 1 {
		t.Fatalf("%d pushes, want 1", got)
	}
}

func TestDeliveriesThatAreNotFromRender(t *testing.T) {
	h := newHarness(t)
	// Push not turned on: nothing to check a signature with.
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusGone)

	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	body := []byte(`{"type":"server_failed","data":{"id":"evt-2","serviceId":"srv-1"}}`)
	req := httptest.NewRequest("POST", "/hooks/"+owner, bytes.NewReader(body))
	req.Header.Set("Webhook-Id", "evt-2")
	req.Header.Set("Webhook-Timestamp", strconv.FormatInt(h.now.Unix(), 10))
	req.Header.Set("Webhook-Signature", "v1,"+base64.StdEncoding.EncodeToString(make([]byte, 32)))
	rec := httptest.NewRecorder()
	h.relay.Handler().ServeHTTP(rec, req)
	h.expect(rec, http.StatusUnauthorized)
	if len(h.pusher.sent) != 0 {
		t.Fatal("pushed a forged delivery")
	}
	// A forged delivery mustn't use up the event ID for the real one.
	h.expect(h.deliver("evt-2", "server_failed", "srv-1", ""), http.StatusNoContent)
	if len(h.pusher.sent) != 1 {
		t.Fatal("the real delivery didn't push")
	}
}

func TestUninstalledDeviceIsDropped(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.pusher.gone[tokenA] = true
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if left, _ := h.store.DevicesWatching(context.Background(), owner, "srv-1", time.Time{}); len(left) != 0 {
		t.Fatalf("still registered: %v", left)
	}
}

func TestUnregisterNeedsOnlyTheToken(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	// Someone removed from the team can still turn their pushes off.
	h.expect(h.do("DELETE", "/workspaces/"+owner+"/devices/"+tokenA, "", nil), http.StatusNoContent)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 0 {
		t.Fatal("pushed to an unregistered device")
	}
}

func TestDisableNeedsAnAdminAndDropsEveryDevice(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.expect(h.do("DELETE", "/workspaces/"+owner, member, nil), http.StatusForbidden)
	// The admin may have deleted the webhook first.
	h.render.webhookURL = ""
	h.expect(h.do("DELETE", "/workspaces/"+owner, admin, nil), http.StatusNoContent)
	if left, _ := h.store.DevicesWatching(context.Background(), owner, "srv-1", time.Time{}); len(left) != 0 {
		t.Fatalf("devices left: %v", left)
	}
	h.expect(h.deliver("evt-1", "server_failed", "srv-1", ""), http.StatusGone)
}

func TestReregisteringReplacesTheWatchlist(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.expect(h.register(member, tokenA, "srv-2"), http.StatusNoContent)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	h.deliver("evt-2", "server_failed", "srv-2", "")
	if len(h.pusher.sent) != 1 || h.pusher.sent[0].CollapseID != "evt-2" {
		t.Fatalf("pushes %v", h.pusher.sent)
	}
}

func TestPayloadCarriesTheEventsID(t *testing.T) {
	var d delivery
	d.Type, d.Data.ID, d.Data.ServiceID = "server_failed", "evt-from-data", "srv-1"
	var got map[string]any
	_ = json.Unmarshal(thinPayload(owner, "msg-header", d), &got)
	if got["eventID"] != "evt-from-data" {
		t.Fatalf("eventID %v, want the event's own ID", got["eventID"])
	}
	d.Data.ID = ""
	_ = json.Unmarshal(thinPayload(owner, "msg-header", d), &got)
	if got["eventID"] != "msg-header" {
		t.Fatalf("eventID %v, want the Webhook-Id fallback", got["eventID"])
	}
}

func TestLapsedRegistrationGetsNoPush(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.now = h.now.Add(deviceLease + time.Minute)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 0 {
		t.Fatalf("pushed to a lapsed registration: %v", h.pusher.sent)
	}
	// Opening the app renews it.
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.deliver("evt-2", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 1 {
		t.Fatalf("%d pushes after renewing, want 1", len(h.pusher.sent))
	}
}

func TestRefusedRegistrationDropsTheOldOne(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	// The member was removed from the workspace; their next launch is refused.
	h.expect(h.register(outside, tokenA, "srv-1"), http.StatusForbidden)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 0 {
		t.Fatalf("pushed to a removed member: %v", h.pusher.sent)
	}
}

func TestTransientPushFailureIsRetried(t *testing.T) {
	saved := pushBackoff
	pushBackoff = []time.Duration{time.Millisecond, time.Millisecond}
	t.Cleanup(func() { pushBackoff = saved })
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.pusher.flaky[tokenA] = 2
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 1 {
		t.Fatalf("%d pushes after two transient failures, want 1", len(h.pusher.sent))
	}
}

func TestSlowPhoneDoesntStarveTheOthers(t *testing.T) {
	savedBudget := pushBudget
	pushBudget = 200 * time.Millisecond
	t.Cleanup(func() { pushBudget = savedBudget })
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.expect(h.register(admin, tokenB, "srv-1"), http.StatusNoContent)
	h.pusher.hang[tokenA] = true // sorts first, so a shared sequential budget would starve tokenB
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if got := h.pusher.tokens(); len(got) != 1 || got[0] != tokenB {
		t.Fatalf("pushes %v, want only tokenB", got)
	}
}

func TestRetryADayLaterIsStillARepeat(t *testing.T) {
	h := newHarness(t)
	h.enable()
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	h.now = h.now.Add(25 * time.Hour)
	if err := h.store.ForgetEventsBefore(context.Background(), h.now.Add(-eventRetention)); err != nil {
		t.Fatal(err)
	}
	h.expect(h.register(member, tokenA, "srv-1"), http.StatusNoContent)
	h.deliver("evt-1", "server_failed", "srv-1", "")
	if len(h.pusher.sent) != 1 {
		t.Fatalf("%d pushes, want 1", len(h.pusher.sent))
	}
}
