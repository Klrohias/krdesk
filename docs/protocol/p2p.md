# Same-account peer-to-peer connections

A macOS, Windows, or Android viewer can connect to a macOS or Windows host registered to the same cloud account. The host must explicitly enable same-account access and have an available desktop. macOS requires an unlocked console with screen recording and input permissions. Windows announces presence while hosting is enabled and uses either the signed-in user process or the Windows service. macOS forwards QUIC between its selected UDP path and a private loopback Network.framework listener. Windows hands the nominated socket to Quinn, and Android hands it to Kwik.

## Signaling API

Use a trusted HTTPS service endpoint. Loopback HTTP is supported for local integration tests. Paths below are relative to `/api/v1/p2p`. All requests require the account Bearer token and use the conventions in the [cloud platform protocol](cloud-platform.md).

| Method and path | Request | Success response |
|---|---|---|
| `GET /config` | No body | `200` with `stun_urls`, an array of `stun:host:port` strings |
| `PUT /device` | `installation_id` | `200` with the associated `device_id` |
| `PUT /presence` | No body | `204` with a 30-second lease for the bound host |
| `DELETE /presence` | No body | `204` after removing this session's lease |
| `POST /connections` | `target_id`, `offer` | `201` with the invitation |
| `GET /connections` | No body | `200` with a `connections` array of pending invitations for the bound host session |
| `GET /connections/{id}` | No body | `200` with the invitation |
| `PUT /connections/{id}/answer` | `accept` and, when true, `answer` | `200` with the answered invitation |
| `PUT /connections/{id}/consume` | No body | `204` after the target host consumes the accepted invitation |
| `DELETE /connections/{id}` | No body | `204` after cancellation |

Bind a session to its existing local registration before offering a connection or announcing presence. This binding cannot be changed during that login. The server checks both registrations and sessions and requires a valid host lease under the same account. Invitations are visible only to the two bound sessions and expire after 30 seconds. They progress from `pending` to `accepted`, `rejected`, or `cancelled`. The host consumes an `accepted` invitation once. Consumption changes its state to `consumed`. Hosts refresh the lease every 10 seconds and poll for invitations every 2 seconds. Viewers poll for answers every 2 seconds. Device removal, login expiry, and lease expiry invalidate pending admission. Use `p2p_available` on the cloud device list as a hint and recheck availability when initiating a connection.

Invitations include `id`, `source_id`, `target_id`, `expires_at`, `state`, `offer`, and `answer` when available. IDs are canonical lowercase UUIDv4 strings. An offer includes a fresh `password` and `candidates`. An accepting answer also includes `pin`.

```json
{
  "password": "<32 random bytes as unpadded base64url>",
  "candidates": [{"host":"192.168.1.20","port":49001}],
  "pin": "<SHA-256 of the host certificate SPKI as unpadded base64url>"
}
```

A description may include up to 16 IPv4 candidates. Each side binds one ephemeral UDP socket and collects local addresses and STUN server-reflexive mappings from that socket. Public deployments must advertise a reachable UDP STUN server to discover NAT mappings. For example, enable the Demo's Binding responder with `-stun 0.0.0.0:3478 -stun-url stun:cloud.example.com:3478`. The HTTP API and UDP STUN listener can use different hosts. Signal credentials and proofs should be excluded from logs and diagnostics.

## UDP nomination and QUIC admission

- Derive the invitation key as SHA-256 over the UTF-8 concatenation of the two encoded passwords in offer and answer order, with a literal `:` between them. A check is the four ASCII bytes `KRP1`, a one-byte kind, and a 32-byte HMAC-SHA256 tag. The tag authenticates the lowercase invitation UUID in ASCII followed by the kind byte.
- The viewer sends kind `0` and the host sends kind `1` to their respective candidate sets. The host also replies with kind `1` to an authenticated kind `0`. The viewer selects the source address of a valid kind `1`, sends kind `2` there, and waits for kind `3` from that address. The host selects the source of the first valid kind `2` and responds with kind `3`. It also answers repeats while forwarding QUIC. This permits a source address discovered during packet exchange to become the selected path. Checks expire after roughly 10 seconds.
- The viewer starts QUIC on the selected UDP path and verifies the advertised temporary P-256 SPKI digest during TLS. The viewer sends the existing `krdesk/1` preface and negotiates codecs and quality as usual. In `Authentication`, it supplies `cloud_session` and `cloud_proof` with `code` empty. `cloud_proof` is the standard padded base64 encoding of the HMAC tag for kind `4`.
- The host admits only the cloud connection associated with the consumed invitation, requires the corresponding proof, and rechecks desktop availability and the single-session limit. The regular direct listener continues using the code gate. Successful cloud sessions carry control, media, and input over the existing [krdesk/1](krdesk-1.md) channels.

This version uses STUN and authenticated IPv4 UDP checks. Networks that prevent direct UDP connectivity return a timeout. The cloud service carries signaling and the optional STUN binding exchange. Media and input flow between the peers. Turning off cloud features closes cloud sessions and withdraws host presence while preserving the saved login.
