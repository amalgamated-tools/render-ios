package main

import (
	"context"
	"encoding/base64"
	"os"
	"testing"
	"time"
)

// Runs only with TEST_DATABASE_URL set, against a throwaway database.
func TestPostgresStore(t *testing.T) {
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set")
	}
	ctx := context.Background()
	seal, _ := newSealer(base64.StdEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef")))
	p, err := openPostgres(ctx, url, seal)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := p.pool.Exec(ctx, `TRUNCATE workspaces, devices, events`); err != nil {
		t.Fatal(err)
	}
	if s, _ := p.WorkspaceSecret(ctx, "tea-1"); s != "" {
		t.Fatal("secret for an unknown workspace")
	}
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(p.PutWorkspace(ctx, "tea-1", "whsec_one"))
	must(p.PutWorkspace(ctx, "tea-1", "whsec_two"))
	if s, _ := p.WorkspaceSecret(ctx, "tea-1"); s != "whsec_two" {
		t.Fatalf("secret %q", s)
	}
	var raw []byte
	must(p.pool.QueryRow(ctx, `SELECT sealed_secret FROM workspaces`).Scan(&raw))
	if string(raw) == "whsec_two" {
		t.Fatal("secret stored in the clear")
	}

	renewed := time.Now().Truncate(time.Microsecond)
	since := renewed.Add(-time.Hour)
	must(p.PutDevice(ctx, Device{OwnerID: "tea-1", Token: "bb", ServiceIDs: []string{"srv-1", "srv-2"}, RenewedAt: renewed}))
	must(p.PutDevice(ctx, Device{OwnerID: "tea-1", Token: "aa", Sandbox: true, ServiceIDs: []string{"srv-2"}, RenewedAt: renewed}))
	must(p.PutDevice(ctx, Device{OwnerID: "tea-1", Token: "cc", RenewedAt: renewed}))
	got, err := p.DevicesWatching(ctx, "tea-1", "srv-2", since)
	must(err)
	if len(got) != 2 || got[0].Token != "aa" || !got[0].Sandbox || got[1].Token != "bb" {
		t.Fatalf("watching srv-2: %+v", got)
	}
	if got, _ = p.DevicesWatching(ctx, "tea-1", "srv-2", renewed.Add(time.Second)); len(got) != 0 {
		t.Fatalf("lapsed leases still watching: %+v", got)
	}
	must(p.PutDevice(ctx, Device{OwnerID: "tea-1", Token: "bb", ServiceIDs: []string{"srv-1"}, RenewedAt: renewed}))
	got, _ = p.DevicesWatching(ctx, "tea-1", "srv-2", since)
	if len(got) != 1 {
		t.Fatalf("watchlist not replaced: %+v", got)
	}
	must(p.DeleteDevice(ctx, "tea-1", "aa"))
	if got, _ = p.DevicesWatching(ctx, "tea-1", "srv-2", since); len(got) != 0 {
		t.Fatalf("deleted device still watching: %+v", got)
	}
	must(p.ForgetDevicesBefore(ctx, renewed.Add(time.Second)))
	if got, _ = p.DevicesWatching(ctx, "tea-1", "srv-1", time.Time{}); len(got) != 0 {
		t.Fatalf("lapsed device not forgotten: %+v", got)
	}

	now := time.Now()
	first, _ := p.ClaimEvent(ctx, "evt-1", now.Add(-2*time.Hour))
	second, _ := p.ClaimEvent(ctx, "evt-1", now)
	if !first || second {
		t.Fatalf("claims %v %v", first, second)
	}
	must(p.ForgetEventsBefore(ctx, now.Add(-time.Hour)))
	if again, _ := p.ClaimEvent(ctx, "evt-1", now); !again {
		t.Fatal("old event not forgotten")
	}

	must(p.DeleteWorkspace(ctx, "tea-1"))
	if got, _ = p.DevicesWatching(ctx, "tea-1", "srv-1", time.Time{}); len(got) != 0 {
		t.Fatal("devices outlived their workspace")
	}
}
