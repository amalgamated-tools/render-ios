# Push relay

Turns Render webhook deliveries into APNs pushes for the app (issue #94). The app works without
it: polling stays on as the fallback.

## How it works

1. **An admin turns push on for a workspace.** Their app creates a webhook pointing at
   `{relay}/hooks/{ownerId}`, then calls `PUT /workspaces/{ownerId}` with their Render credential.
   The relay uses that credential once, to read the webhook's secret from `GET /webhooks`, and
   doesn't keep it. Reading the secret itself proves the caller can manage webhooks, and stops a
   member from swapping in a bad one.
2. **Members register devices.** `PUT /workspaces/{ownerId}/devices/{apnsToken}` with
   `{"sandbox": bool, "serviceIds": [...]}`. The relay checks membership with `GET /owners`.
   `GET /workspaces/{ownerId}` tells a member whether an admin has turned push on.
3. **Render delivers an event.** The relay checks the Standard Webhooks signature and that it was
   sent within five minutes, drops events it has already seen, and pushes the failures the app
   alerts on to devices watching that service.

Pushes are thin: owner, service and event IDs, with `mutable-content` so the app fills in the
service name and cause. Service names arrive in deliveries but are never stored or logged.

Unregistering a device (`DELETE /workspaces/{ownerId}/devices/{apnsToken}`) needs only the token,
so someone who has left a team can still stop their pushes. `DELETE /workspaces/{ownerId}` drops
the secret and every device, and needs an admin.

## Stored

Owner IDs, webhook secrets (sealed with `SECRET_KEY`), APNs device tokens, watched service IDs and
recently seen event IDs. No Render credentials and no names.

## Running

```
make relay-test                                  # unit tests
TEST_DATABASE_URL=postgres://… make relay-test   # plus the Postgres store
```

Deploy with `render.yaml` in this directory as its own Blueprint. Environment variables are listed
at the top of `main.go`. Without `APNS_KEY` the relay logs pushes instead of sending them.
