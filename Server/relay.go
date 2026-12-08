package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"
)

// alertTypes are the webhook events worth a push. They match FailureWatcher.selfDescribingFailures
// in the app, so push and polling alert on the same things. Render has no webhook event for high
// disk usage, so that alert stays polling-only. deploy_ended counts only when it failed.
var alertTypes = map[string]bool{
	"server_failed":              true,
	"server_hardware_failure":    true,
	"image_pull_failed":          true,
	"artifact_fetch_failed":      true,
	"commit_ignored":             true,
	"pipeline_minutes_exhausted": true,
	"service_suspended":          true,
}

// eventRetention is how long a delivered event ID is remembered. Render signs each retry afresh,
// so the five-minute freshness check doesn't stop a late one; a claimed ID has to outlive Render's
// whole retry schedule, which runs for about a day.
const eventRetention = 48 * time.Hour

// deviceLease is how long a registration lasts without renewal. The app renews it on every launch,
// and each renewal re-checks workspace membership, so a removed member stops getting pushes once
// the lease runs out.
const deviceLease = 30 * 24 * time.Hour

// Delivery limits: how many phones are pushed to at once, the budget each phone gets in total, and
// how long to wait before each retry of a transient APNs failure.
const pushConcurrency = 8

// Variables so the tests can shorten them.
var (
	pushBudget  = 30 * time.Second
	pushBackoff = []time.Duration{time.Second, 3 * time.Second}
)

type Relay struct {
	store   Store
	render  RenderAPI
	pusher  Pusher
	baseURL string // the relay's public URL, which webhook URLs are built from
	now     func() time.Time
	logf    func(string, ...any)
	sends   sync.WaitGroup
}

func (r *Relay) hookURL(ownerID string) string {
	return strings.TrimRight(r.baseURL, "/") + "/hooks/" + ownerID
}

func (r *Relay) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("POST /hooks/{owner}", r.receive)
	mux.HandleFunc("GET /workspaces/{owner}", r.workspaceStatus)
	mux.HandleFunc("PUT /workspaces/{owner}", r.enableWorkspace)
	mux.HandleFunc("DELETE /workspaces/{owner}", r.disableWorkspace)
	mux.HandleFunc("PUT /workspaces/{owner}/devices/{token}", r.registerDevice)
	mux.HandleFunc("DELETE /workspaces/{owner}/devices/{token}", r.unregisterDevice)
	return mux
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"message": message})
}

func validOwner(id string) bool {
	return len(id) > 4 && len(id) <= 64 && (strings.HasPrefix(id, "tea-") || strings.HasPrefix(id, "usr-")) && !strings.ContainsAny(id, "/?#")
}

func validToken(token string) bool {
	if len(token) < 32 || len(token) > 200 {
		return false
	}
	_, err := hex.DecodeString(token)
	return err == nil
}

func credential(req *http.Request) string {
	value, ok := strings.CutPrefix(req.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	return strings.TrimSpace(value)
}

// member checks the caller's credential against the workspace and answers for them if it fails.
func (r *Relay) member(w http.ResponseWriter, req *http.Request, owner string) (string, bool) {
	cred, ok, _ := r.memberOrRefused(w, req, owner)
	return cred, ok
}

// memberOrRefused is member, also reporting whether Render said the credential can't see the
// workspace, as opposed to the check not happening at all.
func (r *Relay) memberOrRefused(w http.ResponseWriter, req *http.Request, owner string) (cred string, ok, refused bool) {
	if !validOwner(owner) {
		fail(w, http.StatusNotFound, "unknown workspace")
		return "", false, false
	}
	cred = credential(req)
	if cred == "" {
		fail(w, http.StatusUnauthorized, "missing Render credential")
		return "", false, false
	}
	ok, err := r.render.IsMember(req.Context(), cred, owner)
	if err != nil {
		r.logf("membership check failed: %v", err)
		fail(w, http.StatusBadGateway, "couldn't reach Render to check access")
		return "", false, false
	}
	if !ok {
		fail(w, http.StatusForbidden, "this credential can't see that workspace")
		return "", false, true
	}
	return cred, true, false
}

// workspaceStatus tells a member whether an admin has turned push on, so the app can show
// "Ask a workspace admin" rather than a switch that fails.
func (r *Relay) workspaceStatus(w http.ResponseWriter, req *http.Request) {
	owner := req.PathValue("owner")
	if _, ok := r.member(w, req, owner); !ok {
		return
	}
	secret, err := r.store.WorkspaceSecret(req.Context(), owner)
	if err != nil {
		r.logf("reading workspace: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't read the workspace")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"enabled": secret != "", "webhookURL": r.hookURL(owner)})
}

// enableWorkspace is called by an admin after their app has created the webhook. The relay reads
// the webhook's secret itself, with the caller's credential, rather than taking it from the
// request: that proves the caller can manage the workspace's webhooks and that the secret is real,
// so a member can't swap in a bad one. The credential is used for these calls only.
func (r *Relay) enableWorkspace(w http.ResponseWriter, req *http.Request) {
	owner := req.PathValue("owner")
	cred, ok := r.member(w, req, owner)
	if !ok {
		return
	}
	secret, err := r.render.WebhookSecret(req.Context(), cred, owner, r.hookURL(owner))
	switch {
	case errors.Is(err, errUnauthorized):
		fail(w, http.StatusForbidden, "only a workspace admin can turn on push")
		return
	case errors.Is(err, errNoWebhook):
		fail(w, http.StatusConflict, "the workspace has no webhook pointing at "+r.hookURL(owner))
		return
	case err != nil:
		r.logf("reading webhooks: %v", err)
		fail(w, http.StatusBadGateway, "couldn't read the workspace's webhooks")
		return
	}
	if _, err := signingKey(secret); err != nil {
		fail(w, http.StatusBadGateway, "Render returned a secret in an unexpected form")
		return
	}
	if err := r.store.PutWorkspace(req.Context(), owner, secret); err != nil {
		r.logf("saving workspace: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't save the workspace")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// disableWorkspace forgets the secret and every member's devices. It needs the same admin rights
// as turning push on; an admin who has already deleted the webhook still passes.
func (r *Relay) disableWorkspace(w http.ResponseWriter, req *http.Request) {
	owner := req.PathValue("owner")
	cred, ok := r.member(w, req, owner)
	if !ok {
		return
	}
	_, err := r.render.WebhookSecret(req.Context(), cred, owner, r.hookURL(owner))
	switch {
	case errors.Is(err, errUnauthorized):
		fail(w, http.StatusForbidden, "only a workspace admin can turn off push for everyone")
		return
	case err != nil && !errors.Is(err, errNoWebhook):
		r.logf("reading webhooks: %v", err)
		fail(w, http.StatusBadGateway, "couldn't read the workspace's webhooks")
		return
	}
	if err := r.store.DeleteWorkspace(req.Context(), owner); err != nil {
		r.logf("deleting workspace: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't delete the workspace")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type deviceRequest struct {
	Sandbox    bool     `json:"sandbox"`
	ServiceIDs []string `json:"serviceIds"`
}

const maxWatched = 500

func (r *Relay) registerDevice(w http.ResponseWriter, req *http.Request) {
	owner, token := req.PathValue("owner"), req.PathValue("token")
	if !validToken(token) {
		fail(w, http.StatusBadRequest, "not an APNs device token")
		return
	}
	_, ok, refused := r.memberOrRefused(w, req, owner)
	if refused {
		// Someone removed from the workspace. Their phone stops getting its pushes now rather than
		// when the lease runs out.
		if err := r.store.DeleteDevice(req.Context(), owner, token); err != nil {
			r.logf("deleting a refused device: %v", err)
		}
	}
	if !ok {
		return
	}
	var body deviceRequest
	if err := json.NewDecoder(io.LimitReader(req.Body, 64<<10)).Decode(&body); err != nil {
		fail(w, http.StatusBadRequest, "body must be {\"sandbox\": bool, \"serviceIds\": [string]}")
		return
	}
	if len(body.ServiceIDs) > maxWatched {
		fail(w, http.StatusBadRequest, "too many watched services")
		return
	}
	for _, id := range body.ServiceIDs {
		if len(id) == 0 || len(id) > 64 || strings.ContainsAny(id, " /") {
			fail(w, http.StatusBadRequest, "not a service ID: "+id)
			return
		}
	}
	secret, err := r.store.WorkspaceSecret(req.Context(), owner)
	if err != nil {
		r.logf("reading workspace: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't read the workspace")
		return
	}
	if secret == "" {
		fail(w, http.StatusConflict, "push isn't turned on for this workspace; ask a workspace admin")
		return
	}
	device := Device{OwnerID: owner, Token: token, Sandbox: body.Sandbox, ServiceIDs: body.ServiceIDs, RenewedAt: r.now()}
	if err := r.store.PutDevice(req.Context(), device); err != nil {
		r.logf("saving device: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't save the device")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// unregisterDevice needs only the device token, which only the device knows, so someone who has
// lost access to the workspace can still turn their pushes off.
func (r *Relay) unregisterDevice(w http.ResponseWriter, req *http.Request) {
	owner, token := req.PathValue("owner"), req.PathValue("token")
	if !validOwner(owner) || !validToken(token) {
		fail(w, http.StatusBadRequest, "bad workspace or device token")
		return
	}
	if err := r.store.DeleteDevice(req.Context(), owner, token); err != nil {
		r.logf("deleting device: %v", err)
		fail(w, http.StatusInternalServerError, "couldn't delete the device")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type delivery struct {
	Type string `json:"type"`
	Data struct {
		ID        string `json:"id"`
		ServiceID string `json:"serviceId"`
		Status    string `json:"status"`
	} `json:"data"`
}

func alerts(d delivery) bool {
	if d.Type == "deploy_ended" {
		return d.Data.Status == "failed"
	}
	return alertTypes[d.Type]
}

// receive handles a webhook delivery. Anything the relay won't act on gets a quick 2xx so Render
// doesn't retry it. The body includes the service name; it's never stored or logged.
func (r *Relay) receive(w http.ResponseWriter, req *http.Request) {
	owner := req.PathValue("owner")
	if !validOwner(owner) {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	body, err := io.ReadAll(io.LimitReader(req.Body, 256<<10))
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	secret, err := r.store.WorkspaceSecret(req.Context(), owner)
	if err != nil {
		r.logf("reading workspace: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	if secret == "" {
		// A webhook left behind after push was turned off. Nothing to check it against.
		w.WriteHeader(http.StatusGone)
		return
	}
	eventID, err := verifyWebhook(secret, req.Header, body, r.now())
	if err != nil {
		r.logf("rejected delivery for %s: %v", owner, err)
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	var d delivery
	_ = json.Unmarshal(body, &d)
	r.logf("accepted %s %s for %s", d.Type, eventID, owner)
	if d.Data.ServiceID == "" || !alerts(d) {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	// Read the devices before claiming the event: a claim followed by a failed read would answer
	// 500, and Render's retry would then find the event claimed and push nothing.
	devices, err := r.store.DevicesWatching(req.Context(), owner, d.Data.ServiceID, r.now().Add(-deviceLease))
	if err != nil {
		r.logf("reading devices: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	if len(devices) == 0 {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	fresh, err := r.store.ClaimEvent(req.Context(), eventID, r.now())
	if err != nil {
		r.logf("claiming event: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
	if !fresh {
		return
	}
	payload := thinPayload(owner, eventID, d)
	// Answer Render first; APNs can be slow, and Render times deliveries out.
	r.sends.Add(1)
	go func() {
		defer r.sends.Done()
		r.push(context.Background(), devices, eventID, payload)
	}()
}

// thinPayload carries IDs only. The app's Notification Service Extension fills in the service
// name and cause from Render's API, so no names pass through APNs from the relay.
func thinPayload(owner, eventID string, d delivery) []byte {
	// The app matches this against the events API's ID to skip alerts it already showed. The
	// event's own ID is that one; the delivery's Webhook-Id is only a fallback.
	if d.Data.ID != "" {
		eventID = d.Data.ID
	}
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert":           map[string]string{"title": "Render", "body": "A watched service needs attention."},
			"sound":           "default",
			"mutable-content": 1,
			"thread-id":       d.Data.ServiceID,
		},
		// The key names are the app's NotificationRouter keys, so a tap routes even when the
		// extension didn't get to rewrite the notification.
		"ownerID":   owner,
		"serviceID": d.Data.ServiceID,
		"eventID":   eventID,
		"eventType": d.Type,
		"status":    d.Data.Status,
	})
	return payload
}

// push sends to every device at once, a few at a time, so a slow phone can't use up the others'
// time. Each phone gets its own budget, inside which transient failures are retried.
func (r *Relay) push(ctx context.Context, devices []Device, eventID string, payload []byte) {
	slots := make(chan struct{}, pushConcurrency)
	var wg sync.WaitGroup
	for _, device := range devices {
		wg.Add(1)
		slots <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-slots }()
			r.pushOne(ctx, device, eventID, payload)
		}()
	}
	wg.Wait()
}

func (r *Relay) pushOne(ctx context.Context, device Device, eventID string, payload []byte) {
	ctx, cancel := context.WithTimeout(ctx, pushBudget)
	defer cancel()
	p := Push{Token: device.Token, Sandbox: device.Sandbox, CollapseID: eventID, Payload: payload}
	for attempt := 0; ; attempt++ {
		err := r.pusher.Send(ctx, p)
		switch {
		case err == nil:
			return
		case errors.Is(err, errGone):
			// Logged so a rejected phone is visible; the token itself stays out of the log.
			r.logf("apns rejected a device for %s; dropping it", eventID)
			if err := r.store.DeleteDevice(ctx, device.OwnerID, device.Token); err != nil {
				r.logf("dropping stale device: %v", err)
			}
			return
		case !errors.Is(err, errTransient) || attempt >= len(pushBackoff):
			r.logf("push for %s failed: %v", eventID, err)
			return
		}
		select {
		case <-ctx.Done():
			r.logf("push for %s failed: %v", eventID, err)
			return
		case <-time.After(pushBackoff[attempt]):
		}
	}
}

// sweep forgets old event IDs and lapsed devices until ctx ends.
func (r *Relay) sweep(ctx context.Context) {
	ticker := time.NewTicker(10 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := r.store.ForgetEventsBefore(ctx, r.now().Add(-eventRetention)); err != nil {
				log.Printf("sweeping events: %v", err)
			}
			if err := r.store.ForgetDevicesBefore(ctx, r.now().Add(-deviceLease)); err != nil {
				log.Printf("sweeping devices: %v", err)
			}
		}
	}
}
