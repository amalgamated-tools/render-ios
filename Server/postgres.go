package main

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const schema = `
CREATE TABLE IF NOT EXISTS workspaces (
	owner_id      text PRIMARY KEY,
	sealed_secret bytea NOT NULL,
	updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS devices (
	owner_id    text NOT NULL REFERENCES workspaces(owner_id) ON DELETE CASCADE,
	token       text NOT NULL,
	sandbox     boolean NOT NULL,
	service_ids text[] NOT NULL,
	updated_at  timestamptz NOT NULL DEFAULT now(),
	PRIMARY KEY (owner_id, token)
);
CREATE INDEX IF NOT EXISTS devices_service_ids ON devices USING gin (service_ids);
CREATE TABLE IF NOT EXISTS events (
	event_id   text PRIMARY KEY,
	claimed_at timestamptz NOT NULL
);
`

// postgresStore keeps webhook secrets sealed with the relay's own key.
type postgresStore struct {
	pool *pgxpool.Pool
	seal *sealer
}

func openPostgres(ctx context.Context, url string, seal *sealer) (*postgresStore, error) {
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		return nil, err
	}
	if _, err := pool.Exec(ctx, schema); err != nil {
		pool.Close()
		return nil, err
	}
	return &postgresStore{pool: pool, seal: seal}, nil
}

func (p *postgresStore) PutWorkspace(ctx context.Context, ownerID, secret string) error {
	sealed, err := p.seal.seal(secret)
	if err != nil {
		return err
	}
	_, err = p.pool.Exec(ctx, `INSERT INTO workspaces (owner_id, sealed_secret) VALUES ($1, $2)
		ON CONFLICT (owner_id) DO UPDATE SET sealed_secret = EXCLUDED.sealed_secret, updated_at = now()`, ownerID, sealed)
	return err
}

func (p *postgresStore) WorkspaceSecret(ctx context.Context, ownerID string) (string, error) {
	var sealed []byte
	err := p.pool.QueryRow(ctx, `SELECT sealed_secret FROM workspaces WHERE owner_id = $1`, ownerID).Scan(&sealed)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	return p.seal.open(sealed)
}

func (p *postgresStore) DeleteWorkspace(ctx context.Context, ownerID string) error {
	_, err := p.pool.Exec(ctx, `DELETE FROM workspaces WHERE owner_id = $1`, ownerID)
	return err
}

func (p *postgresStore) PutDevice(ctx context.Context, d Device) error {
	ids := d.ServiceIDs
	if ids == nil {
		ids = []string{}
	}
	_, err := p.pool.Exec(ctx, `INSERT INTO devices (owner_id, token, sandbox, service_ids, updated_at) VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (owner_id, token) DO UPDATE SET sandbox = EXCLUDED.sandbox, service_ids = EXCLUDED.service_ids, updated_at = EXCLUDED.updated_at`,
		d.OwnerID, d.Token, d.Sandbox, ids, d.RenewedAt)
	return err
}

func (p *postgresStore) DeleteDevice(ctx context.Context, ownerID, token string) error {
	_, err := p.pool.Exec(ctx, `DELETE FROM devices WHERE owner_id = $1 AND token = $2`, ownerID, token)
	return err
}

func (p *postgresStore) DevicesWatching(ctx context.Context, ownerID, serviceID string, since time.Time) ([]Device, error) {
	rows, err := p.pool.Query(ctx, `SELECT token, sandbox, service_ids, updated_at FROM devices
		WHERE owner_id = $1 AND service_ids @> ARRAY[$2]::text[] AND updated_at >= $3 ORDER BY token`, ownerID, serviceID, since)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Device, error) {
		d := Device{OwnerID: ownerID}
		err := row.Scan(&d.Token, &d.Sandbox, &d.ServiceIDs, &d.RenewedAt)
		return d, err
	})
}

func (p *postgresStore) ForgetDevicesBefore(ctx context.Context, cutoff time.Time) error {
	_, err := p.pool.Exec(ctx, `DELETE FROM devices WHERE updated_at < $1`, cutoff)
	return err
}

func (p *postgresStore) ClaimEvent(ctx context.Context, eventID string, at time.Time) (bool, error) {
	tag, err := p.pool.Exec(ctx, `INSERT INTO events (event_id, claimed_at) VALUES ($1, $2) ON CONFLICT DO NOTHING`, eventID, at)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

func (p *postgresStore) ForgetEventsBefore(ctx context.Context, cutoff time.Time) error {
	_, err := p.pool.Exec(ctx, `DELETE FROM events WHERE claimed_at < $1`, cutoff)
	return err
}
