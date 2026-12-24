# iDroid Wire Protocol Specification (v1)

> Lightweight, zero-cloud, battery-friendly local protocol between **Android 16 (API 36)** and **macOS** companion apps.

---

## 1. Design Principles

- **Zero idle overhead:** Event-driven OS callbacks (`NsdManager`, `ConnectivityManager.NetworkCallback`, `NWPathMonitor`); no polling loops or idle wake locks.
- **Single listening port:** macOS hosts the TLS listener (preferred port `47821`, ephemeral fallback) so only one firewall entry is needed. Android connects on demand via mDNS discovery.
- **No head-of-line blocking:** One long-lived `control` socket carries small JSON control frames; bulky transfers (files, H.264 video) open ephemeral `data` sockets to the same port and close immediately when finished.
- **Binary framing, minimal parsing:** Fixed 5-byte frame header; raw binary payloads for file chunks and video frames; compact UTF-8 JSON for control messages.
- **Mutual TLS 1.3 + Certificate Pinning:** Self-signed **ECDSA P-256** (`secp256r1`) certificates stored in macOS Keychain / Android Keystore (TEE/StrongBox backed when available).

---

## 2. Discovery (mDNS / Bonjour)

| Field | Value |
| :--- | :--- |
| Service Type | `_idroid._tcp.` |
| Host Role | macOS advertises listener (`NWListener`); Android discovers (`NsdManager`) |
| Preferred Port | `47821` (fallback: OS-assigned ephemeral port) |

### TXT Record Keys (all UTF-8, key+value ≤ 255 bytes)

| Key | Example | Description |
| :--- | :--- | :--- |
| `v` | `1` | Protocol version integer |
| `id` | `a1b2c3d4e5f60708` | Device ID: first 16 lowercase hex chars of SHA-256(DER X.509 leaf cert) |
| `name` | `Hemanth's MacBook` | User-visible device name (max 63 bytes) |
| `os` | `macos` or `android` | Platform identifier |
| `pair` | `1` or `0` | `1` if currently accepting new pairing requests; `0` for already-paired devices only |

---

## 3. Transport & Framing

Every TCP connection uses **TLS 1.3** (minimum TLS 1.2 fallback disallowed unless OS mandates) with `TCP_NODELAY` enabled on `control`, `mirror`, and `camera` sockets.

### Frame Layout (Big-Endian / Network Byte Order)

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                        Payload Length                         |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|   Frame Type  |                 Payload bytes ...             |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

- **Bytes 0..3 (`uint32_be`):** Payload length in bytes (`0` .. `16_777_216`).
  - Control/JSON frames MUST NOT exceed `1_048_576` bytes (1 MiB).
  - Data/media frames MUST NOT exceed `16_777_216` bytes (16 MiB).
- **Byte 4 (`uint8`):** Frame type ID (see §5).
- **Bytes 5..(5 + len - 1):** Payload.

### Connection Roles

The **very first frame** on every TLS connection MUST be `HELLO` (`0x01`). Its `role` field selects how the connection is routed:

| `role` | Lifetime | Purpose |
| :--- | :--- | :--- |
| `control` | Persistent while on same LAN | Pairing, heartbeat, status, clipboard, notifications, calls, SMS, signaling, input events |
| `file` | Ephemeral (one transfer) | Raw `FILE_CHUNK` binary stream (identified by `sessionId`) |
| `mirror` | On-demand while mirroring | Android → Mac `VIDEO_FRAME` H.264 stream (identified by `sessionId`) |
| `camera` | On-demand while camera active | Android → Mac `VIDEO_FRAME` H.264 stream (identified by `sessionId`) |

---

## 4. Identity, Pairing & Certificate Pinning

### Device Fingerprint & ID

- `certFingerprintHex`: Lowercase hex SHA-256 (64 chars) of the peer's DER-encoded X.509 certificate.
- `deviceId`: First 16 lowercase hex chars of `SHA-256(DER SubjectPublicKeyInfo)` (or `certFingerprintHex` prefix when using raw pinned leaf certs). For v1 implementation consistency, both peers compute `deviceId` from **the first 16 lowercase hex chars of SHA-256 of the DER-encoded X.509 certificate** (`certFingerprintHex.prefix(16)`).

> [!IMPORTANT]
> Computing `deviceId` directly from `SHA-256(DER leaf cert)[0..7]` guarantees identical IDs across Swift (`SecCertificateCopyData`) and Kotlin (`X509Certificate.encoded`) with zero ASN.1 SPKI parsing differences.

### TLS Verification Rules

- During **pairing** (when receiver has `pair=1` and user opened pairing mode): accept the self-signed certificate inside TLS *only* long enough to verify the 6-digit SAS code. No feature frames (`>= 0x10`) are accepted until both peers complete pairing.
- On **normal reconnect**: verify the peer's TLS certificate `certFingerprintHex` matches a record in the trusted peer store. If not found or mismatched, immediately send `ERROR` (`code: "UNPAIRED"` or `"CERT_MISMATCH"`) and close the socket.
- Ephemeral `data` connections (`file`, `mirror`, `camera`) **never** allow pairing — they MUST match an already-pinned peer and present a valid active `sessionId`.

### 6-Digit SAS Verification Code

Both devices generate 32 cryptographically random bytes (`nonceHex`, 64 lowercase hex chars) and exchange them in `HELLO`. Each computes:

```text
sortedFps    = sort_lexicographical([fpA, fpB])        // lowercase 64-char hex
sortedNonces = sort_lexicographical([nonceA, nonceB])  // lowercase 64-char hex
input        = "iDroid-v1-pair|" + sortedFps[0] + "|" + sortedFps[1]
             + "|" + sortedNonces[0] + "|" + sortedNonces[1]
digest       = SHA-256(UTF-8(input))
sasCode      = format("%06u", uint32_be(digest[0..3]) % 1_000_000)
```

Both UIs display the 6-digit code; the user taps **Confirm** on both sides.

### Pairing Sequence

Transport uses TLS 1.2/1.3 (server-authenticated, encrypted with forward secrecy). To avoid `Conscrypt` ↔ `Network.framework` TLS `CertificateRequest` incompatibilities on Android 16, client identity is proved at the application layer with `CLIENT_AUTH` (`0x08`): the client sends its X.509 certificate DER (`certDerB64`) and an ECDSA P-256 SHA-256 signature (`signatureB64`) over `"iDroid-v1-auth|<serverNonceHex>|<clientNonceHex>|<serverCertFingerprintHex>|<sessionId>"` (empty `sessionId` for `control`). Servers that already receive a TLS client certificate may skip `CLIENT_AUTH`.

```text
Android                                    macOS
   | --- TLS 1.3/1.2 Connect --------------> |
   | --- HELLO (role=control, nonceA) -----> |
   | <-- HELLO (role=control, nonceB) ------ |
   | --- CLIENT_AUTH {certDer, sig} -------> |
   |   [Mac verifies P-256 sig & cert fp]    |
   |   [Both compute & display 6-digit SAS]  |
   | --- PAIR_REQUEST {sasConfirm:true} ---> |
   | <-- PAIR_RESPONSE {accepted:true} ----- |
   |   [Both persist peer cert fingerprint]  |
```

If either side declines (`accepted: false` or timeout after 60 s), both discard the session and close the socket.

---

## 5. Frame Type Registry

| Range | Group | Type | Name | Format | Direction |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `0x01` | Core | `HELLO` | Handshake & role select | JSON | Both |
| `0x02` | Core | `PAIR_REQUEST` | User confirmed SAS | JSON | Client → Server |
| `0x03` | Core | `PAIR_RESPONSE` | Server confirm/reject | JSON | Server → Client |
| `0x04` | Core | `UNPAIR` | Forget peer & close | JSON | Both |
| `0x05` | Core | `PING` | Keepalive request | JSON | Both |
| `0x06` | Core | `PONG` | Keepalive response | JSON | Both |
| `0x07` | Core | `ERROR` | Structured error | JSON | Both |
| `0x08` | Core | `CLIENT_AUTH` | App-layer ECDSA P-256 proof-of-possession | JSON | Client → Server |
| `0x10` | Status | `STATUS_UPDATE` | Battery, Wi-Fi, hotspot, power mode | JSON | Android → Mac |
| `0x11` | Status | `STATUS_REQUEST` | Request immediate snapshot | JSON | Mac → Android |
| `0x12` | Status | `HOTSPOT_TRIGGER` | Open/toggle hotspot on Android | JSON | Mac → Android |
| `0x13` | Status | `HOTSPOT_INFO` | Hotspot state/result | JSON | Android → Mac |
| `0x14` | Status | `BLE_KEY_SYNC` | Sync 32-byte secret for offline BLE Hotspot | JSON | Mac → Android |
| `0x20` | Files | `FILE_OFFER` | Metadata for incoming file(s) | JSON | Both |
| `0x21` | Files | `FILE_ACCEPT` | Accept transfer & supply `sessionId` | JSON | Both |
| `0x22` | Files | `FILE_REJECT` | Decline transfer | JSON | Both |
| `0x23` | Files | `FILE_CHUNK` | Raw file slice | Binary | Both (`file` socket) |
| `0x24` | Files | `FILE_COMPLETE` | Transfer finished + SHA-256 | JSON | Both |
| `0x25` | Files | `FILE_CANCEL` | Abort active transfer | JSON | Both |
| `0x26` | Files | `LINK_SHARE` | Share URL (auto-offer/open) | JSON | Both |
| `0x30` | Clipboard | `CLIPBOARD_SET` | Push clipboard text/URL | JSON | Both |
| `0x31` | Clipboard | `CLIPBOARD_REQUEST` | Request current clipboard | JSON | Both |
| `0x40` | Notifs | `NOTIF_POST` | New/updated notification | JSON | Android → Mac |
| `0x41` | Notifs | `NOTIF_DISMISS` | Notification removed | JSON | Both |
| `0x42` | Notifs | `NOTIF_ACTION` | Trigger button or `RemoteInput` reply | JSON | Mac → Android |
| `0x43` | Calls | `CALL_STATE` | Incoming/active/ended call | JSON | Android → Mac |
| `0x44` | Calls | `CALL_ACTION` | Accept/reject/mute call | JSON | Mac → Android |
| `0x50` | SMS | `SMS_THREADS_REQ` | Request recent SMS conversations | JSON | Mac → Android |
| `0x51` | SMS | `SMS_THREADS_RESP` | Conversation summaries | JSON | Android → Mac |
| `0x52` | SMS | `SMS_MESSAGES_REQ` | Request messages in thread | JSON | Mac → Android |
| `0x53` | SMS | `SMS_MESSAGES_RESP` | Message list for thread | JSON | Android → Mac |
| `0x54` | SMS | `SMS_SEND` | Send SMS message | JSON | Mac → Android |
| `0x55` | SMS | `SMS_SEND_RESULT` | Send success/failure | JSON | Android → Mac |
| `0x60` | Mirror | `MIRROR_START` | Start screen mirror session | JSON | Mac → Android |
| `0x61` | Mirror | `MIRROR_STOP` | Stop screen mirror session | JSON | Both |
| `0x62` | Mirror | `MIRROR_CONFIG` | Resolution, FPS, bitrate, orientation | JSON | Both |
| `0x63` | Mirror | `VIDEO_FRAME` | Raw H.264 Annex-B NAL data | Binary | Android → Mac (`mirror`/`camera`) |
| `0x64` | Mirror | `INPUT_EVENT` | Tap, swipe, scroll, key, text | JSON | Mac → Android |
| `0x70` | Camera | `CAMERA_START` | Start Continuity Camera session | JSON | Mac → Android |
| `0x71` | Camera | `CAMERA_STOP` | Stop Continuity Camera session | JSON | Both |
| `0x72` | Camera | `CAMERA_CONFIG` | Switch lens, resolution, FPS | JSON | Both |
| `0xFE` | Core | `BYE` | Graceful disconnect | JSON | Both |

---

## 6. Payload Schemas

### 6.1 Core & Pairing

**`HELLO` (`0x01`)**
```json
{
  "version": 1,
  "role": "control",
  "sessionId": null,
  "deviceId": "a1b2c3d4e5f60708",
  "name": "Pixel 9",
  "os": "android",
  "osVersion": "16",
  "appVersion": "0.1.0",
  "paired": false,
  "nonceHex": "64-lowercase-hex-chars",
  "capabilities": ["files", "clipboard", "notifications", "calls", "sms", "hotspot", "mirror", "camera"]
}
```
- `sessionId`: required non-null string when `role` is `file`, `mirror`, or `camera`.

**`PAIR_REQUEST` (`0x02`) / `PAIR_RESPONSE` (`0x03`)**
```json
{ "accepted": true, "sasCode": "482910" }
```

**`PING` (`0x05`) / `PONG` (`0x06`)**
```json
{ "tsMs": 1766596000000 }
```
- Default heartbeat interval: **30 s** idle (adaptive **60 s** when `batterySaver` is `true`).
- Disconnect after **3 consecutive missed pongs** (no reply within 10 s of each ping).
- Reconnect backoff on unexpected drop: `2s → 5s → 15s → 30s → 60s` (reset immediately on OS network change or new mDNS resolve).

**`ERROR` (`0x07`)**
```json
{ "code": "UNPAIRED", "message": "Peer certificate is not trusted", "refType": 16 }
```
Standard codes: `VERSION_MISMATCH`, `INVALID_FRAME`, `UNPAIRED`, `CERT_MISMATCH`, `PAIR_REJECTED`, `PAIR_TIMEOUT`, `PERMISSION_DENIED`, `SESSION_NOT_FOUND`, `TRANSFER_FAILED`, `UNSUPPORTED`.

**`BYE` (`0xFE`)**
```json
{ "reason": "user_quit" }
```

### 6.2 Device Status & Hotspot

**`STATUS_UPDATE` (`0x10`)** — sent on meaningful change only (≥1% battery delta, charging state, network change, hotspot change).
```json
{
  "batteryPercent": 84,
  "charging": false,
  "batterySaver": false,
  "wifiSsid": "HomeWiFi",
  "wifiRssiDbm": -52,
  "hotspotEnabled": false,
  "storageFreeBytes": 68452352000,
  "updatedAtMs": 1766596000000
}
```

**`HOTSPOT_TRIGGER` (`0x12`)**
```json
{ "action": "enable", "mode": "auto" }
```
- `mode`: `"auto"` (use privileged/Shizuku if available, else open Hotspot settings notification on Android) or `"settings"` (always prompt settings).

**`HOTSPOT_INFO` (`0x13`)**
```json
{ "enabled": false, "requiresUserAction": true, "message": "Opened Hotspot settings on phone" }
```

**`BLE_KEY_SYNC` (`0x14`)** — sent over encrypted TLS control socket after pairing / reconnect so both devices share a secret for offline BLE Instant Hotspot (no Wi-Fi/internet required).
```json
{ "bleKeyHex": "64-lowercase-hex-chars" }
```

### Offline BLE Instant Hotspot (GATT)
- **Service UUID:** `6944726F-6964-424C-4501-000000000001`
- **Command Char (Write):** `6944726F-6964-424C-4501-000000000002`
- **Status Char (Read/Notify):** `6944726F-6964-424C-4501-000000000003`
- Flow: Mac scans **on demand only** → writes `{"op":"challenge"}` → Android notifies `{"op":"nonce","n":"<32hex>"}` (single-use, 15s TTL) → Mac writes `{"op":"hotspot","action":"enable|disable|status","n":"<nonce>","sig":"<hmacSha256Hex>"}` over `"idroid-hotspot|<action>|<nonce>"` → Android verifies HMAC in constant time, toggles via **Shizuku** (silent, no root) or posts a 1-tap Hotspot settings notification fallback, and returns `{"op":"result","ok":true,"mode":"shizuku|prompt","enabled":...,"msg":"...","creds":"<base64 aes-256-gcm([12B IV][ct+16B tag])>"}` so Mac can auto-join via `CoreWLAN`.

### 6.3 File & Link Sharing

**`FILE_OFFER` (`0x20`)**
```json
{
  "transferId": 1001,
  "files": [
    { "fileIndex": 0, "name": "IMG_20261224.jpg", "sizeBytes": 4218832, "mimeType": "image/jpeg" }
  ],
  "totalBytes": 4218832
}
```

**`FILE_ACCEPT` (`0x21`)**
```json
{ "transferId": 1001, "sessionId": "f9e8d7c6b5a4", "resumeOffset": 0 }
```
- Sender opens a `file` TLS connection to the host with `HELLO.sessionId = "f9e8d7c6b5a4"` and streams `FILE_CHUNK` frames.
- If the **Mac** is the sender and Android is the receiver, Mac sends `FILE_OFFER` on `control`, Android replies `FILE_ACCEPT` with `sessionId`, and Android opens the `file` socket to Mac (`direction: "pull"` implied when Mac sends — Mac streams chunks down that socket). This preserves the **single-listener (Mac-only)** rule in both directions!

**`FILE_CHUNK` (`0x23`) — Binary Payload**
```text
Bytes  0..7  : uint64_be transferId
Bytes  8..11 : uint32_be fileIndex
Bytes 12..19 : uint64_be offsetBytes
Bytes 20..N  : raw file bytes (recommended 65_536 B, max 262_144 B)
```

**`FILE_COMPLETE` (`0x24`)**
```json
{ "transferId": 1001, "fileIndex": 0, "sha256Hex": "64-lowercase-hex-chars" }
```

**`FILE_REJECT` (`0x22`) / `FILE_CANCEL` (`0x25`)**
```json
{ "transferId": 1001, "reason": "user_cancelled" }
```

**`LINK_SHARE` (`0x26`)**
```json
{ "url": "https://example.com", "title": "Example", "openImmediately": false }
```

### 6.4 Universal Clipboard

**`CLIPBOARD_SET` (`0x30`)**
```json
{ "contentId": "c1a2b3d4", "text": "hello world", "origin": "macos", "tsMs": 1766596000000 }
```
- Receivers MUST ignore duplicate `contentId` values and MUST NOT echo a received clipboard update back to the sender (loop prevention).

### 6.5 Notifications & Calls

**`NOTIF_POST` (`0x40`)**
```json
{
  "key": "0|com.whatsapp|12345|null|10234",
  "appName": "WhatsApp",
  "packageName": "com.whatsapp",
  "title": "Alice",
  "body": "Are we still on for 7pm?",
  "tsMs": 1766596000000,
  "canReply": true,
  "actions": [{ "id": "reply", "label": "Reply", "isReply": true }]
}
```
*(Optional thumbnail/app icon omitted from v1 JSON or sent separately later to keep frames tiny.)*

**`NOTIF_DISMISS` (`0x41`)**
```json
{ "key": "0|com.whatsapp|12345|null|10234" }
```

**`NOTIF_ACTION` (`0x42`)**
```json
{ "key": "0|com.whatsapp|12345|null|10234", "actionId": "reply", "replyText": "Yes, see you then!" }
```

**`CALL_STATE` (`0x43`)**
```json
{ "state": "ringing", "number": "+15550199", "displayName": "Alice", "tsMs": 1766596000000 }
```
`state`: `"ringing"` | `"offhook"` | `"idle"`.

**`CALL_ACTION` (`0x44`)**
```json
{ "action": "reject" }
```
`action`: `"accept"` | `"reject"` | `"mute"`.

### 6.6 SMS / Messaging

**`SMS_THREADS_REQ` (`0x50`)**
```json
{ "limit": 30 }
```

**`SMS_THREADS_RESP` (`0x51`)**
```json
{
  "threads": [
    { "threadId": 42, "address": "+15550199", "displayName": "Alice", "snippet": "On my way", "tsMs": 1766596000000, "unread": true }
  ]
}
```

**`SMS_MESSAGES_REQ` (`0x52`)**
```json
{ "threadId": 42, "limit": 50 }
```

**`SMS_MESSAGES_RESP` (`0x53`)**
```json
{
  "threadId": 42,
  "messages": [
    { "id": 901, "direction": "incoming", "body": "On my way", "tsMs": 1766596000000 }
  ]
}
```

**`SMS_SEND` (`0x54`) / `SMS_SEND_RESULT` (`0x55`)**
```json
{ "requestId": "req-1", "address": "+15550199", "body": "Got it!" }
```
```json
{ "requestId": "req-1", "success": true, "error": null }
```

### 6.7 Screen Mirroring & Continuity Camera

**`MIRROR_START` (`0x60`)**
```json
{ "sessionId": "mir-1a2b", "maxWidth": 1080, "maxHeight": 2400, "maxFps": 30, "bitrateBps": 4000000 }
```

**`CAMERA_START` (`0x70`)**
```json
{ "sessionId": "cam-1a2b", "lens": "back", "width": 1280, "height": 720, "fps": 30, "bitrateBps": 3000000 }
```

**`MIRROR_CONFIG` (`0x62`) / `CAMERA_CONFIG` (`0x72`)**
```json
{ "sessionId": "mir-1a2b", "width": 1080, "height": 2400, "rotation": 0, "codec": "h264" }
```

**`VIDEO_FRAME` (`0x63`) — Binary Payload**
```text
Bytes 0..7 : uint64_be presentationTimestampUs
Byte  8    : uint8 flags (bit 0 = 0x01 keyframe IDR, bit 1 = 0x02 codecConfig SPS/PPS)
Bytes 9..N : raw H.264 Annex-B byte stream (start codes 00 00 00 01)
```

**`INPUT_EVENT` (`0x64`)** — normalized coordinates `[0.0 .. 1.0]` so orientation/scaling stays exact.
```json
{ "kind": "tap", "x": 0.5, "y": 0.72 }
```
Supported `kind` values: `"tap"` (`x,y`), `"swipe"` (`x,y,endX,endY,durationMs`), `"scroll"` (`x,y,deltaY`), `"key"` (`key`: `"home"|"back"|"recents"|"enter"|"backspace"`), `"text"` (`text`).

---

## 7. Android 16 (API 36) Platform Notes

- **Target/Compile SDK:** 36 (`minSdk` 29).
- **Foreground Service:** Declare `android:foregroundServiceType="connectedDevice"` (plus `mediaProjection` only when mirroring is active, and `camera` only when Continuity Camera is active) so idle battery stays minimal.
- **Permissions (requested lazily per feature):**
  - Core: `INTERNET`, `ACCESS_NETWORK_STATE`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_CONNECTED_DEVICE`, `POST_NOTIFICATIONS`.
  - Notifications: `NotificationListenerService` (requires one-time "Allow restricted settings" on sideloaded APKs).
  - Calls: `READ_PHONE_STATE` (and optional `ANSWER_PHONE_CALLS`).
  - SMS: `RECEIVE_SMS`, `READ_SMS`, `SEND_SMS`.
  - Mirroring: `MediaProjection` consent + `FOREGROUND_SERVICE_MEDIA_PROJECTION` + optional `AccessibilityService` for touch control.
  - Camera: `CAMERA` + `FOREGROUND_SERVICE_CAMERA`.
- **Battery Optimization:** User may set app battery usage to **Unrestricted** if they want instant background wakeups across Doze on strict OEM ROMs.
