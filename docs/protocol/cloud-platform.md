# Cloud platform protocol

The cloud platform API lets clients sign in to an account and register devices. The management UI uses the same API to view and manage the account's registrations. Desktop sessions use [krdesk/1](krdesk-1.md).

## Transport and conventions

- The API path prefix is `/api/v1`. The macOS, Windows and Android settings accept a service base URL such as `https://cloud.example.com` or the full API URL ending in `/api/v1`. The local demo defaults to `http://127.0.0.1:8080`. The clients allow HTTP for loopback and private IPv4 addresses for testing. Use a TLS endpoint with a trusted certificate for remote deployments.
- Request and response bodies use UTF-8 JSON. Send `Content-Type: application/json` with requests that have a body. The request body limit is 8 KiB. A `204` response has no body. Timestamps use RFC 3339 in UTC, with optional fractional seconds.
- Send `Authorization: Bearer <access_token>` with protected requests. Store the token in the platform's credential store and use the server's `expires_at` to determine when it expires. Clear the local token and prompt for sign-in when the session expires or the server returns `401 unauthorized`. Exclude passwords and tokens from logs and diagnostics.
- Installation IDs and server device IDs use canonical lowercase UUIDv4 strings with hyphens. Both values identify records.
- The shareable device ID is `public_id`, a nine-digit decimal string starting with a nonzero digit. It identifies an installation on this cloud platform for remote assistance and is not an access credential.

## Endpoints

All paths are relative to `/api/v1`.

| Method and path | Authorization | Request body | Success response |
| --- | --- | --- | --- |
| `POST /accounts` | Public | `username`, `password` | `201` with the account object |
| `POST /sessions` | Public | `username`, `password` | `201` with the sign-in result |
| `GET /account` | Bearer | None | `200` with the account object |
| `DELETE /sessions/current` | Bearer | None | `204` after revoking the current session |
| `PUT /devices/installations/{installation_id}` | Bearer | `name`, `platform`, optional `preserve_name` | `200` with the device object |
| `DELETE /devices/installations/{installation_id}` | Bearer | None | `204` after unregistering the specified installation |
| `GET /devices` | Bearer | None | `200` with `{"devices":[...]}` |
| `PUT /devices/{id}/name` | Bearer | `name` | `200` with the updated device object |
| `DELETE /devices/{id}` | Bearer | None | `204` after removing the registration by server device ID |

### Accounts and sessions

Account creation and sign-in accept the same request body.

```json
{"username":"my-account","password":"example-password"}
```

The server trims leading and trailing whitespace from usernames and converts them to lowercase. The resulting username must match `[a-z0-9][a-z0-9_.-]{2,31}`. Passwords must be 8–72 UTF-8 bytes and are processed as supplied. The account object is `{"username":"my-account"}`. After creating an account, sign in to obtain a token.

```json
{
  "access_token": "<opaque-token>",
  "token_type": "Bearer",
  "expires_at": "2026-12-03T02:00:00Z",
  "account": {"username":"my-account"}
}
```

Demo sessions expire after 24 hours. Each sign-in creates an independent session. `DELETE /sessions/current` revokes the current session. The server cleans up expired sessions when a subsequent sign-in succeeds. Expired or revoked tokens receive `401 unauthorized`.

### Device registration and removal

1. Generate a random UUIDv4 as the `installation_id`. Persist it for the local installation and reuse it on retries.
2. After sign-in, call `PUT /devices/installations/{installation_id}` with a body such as `{"name":"Living Room Mac","platform":"macos"}`. After trimming surrounding whitespace, `name` must contain 1–80 Unicode characters and exclude control characters. Valid `platform` values are `macos`, `windows`, `ios`, `ipados`, `android`, `web`, and `other`.
3. The server resolves the account from the access token and looks up the registration by account and installation ID. The first request creates a separate server device `id`. Repeated requests update the name and platform while preserving `id` and `created_at`. Pass `"preserve_name":true` to use the supplied name only for a new registration. macOS, Windows and Android pass this flag when signing in so that a retry keeps the existing device name.

```json
{
  "id": "daf9199b-3f97-469b-bacd-b6b16e579e0b",
  "installation_id": "7cc25c84-6815-493f-951d-0d3d4c874861",
  "public_id": "482735619",
  "name": "Living Room Mac",
  "platform": "macos",
  "created_at": "2026-12-02T02:00:00Z",
  "updated_at": "2026-12-02T02:05:00Z"
}
```

- The device list contains registrations for the current account, newest first. An empty list returns `{"devices":[]}`. The `updated_at` field records when the registration details were last updated. `p2p_online` indicates an active [P2P host lease](p2p.md). `p2p_available` indicates that the host is online and allows access from the same account.
- The server allocates `public_id` once per account and installation UUID, including for existing registrations during migration. The mapping survives registration deletion, sign-out, and server restart. Signing in again under the same account and installation reuses it. Another account or a new installation gets a different number.
- To unregister the local installation, delete by `installation_id`. To remove a device from the management UI, delete by the `id` returned in the device list. Repeating a deletion with the same valid ID returns `204`. The server returns the same response for an ID outside the current account and an ID that does not exist.
- Removing a device deletes its registration record. Registering again after removal creates a new `id`. macOS, Windows and Android register the local installation after an explicit sign-in and unregister it before revoking the session during sign-out. Resuming a saved session only fetches the device list, so an installation removed from the management UI stays removed until the user signs in again.
- Disabling cloud features pauses requests and hides the account and cloud devices. Clients retain the saved session for that API URL and resume it on re-enable while the token remains valid.

### Device rename

Call `PUT /devices/{id}/name` with `{"name":"Office Mac"}`, using the server device `id` from the device list. The name follows the same validation rules as registration. The response contains the full device object with the new `name` and `updated_at`. An unknown ID or an ID outside the signed-in account returns `404 not_found`.

## Error responses

API errors use `{"error":{"code":"unauthorized","message":"Sign in with a valid access token."}}`. Use the HTTP status and `error.code` to handle failures. The `message` field provides diagnostic text or a fallback message to display.

| Status | Possible `error.code` values |
| --- | --- |
| `400` | `invalid_json`, `invalid_request`, `invalid_credentials_format`, `invalid_installation_id`, `invalid_device_id`, `invalid_device_name`, `invalid_platform` |
| `401` | `invalid_credentials`, `unauthorized` |
| `404` | `not_found` |
| `405` | `method_not_allowed` |
| `409` | `username_taken` |
| `413` | `request_too_large`, or a direct `413` response from the HTTP server or proxy |
| `415` | `unsupported_media_type` |
| `429` | `rate_limited` for account creation and sign-in requests, grouped by source IP |
| `500` | `internal_error` |

Missing, expired, or revoked tokens receive `401 unauthorized` with the `WWW-Authenticate: Bearer` header. Clients should also handle error responses from proxies that are not JSON.

## Same-account remote connections

macOS, Windows, and Android can use the device list to initiate a same-account connection to a macOS or Windows host. macOS and Android also support remote assistance by entering a shareable device ID and the host's access code. Both devices must be signed in to the same cloud platform. The host authenticates a one-time connection invitation before accepting desktop input or sending media. See the [P2P protocol](p2p.md) and the [connection architecture](connection-architecture.md).
