package main

import (
	"context"
	"slices"
	"sync"
	"time"
)

// Device is one phone registered under one workspace. The relay keeps only what it needs to
// route a push: no service names, no Render credential.
type Device struct {
	OwnerID    string
	Token      string
	Sandbox    bool // a development build, which APNs serves from its sandbox host
	ServiceIDs []string
	// RenewedAt is when the phone last registered. A registration is a lease: the app renews it on
	// every launch, and the relay stops pushing to one older than deviceLease.
	RenewedAt time.Time
}

type Store interface {
	PutWorkspace(ctx context.Context, ownerID, secret string) error
	// WorkspaceSecret returns "" for a workspace that hasn't turned push on.
	WorkspaceSecret(ctx context.Context, ownerID string) (string, error)
	// DeleteWorkspace forgets the secret and every device registered under the workspace.
	DeleteWorkspace(ctx context.Context, ownerID string) error
	PutDevice(ctx context.Context, d Device) error
	DeleteDevice(ctx context.Context, ownerID, token string) error
	// DevicesWatching returns the devices watching the service whose lease was renewed at or after
	// since.
	DevicesWatching(ctx context.Context, ownerID, serviceID string, since time.Time) ([]Device, error)
	// ForgetDevicesBefore drops devices whose lease ran out before cutoff.
	ForgetDevicesBefore(ctx context.Context, cutoff time.Time) error
	// ClaimEvent records an event ID, reporting false if it was already claimed, so a retried
	// delivery doesn't notify twice.
	ClaimEvent(ctx context.Context, eventID string, at time.Time) (bool, error)
	// ForgetEventsBefore drops claimed IDs older than any retry Render would still send.
	ForgetEventsBefore(ctx context.Context, cutoff time.Time) error
}

// memoryStore backs the tests, and a local run without a database.
type memoryStore struct {
	mu         sync.Mutex
	workspaces map[string]string
	devices    map[[2]string]Device
	events     map[string]time.Time
}

func newMemoryStore() *memoryStore {
	return &memoryStore{workspaces: map[string]string{}, devices: map[[2]string]Device{}, events: map[string]time.Time{}}
}

func (m *memoryStore) PutWorkspace(_ context.Context, ownerID, secret string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.workspaces[ownerID] = secret
	return nil
}

func (m *memoryStore) WorkspaceSecret(_ context.Context, ownerID string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.workspaces[ownerID], nil
}

func (m *memoryStore) DeleteWorkspace(_ context.Context, ownerID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.workspaces, ownerID)
	for k := range m.devices {
		if k[0] == ownerID {
			delete(m.devices, k)
		}
	}
	return nil
}

func (m *memoryStore) PutDevice(_ context.Context, d Device) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	d.ServiceIDs = slices.Clone(d.ServiceIDs)
	m.devices[[2]string{d.OwnerID, d.Token}] = d
	return nil
}

func (m *memoryStore) DeleteDevice(_ context.Context, ownerID, token string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.devices, [2]string{ownerID, token})
	return nil
}

func (m *memoryStore) DevicesWatching(_ context.Context, ownerID, serviceID string, since time.Time) ([]Device, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Device
	for k, d := range m.devices {
		if k[0] == ownerID && slices.Contains(d.ServiceIDs, serviceID) && !d.RenewedAt.Before(since) {
			out = append(out, d)
		}
	}
	slices.SortFunc(out, func(a, b Device) int { return compare(a.Token, b.Token) })
	return out, nil
}

func (m *memoryStore) ForgetDevicesBefore(_ context.Context, cutoff time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for k, d := range m.devices {
		if d.RenewedAt.Before(cutoff) {
			delete(m.devices, k)
		}
	}
	return nil
}

func compare(a, b string) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	}
	return 0
}

func (m *memoryStore) ClaimEvent(_ context.Context, eventID string, at time.Time) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, seen := m.events[eventID]; seen {
		return false, nil
	}
	m.events[eventID] = at
	return true, nil
}

func (m *memoryStore) ForgetEventsBefore(_ context.Context, cutoff time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for id, at := range m.events {
		if at.Before(cutoff) {
			delete(m.events, id)
		}
	}
	return nil
}
