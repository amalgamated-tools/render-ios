package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"time"
)

// RenderAPI is the part of Render's API the relay calls, always with the caller's own credential,
// which is used for that one request and never stored or logged.
type RenderAPI interface {
	// IsMember reports whether the credential can see the workspace.
	IsMember(ctx context.Context, credential, ownerID string) (bool, error)
	// WebhookSecret returns the secret of the workspace's webhook that points at hookURL. Only
	// someone who can read the workspace's webhooks gets one, which in practice means an admin.
	WebhookSecret(ctx context.Context, credential, ownerID, hookURL string) (string, error)
}

var (
	errUnauthorized = errors.New("render rejected the credential")
	errNoWebhook    = errors.New("no webhook points at this relay")
)

type renderClient struct {
	base string
	http *http.Client
}

func newRenderClient(base string) *renderClient {
	return &renderClient{base: base, http: &http.Client{Timeout: 10 * time.Second}}
}

func (c *renderClient) get(ctx context.Context, credential, path string, query url.Values, out any) error {
	u := c.base + path
	if len(query) > 0 {
		u += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+credential)
	req.Header.Set("Accept", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		return errUnauthorized
	case resp.StatusCode != http.StatusOK:
		return fmt.Errorf("render %s: status %d", path, resp.StatusCode)
	}
	return json.NewDecoder(http.MaxBytesReader(nil, resp.Body, 4<<20)).Decode(out)
}

// pages follows Render's cursor pagination. Each list item is {"cursor": …, "<kind>": {…}}, so
// the item is whichever key isn't the cursor. Bounded, so a misbehaving list can't loop forever.
func pages[T any](ctx context.Context, c *renderClient, credential, path string, query url.Values, each func(T) bool) error {
	cursor := ""
	for range 20 {
		q := url.Values{"limit": {"100"}}
		for k, v := range query {
			q[k] = v
		}
		if cursor != "" {
			q.Set("cursor", cursor)
		}
		var page []map[string]json.RawMessage
		if err := c.get(ctx, credential, path, q, &page); err != nil {
			return err
		}
		for _, entry := range page {
			cursor = ""
			_ = json.Unmarshal(entry["cursor"], &cursor)
			for key, raw := range entry {
				if key == "cursor" {
					continue
				}
				var item T
				if err := json.Unmarshal(raw, &item); err != nil {
					return err
				}
				if !each(item) {
					return nil
				}
			}
		}
		if len(page) < 100 || cursor == "" {
			return nil
		}
	}
	return nil
}

func (c *renderClient) IsMember(ctx context.Context, credential, ownerID string) (bool, error) {
	found := false
	err := pages(ctx, c, credential, "/owners", nil, func(o struct {
		ID string `json:"id"`
	}) bool {
		found = o.ID == ownerID
		return !found
	})
	if errors.Is(err, errUnauthorized) {
		return false, nil
	}
	return found, err
}

func (c *renderClient) WebhookSecret(ctx context.Context, credential, ownerID, hookURL string) (string, error) {
	secret := ""
	err := pages(ctx, c, credential, "/webhooks", url.Values{"ownerId": {ownerID}}, func(w struct {
		URL    string `json:"url"`
		Secret string `json:"secret"`
	}) bool {
		if w.URL == hookURL {
			secret = w.Secret
		}
		return secret == ""
	})
	if err != nil {
		return "", err
	}
	if secret == "" {
		return "", errNoWebhook
	}
	return secret, nil
}
