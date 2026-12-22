# NetPeek + Flux sync, version 1

For whoever builds either side: NetPeek (Mac, Swift) or Flux (Android, Kotlin).
Both apps must follow "The link" and "Messages" exactly. The rest is guidance.

**Status, 2026-12-22:** agreed design, version 1. The Mac side is being built now. The online mailbox isn't online yet. Its address comes inside the QR code, so Flux needs no fixed address.

**Tested on 2026-12-22:** the encryption below, between a Swift server and a separate Node.js client on one Mac. The right key and a 3 MB message worked. A wrong key, a changed message, a replayed message and an oversized length were all refused.
The mailbox test values also match in Swift and Node.js.
**Not tested:** Android, a real Wi-Fi network, finding the Mac with Bonjour, the QR code, the macOS firewall, the mailbox itself.

## What people get

1. In NetPeek: Settings > Phone > Pair. A QR code appears.
2. In Flux: Settings > Mac > Scan. Done, once.
3. From then on, each app shows the other device's usage. On the same Wi-Fi they talk directly. Anywhere else, they use an online mailbox that only holds locked data.

- NetPeek gets a Phone page: today, history, top apps, mobile and Wi-Fi, plan left.
- Flux gets a Mac page: today, history, top apps.
- Either app can unpair. Each asks whether to keep or delete the other device's history.
- "Sync when away from home" is **on by default**, with a switch in both apps. Turning it off in one app stops it for both. The pairing screen says so in one line.
- Not in version 1: changing the phone's plan from the Mac, more than one phone or Mac.

## Rules that keep the numbers right

1. **Never add Mac usage to the phone's mobile usage.** When the Mac uses the phone's hotspot, Flux already counts it as `-5`. The phone's plan is always Flux's own number.
2. **The phone owns its plan.** NetPeek shows it read-only.
3. **Replace, never add.** Each batch covers a time range. The receiver deletes that device's rows in the range, then inserts the batch, in one database transaction. Sending twice is harmless, and Flux needs no `updatedAt` column.
4. **Send exact times, not hour numbers.** India is 5 h 30 min ahead of UTC, so local hours start at half past in UTC. Each row carries its own start and end.
5. **Send bytes only.** Flux shows 1 GB as 1024³ and NetPeek as 1000³. Each app shows synced data in its own style, so the same bytes can read about 7% differently.
6. **Send device totals and app rows separately.** They don't always add up, so never work one out from the other.
7. **Don't merge apps across devices.** `com.whatsapp` on the phone and WhatsApp on the Mac stay separate.
8. **Never send** Wi-Fi names, website or server addresses, file paths, or Mac user names.

## The link

The Mac listens and the phone connects, because Android often stops background listeners.

### Finding the Mac
- NetPeek advertises Bonjour service `_netpeek._tcp` with TXT `v=1` and `id=<mac id>`. It prefers TCP port 48210. If that's taken it uses another, and Bonjour carries the real one.
- Flux tries the last address that worked, then Bonjour (`NsdManager`), then the addresses from the QR code. Time limit: 5 seconds each.
- NetPeek accepts only private and link-local addresses, one connection at a time, with a 10-second limit on silence.

### QR code
`netpeek://pair?v=1&id=<mac id>&s=<32 random bytes, base64url, no padding>&p=<port>&h=<ip>,<ip>&m=<mailbox address, URL-encoded>`

`m` is missing when away sync is off or unavailable. Always `https`, except `http` to this same device or a private address while testing.

It works once and expires after 5 minutes. Scan it inside Flux, not with the camera app, so the secret never reaches another app.

### Frames
Every message is a 4-byte big-endian length, then that many bytes. The maximum is 4 MiB; close the connection above that.

### Starting a connection
1. Phone sends, unencrypted: `{"v":1,"mode":"sync","id":"<phone id>","nonce":"<16 random bytes, base64>"}`
   For pairing, `mode` is `pair`.
2. Mac replies, unencrypted: `{"v":1,"id":"<mac id>","nonce":"<16 random bytes, base64>"}`
3. Both work out:
   - `salt` = SHA-256(phone's message bytes + Mac's message bytes), exactly as sent, without the lengths
   - `secret` = the QR secret for `pair`, or the saved 32-byte key for `sync`
   - phone-to-Mac key = HKDF-SHA256(`secret`, `salt`, info `netpeek-flux/1 phone-to-mac`, 32 bytes)
   - Mac-to-phone key = HKDF-SHA256(`secret`, `salt`, info `netpeek-flux/1 mac-to-phone`, 32 bytes)
4. Everything after that is AES-256-GCM. The frame holds the ciphertext, then the 16-byte tag. The 12-byte GCM nonce is four zero bytes, then an 8-byte big-endian counter. Each direction counts from 0. No extra authenticated data.
5. If any message fails to decrypt, close the connection and keep nothing from it.

Use a plain `Socket` on Android. `HttpURLConnection` would hit Android's block on unencrypted HTTP. `Cipher`, `Mac` and `MessageDigest` cover the encryption. HKDF is about ten lines on top of `Mac`.

One limit: someone who recorded the Wi-Fi traffic and later stole the saved key could read those recordings.

### Test values
Check these before connecting real apps. CryptoKit and Node.js both gave these results.

```
secret         000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
phone message  {"v":1,"mode":"sync","id":"phone-test","nonce":"AAAAAAAAAAAAAAAAAAAAAA=="}
Mac message    {"v":1,"id":"mac-test","nonce":"AQEBAQEBAQEBAQEBAQEBAQ=="}
salt           3077082114d1726c4d541bcd232cb7420c813d5eefe679cb56a3294cf552ee3e
phone-to-Mac   922c238fa246fd129a332b3db417517b5795859b7349c8ae9cf999cebef5c0cf
Mac-to-phone   de4c3fa285f17c3355429afdc87002a23bcbd62750637f626c62d3619a5bc4db
first phone message, text   {"t":"done"}
first phone message, sent   8cfa36679f4c142df0dba32e46ce39a2064caef345ae9bdeae20c056
```

## Messages

JSON, UTF-8. Times are Unix milliseconds. Ignore unknown fields and unknown `t` values, so either app can add things later.

### Pairing
1. Phone: `{"t":"pair","id":"<phone id>","name":"Pixel 9"}`
2. Mac: `{"t":"paired","name":"My Mac","key":"<new 32 random bytes, base64>","mailbox":"<address, or missing>"}`
3. Phone saves the key, then: `{"t":"ok"}`
4. Mac saves the key, cancels the QR code and shows the phone's name. Both close.

If the phone can't reach the Mac directly, it pairs through the mailbox instead (below).

### Syncing directly
1. Phone: `{"t":"state","have":<ms>,"away":true}`
2. Mac: `{"t":"state","have":<ms>,"away":true}`
3. Phone: `usage` messages, oldest first, then one `plan`, then `{"t":"done"}`
4. Mac: `usage` messages, oldest first, then `{"t":"done"}`
5. Phone: `{"t":"ok"}`. Both close.

`away` is that app's "Sync when away from home" switch. If either side says `false`, neither uses the mailbox. If it's missing, treat it as `true`.

`have` is the end of the newest range the app has saved from the other device, or 0 for none. The sender starts 2 hours before the other side's `have`, rounded down to a local hour. If that lands on data it only keeps as daily rows, it rounds down to local midnight. Because the receiver says what it has, a lost connection or a reinstall repairs itself.

First sync: daily rows up to 90 days back, and hourly rows for the last 7 days. One `usage` message covers at most one day of hourly rows or 30 daily rows.

### `usage`
```json
{"t":"usage","from":1797780600000,"to":1797784200000,
 "apps":[{"id":"com.example.streamer","name":"Example Streamer"}],
 "totals":[[1797780600000,1797784200000,"mobile",412318720,9437184]],
 "rows":[[1797780600000,1797784200000,0,"mobile",412318720,9437184,398458880]]}
```
- `totals`: start, end, network, received, sent.
- `rows`: start, end, position in `apps`, network, received, sent, foreground bytes (or `null`).
- Network is `mobile`, `wifi`, `wired` or `any`.
- Every row starts at or after `from` and ends at or before `to`. For the current hour, `to` is the end of that hour.
- An empty range is still sent, so old rows get cleared.

App ids:

| App | Id |
|---|---|
| Android app | package name |
| Flux uid `-4` / `-5` / `0` and `1000` | `android:removed` / `android:hotspot` / `android:system` |
| Mac app with a bundle ID | bundle ID |
| Mac program without one | `mac:<program name>`, never its path |

### `plan` (phone only)
```json
{"t":"plan","type":"daily","quota":2147483648,"used":1503238553,
 "start":1797705000000,"end":1797791400000,"warnPercent":85,"packEnds":null,"asOf":1797784000000}
```
`type` is `none`, `daily` or `monthly`. Flux works out `used`, because only Flux knows its excluded apps. NetPeek shows it with its age ("as of 20 min ago") and treats it as over once `end` passes.

## Away from home: the mailbox

A small web service holds one locked box per device, called `phone` and `mac`. Each new upload replaces that device's last one. The service can't read the contents. It can see internet addresses, times and sizes. Boxes untouched for 30 days are deleted.

### Keys
All from the saved 32-byte key, with HKDF-SHA256, an empty salt and 32 bytes out:
- box token: info `netpeek-flux/1 mailbox-token`, sent as base64url without padding
- key for the `phone` box: info `netpeek-flux/1 mailbox phone`
- key for the `mac` box: info `netpeek-flux/1 mailbox mac`

### Requests
Every request carries `Authorization: Bearer <box token>`.

| Request | Meaning | Answers |
|---|---|---|
| `PUT <address>/v1/phone` | Phone saves its box | 204; 413 if over 1 MiB |
| `GET <address>/v1/mac` | Phone reads the Mac's box | 200 with the bytes; 404 if empty |
| `DELETE <address>/v1` | Empty both boxes | 204 |

The Mac does the same with the names swapped. 401 means a bad token. On 429 or 5xx, wait for the next turn.

### What's in a box
12 random bytes (the GCM nonce, new every time), then AES-256-GCM ciphertext, then the 16-byte tag. No extra authenticated data. Unlocked, it's JSON:

```json
{"v":1,"sent":1797784000000,"messages":[{"t":"state","have":0,"away":true}]}
```

- `sent` is the time in ms, and always higher than your last one. Ignore a box whose `sent` isn't newer than the last you accepted. That stops old data being replayed.
- `messages` are the same messages as above: one `state`, then `usage` oldest first, then the phone's `plan`. No `done` or `ok`.
- Send `usage` starting from the other side's last known `have`, using the same rounding as direct sync. Until you know it, use 0.
- Stop adding `usage` at about 900 KB. The rest goes next time, once the other side's `have` moves forward.

### When to use it
- Try direct sync first. Skip the mailbox if direct sync worked in the last 15 minutes.
- In the background: read, then save, at most every 30 minutes. This keeps the free hosting going.
- When someone opens the other device's page: read straight away, at most once a minute.
- Works on mobile data and Wi-Fi. The first upload can be up to 1 MB, later ones much smaller.
- When the switch is turned off, or on unpairing: `DELETE`, then stop.

### Pairing through the mailbox
Use the QR secret in place of the saved key to make the token and box keys.
1. Phone tries the Mac directly first, for up to 5 seconds per address.
2. If that fails and the QR code has `m`, phone saves a box with one `pair` message, then reads the `mac` box every 3 seconds for up to 2 minutes.
3. While the QR code is open, the Mac reads the `phone` box every 3 seconds. When it finds `pair`, it saves the new key and answers with a box holding `paired`.
4. Phone saves the new key, then sends `DELETE` with the QR token.

### Test values
Swift and Node.js both gave these results.

```
saved key      000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
box token      gPNilvQ3DfwlSVyptZe9r7RK1g_d9l0BYLNWjyIDfJU
phone box key  1706f4fa66624a9fefc67f8b939d78ab9a5f01e32f9229a6543c7c690f755797
mac box key    3994b1d2594a438e37c6db505ac41e2190565b55175e29ad922b68718d38999c
nonce          020202020202020202020202
text           {"v":1,"sent":1797784000000,"messages":[{"t":"state","have":0,"away":true}]}
phone box      02020202020202020202020253a07a110b20b3e551d1e6f7f8627ca18ef16cd49e0c6289be3d396c731401b5e49d4aa5d53af628c5337a44d88a806a34de8a3f69ce88a990466dc4bd0474c0bd2761a353185ce717ae76d809662681bd3b810464510b9baad1bad6
```

Until the real mailbox is online, test against a tiny fake one that follows the table above.

## Android work (Flux)

1. `SyncManager` in `AppContainer`, called right after `c.archiver.sync()`. On Wi-Fi it tries direct sync, otherwise the mailbox.
2. A random `phoneId`, and the saved key encrypted with Android Keystore, in their own preferences file. Keep both out of Android Auto Backup and Flux's own backup zip.
3. New Room tables for the Mac's rows, as migration 1 to 2. Don't mix them into `usage`.
4. Turn uid into package name. Several uids can share one id, so add them together before sending.
5. A QR scanner. Without Google Play Services, ZXing core plus the camera is a good fit. It needs the camera permission, asked only when scanning.
6. A Mac page, plus "Last synced", "Couldn't reach your Mac" and the "Sync when away from home" switch.
7. Permissions: with Flux's current target (API 35), Google's guide says local network access comes with `INTERNET`, so nothing new. From target API 37 it needs `ACCESS_LOCAL_NETWORK`, asked while the app runs. Source: https://developer.android.com/privacy-and-security/local-network-permission

## Mac work (NetPeek)

1. Listener and Bonjour, on only after pairing or while the QR code is open.
2. New tables for the phone's rows, as history migration v2. Keep them out of the Mac's own totals and limits.
3. The saved key in a private file (mode 600). NetPeek is ad-hoc signed, so Keychain could ask again after each update.
4. Build local hours and days from the minute rows. **Existing bug to fix first:** the History and Monthly Report charts group by UTC, so in India a "day" starts at 5:30 am.
5. Send app rows only from the day this ships. In the Mac history checked, NetPeek 0.3.0 and earlier recorded only a small part of per-app usage on most days. Totals can go back 90 days.
6. App rows use network `any`, because NetPeek doesn't record which network each app used. Totals come from physical connections only (`en*`), so VPN traffic isn't counted twice.
7. If the firewall asks to allow incoming connections, say why in the app first. It may ask again after an update.
8. Reuse the phone's address: if it equals the Mac's router address, the Mac is on that phone's hotspot. NetPeek can then label it.

## Order of work

1. Both sides: pass the test values.
2. Pairing, then one `usage` message, on real devices.
3. Full sync and both pages.
4. Test together: Wi-Fi off halfway through, phone restarted, Mac asleep, hotspot, a router that blocks devices from seeing each other, unpair, pair again. Then the same away from home: phone on mobile data, one app offline while the other saves, the away switch off and on.

## Answers to Flux's questions

1. **What NetPeek stores:** bytes received and sent per app per minute, and per network connection per minute. Apps are keyed by program path, with bundle ID and name alongside. It's kept for 1 year by default (24 hours to forever).
2. **Mac as server:** yes.
3. **QR code:** see above. A shared secret with AES-GCM, so there are no certificates to manage.
4. **Hotspot:** yes while the phone is syncing, using the router address check. Rule 1 keeps totals right even when it can't tell.
5. **Direction:** both. The first sync sends up to 90 days.
