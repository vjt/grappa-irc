# grappa — calls: CTCP signalling, SDP over E2E, WebRTC media

The design of one-to-one voice and video calls between two grappa users'
endpoints, filed as issue 2585. **Nothing in this document is implemented**:
it is the design the implementation will follow, written so that every fork
is visible and every ruling can be made once. The forks that still need
vjt's word are collected in §14; everywhere else the decision follows from
the documents this one cites.

**Scope.** One call between two people, each on one device, voice first and
video optional. Group calls, screen sharing, recording, call transfer, hold
and music, and any PSTN/SIP gateway are **non-goals** for the first cut.

**The idea is vjt's** (#grappa on Azzurra, 2026-11-06 21:43–21:50 CET, quoted
in the issue): *"con CTCP come signalling e il canale cifrato e2e come
transport, possiamo implementare SIP su CTCP e SDP su e2e, e aprire poi un
canale RTP tra i cicchetto […] con grappa che fa da media gateway"*.

---

## The three channels

| channel | carries | who can see it |
|---|---|---|
| CTCP `CALL` frames in PRIVMSG | setup and teardown: who calls whom, the call id, voice/video, accept/reject/hangup | the ircd, grappa, both users' clients |
| E2E inner messages (`call.sdp`, `call.ice`) | the SDP offer/answer and ICE candidates — IP addresses, ICE credentials, DTLS fingerprints | only the two endpoints (Olm) |
| DTLS-SRTP | the media itself | the two endpoints; grappa only as the relay, never as a reader |

**Why the split.** Signalling rides CTCP because it is the one channel that
needs no E2E session, no server state and no key exchange to say "I am
calling you", and because the ircd — not grappa — is the transport. SDP and
ICE ride the E2E channel because they carry the network paths and the media's
trust anchor (the DTLS fingerprint, §4d); in clear they would hand the ircd
the call's endpoints and a way to redirect the media. The price of clear
signalling is stated once, in §7.

---

## 1. The call id and the parties

- The **caller mints the `callid`**: 8 random bytes, standard base64,
  unpadded, 11 characters — the shape of a `msgid`
  (`Grappa.IRC.E2e.new_msgid/0`, `docs/E2E_PROTOCOL.md` §1). It names one
  call attempt and is never reused.
- The **caller device** is the endpoint that sent the INVITE; the **callee
  device** is the one that sent the ACCEPT. Both are E2E devices of their
  account (`docs/E2E_PROTOCOL.md` §3).
- A nick is **not** a party: the call is between two devices, and the trust
  in each is the trust in its master (§7).

## 2. Signalling on the wire (CTCP)

A frame is `\x01CALL <VERB> <callid>[ <arg>]\x01`, PRIVMSG to the peer's
nick. `VERB` is upper case on the wire and lower case in every JSON event,
the same convention as the E2E frame (`docs/E2E_PROTOCOL.md` §2).

| VERB | arg | from → to | meaning |
|---|---|---|---|
| `INVITE` | `voice` or `video` | caller → callee | a call is offered |
| `RINGING` | — | callee device → caller | this device is ringing (a hint) |
| `ACCEPT` | the accepting device's `did` | callee device → caller | this device takes the call |
| `REJECT` | `busy`, `declined`, `unavailable` | callee → caller | no call will be established |
| `CANCEL` | `timeout`, `canceled` | caller → callee | the caller withdraws before an ACCEPT |
| `HANGUP` | `normal`, `failed`, `timeout` | either → the other | a call ends, once an ACCEPT exists |

- The `callid` is exactly 11 characters of standard base64, unpadded; a
  frame carrying anything else is malformed and ignored.
- CTCP framing leniency is the usual one: the closing `\x01` is optional on
  receipt (`Grappa.IRC.CTCP.verb_args/1`).
- One call per pair of accounts at a time. A second INVITE while one is live
  is answered `REJECT busy` by the callee's client; grappa keeps no call
  state.
- A **non-grappa client** receives a plain CTCP query and, like any unknown
  verb, may ignore it or show it verbatim. grappa never auto-answers CALL —
  unlike VERSION and PING (`lib/grappa/session/event_router.ex:725`), an
  INVITE is for a person.

**Pacing.** bahamut blocks every CTCP to a client that receives more than 4
in 3 s, for 15 s, silently (`docs/CLIENT_PROTOCOL.md` §4f). grappa paces
outbound CALL frames at **3 per 6 s per recipient** and refuses the rest with
429; a whole call needs at most 6 frames.

## 3. The relay half: one typed event, one door, one push

Endpoints never parse IRC (`docs/CLIENT_PROTOCOL.md` §5). Today an unknown
CTCP verb in a PRIVMSG falls through to `privmsg_default/3` and persists as
a raw `:privmsg` row with no typed meta
(`lib/grappa/session/event_router.ex:3978`); a CALL frame must not take that
path. grappa classifies it, like the E2E frames at
`lib/grappa/session/event_router.ex:421`, and emits a typed event.

### 3a. The event

```json
{"kind": "call_signal", "network": "azzurra", "own": false,
 "peer": "vjt", "verb": "invite", "callid": "q83vEjRWeJA",
 "media": "voice", "did": null, "reason": null}
```

- `peer` is the other party's nick. `own: true` is the echo of a frame this
  account sent, so every device of the account follows the call (§8).
- `media` is non-null only on `invite`; `did` only on `accept`, a **routing
  hint** — the authoritative device is the one the E2E message comes from;
  `reason` only on reject/cancel/hangup. The keys are always present, `null`
  where they do not apply, as in `e2e_message`.
- An inbound frame is accepted only as a PRIVMSG to our own nick; a CALL to a
  channel is dropped without an event.
- **Nothing is persisted**: call signalling is control, not conversation.

### 3b. The door

`POST /networks/:network_id/calls`
`{"target", "verb", "callid", "media"?, "did"?, "reason"?}` → **202** `{}`.

- `target` is a nick — never a channel — and follows the wire-recipient
  rules of every send; `verb`, `media`, `did`, `reason` come from the closed
  sets of §2 and the `callid` is shape-checked. Anything else is 400.
- grappa emits `PRIVMSG <target> :\x01CALL …\x01`, broadcasts the
  `own: true` event, and persists no row.
- 429 when the per-recipient CALL pacing of §2 is spent; 404 like every
  per-network route when the session is absent.

### 3c. The push

An inbound INVITE raises a Web Push **once**, under the same private-message
preferences and mute as a DM (`docs/CLIENT_PROTOCOL.md` §4f): the title is
the caller's nick, the body "voice call" or "video call", the tag
`<slug>:call:<nick>` (so it stacks apart from the chat banner), and the DM
deep link plus `&call=<callid>`. A client that ignores `call` opens the
conversation, exactly as a client that ignores `e2e` opens the plaintext
one.

## 4. SDP and ICE over the E2E channel

Two inner message types join the table of `docs/E2E_PROTOCOL.md` §5 when
this lands. They travel in MSG/PKMSG bodies like any other inner message,
addressed to the **one device** they are for — the engine's `only`
(`cicchetto/src/lib/e2e/engine.ts:678`) — and they ride the **urgent lane**:
`call.sdp` and `call.ice` join `CONTROL_INNER`
(`cicchetto/src/lib/e2e/engine.ts:121`) and shottino's `e2e_priority`
(`frontends/shottino/e2e.c:3165`), so the send door carries
`priority: "control"`.

### 4a. `call.sdp`

```json
{"t": "call.sdp", "call": "q83vEjRWeJA", "role": "offer", "sdp": "v=0\r\n…"}
```

- `call`: the callid. `role`: `offer` | `answer`. `sdp`: the SDP text,
  1..16384 bytes.

Checks, first failure wins: the shape; a **live call** with this callid; the
`role` allowed for this side — the caller sends `offer`, the callee
`answer`, never the reverse; an `offer` only from a device of the master
pinned to the nick the INVITE came from; an `answer` only from the device
the ACCEPT named; the m-lines agree with the INVITE's `media` (a `video`
call may carry an audio and a video m-line, a `voice` call only audio); a
second offer or answer for the same call is ignored.

### 4b. `call.ice`

```json
{"t": "call.ice", "call": "…",
 "candidates": [{"mid": "0", "candidate": "candidate:…"}]}
```

- 1..32 entries per message; `mid` 1..16 characters; `candidate` 1..512
  bytes, the value of an `a=candidate` attribute.
- An empty `candidates` array is end-of-candidates.
- A message for a dead call, or with a malformed entry, is dropped without an
  answer — the rule for an unknown inner `t` (`docs/E2E_PROTOCOL.md` §5).

### 4c. Why this lane, and what it costs

Call setup is latency-critical, so the two types ride the urgent lane:
ahead of text, one urgent message whole at a time, within 36 s of fake-lag
bank per minute for the whole connection
(`docs/CLIENT_PROTOCOL.md` §4f). The bank is **shared with orders**
(CHAL/ACK), deliberately: an ACK must never wait behind an SDP. The charge
is `2 + len/120` s per line, so the offer must stay small: audio-first,
rtcp-mux, **no candidates in it** — they trickle in `call.ice`. A ~1.1 KiB
offer is 3 lines ≈ 16 s of bank; an ICE batch is 1–2 lines.

**First contact pays more.** A peer device with no Olm session is reached
only after KEYREQ → KEYS → PKMSG (`docs/E2E_PROTOCOL.md` §4, §6), which can
take the better part of a minute on the pacer. That is why the answer
timeout in §9 is 60 s and not 30.

### 4d. The fingerprint binding

The SDP's `a=fingerprint` is the DTLS-SRTP trust anchor: the media keys are
whatever the DTLS handshake derives, and the handshake is authenticated by
the fingerprint in the SDP. Because the SDP travels inside an E2E message,
the fingerprint is authenticated by the same device key, the same master and
the same pin as the chat: **the media session is as trusted as the
conversation, and grappa as a relay is not in that chain.** Nothing else is
signed — a signature over the SDP would restate what the Olm message already
proves.

## 5. The media

- **Voice**: Opus, 48 kHz, 20 ms ptime, rtcp-mux, DTLS-SRTP
  (AEAD_AES_128_GCM), ~32 kbps each way.
- **Video** (optional): whatever the two endpoints negotiate; VP8 is the
  first cut, the common denominator of the browsers and libdatachannel.
- **ICE**: host candidates, server-reflexive from grappa's STUN (§6), relay
  from grappa's TURN when no direct path exists; full trickle.
- No SDES, no non-DTLS SRTP, no unencrypted RTP, no third-party STUN or TURN.

## 6. grappa as STUN and TURN

**Nothing exists today**: measured, there is no STUN/TURN code under `lib/`
and no UDP listener at all (`grep -rn 'gen_udp' lib` is empty). The design:

- **One UDP listener** (default port 3478) answers STUN Binding
  (unauthenticated) and TURN (authenticated): the RFC 8656 core — Allocate,
  Refresh, CreatePermission, ChannelBind, Send/Data indications,
  ChannelData — with UDP allocations only and a relay port range of its
  own. No TCP/TLS allocations, no alternate servers, no mobility.
- **Credentials** are TURN REST style, minted by grappa:
  `POST /networks/:network_id/calls/relay` → `{"urls": ["turn:<host>:3478?transport=udp",
  "stun:<host>:3478"], "username": "<expiry>:<subject_id>",
  "credential": "<base64 HMAC-SHA1(secret, username)>", "expires_at": …}`,
  lifetime 2 h. The secret is per deployment; a credential is a bearer token
  for the relay only, and carries no other authority.
- **Quotas**: per subject 2 concurrent allocations; a bitrate cap per
  allocation; a monthly byte quota per subject; a global ceiling. An
  allocation dies with its credential. Defaults in config, operator-tunable.
- **Why not coturn**: a second daemon with a second credential model on
  every substrate (the FreeBSD jail and the Linux systemd host both), and a
  coarser quota model, while grappa already owns the auth and the accounting.
  Revisit only if the minimal subset proves insufficient.
- **Why not a grappa-specific media gateway**: it would need its own
  congestion control and its own client code, and no ICE stack would speak
  it; standard TURN is consumed as-is by the browsers and by
  libdatachannel.
- **Phase**: v1 ships peer-to-peer + grappa STUN; TURN is its own slice, so
  until then a call between two peers with no direct path (symmetric NAT,
  CGNAT) ends cleanly with `HANGUP failed`. The design is complete now so
  the phase split is a schedule, not a fork.

## 7. Trust

- **The peer is its master key, never its nick** (`docs/E2E_PROTOCOL.md`
  §7). The SDP's authenticity is that of the master pinned to the nick.
- A **spoofed INVITE can ring** — an annoyance, paced, and blockable with
  the existing ignore/mute — but cannot establish a call: the media starts
  only when an offer arrives, and an offer is taken only from the pinned
  master. A nick takeover raises the key alarm, as in chat.
- **Replay and reflection**: the callid is fresh per call, so a replayed
  `call.sdp` names a dead call and is dropped; `role` prevents reflecting an
  offer back as an answer; Olm's own replay protection covers the message
  layer.
- **The server**: grappa sees the signalling (it is the transport), the E2E
  ciphertext, and — as relay — the peers' IP addresses and the SRTP flow. It
  cannot read or forge the media. It can drop or deny, as with any message.
- **The leak, deliberate**: the network learns that two nicks set up a call,
  when it starts and ends, and whether it is voice or video; it does not
  learn the media endpoints or the keys. This is the accepted price of CTCP
  signalling (vjt's idea); if that metadata must be hidden, the INVITE
  itself has to move into E2E, which costs the push and the pre-session
  ring.

## 8. Multi-device

- The INVITE reaches **every connected client** of the callee's account (one
  identity, up to 3 devices, `docs/E2E_PROTOCOL.md` §3). Each device may
  ring; each may ACCEPT; **the first ACCEPT wins**, naming its `did`. The
  caller's client takes the first and ignores the rest.
- The callee's other devices see the ACCEPT's `own: true` event and stop
  ringing; the caller's other devices see the INVITE echo and do not
  participate — the offer comes from the inviting device only.
- The offer is sent to the accepting device's **Ed25519 key** (the engine's
  `only`), resolved from the pinned master's list by the `did` in the
  ACCEPT. A `did` the list does not name yet: request the list and retry
  within the answer timeout; past it, `HANGUP failed`. The callee answers
  the offer's `from_did`, the device that sent it.
- Sibling devices of one account do not call each other.

## 9. The state machine

**Caller**

- IDLE → INVITING on INVITE; ring **30 s**.
- ACCEPT → CONNECTING: the offer goes out; ICE and DTLS get **60 s**, then
  ACTIVE.
- REJECT, CANCEL or a timeout → ENDED. A ring timeout sends `CANCEL timeout`
  first.

**Callee**

- IDLE → RINGING on INVITE (30 s). A user who declines, or a client denied
  the microphone, sends `REJECT declined`; an account already in a call
  sends `REJECT busy`.
- Accept → ACCEPTING: `ACCEPT <callid> <did>`, then await the offer for
  **60 s**.
- Offer → CONNECTING: the answer goes out; ICE and DTLS get 60 s, then
  ACTIVE.
- Offer timeout → `HANGUP timeout` → ENDED.
- ACTIVE ends on HANGUP, or on a media failure with `HANGUP failed`.

`RINGING` is a hint: a missing one never fails a call. One call per account
pair at a time, enforced by the clients.

## 10. The clients

### 10a. cicchetto (first cut)

The browser's `RTCPeerConnection` does the media; the E2E engine carries
`call.sdp`/`call.ice`; the UI is a call bar and overlay. `getUserMedia` is
asked for on INVITE (caller) and on accept (callee). The callee's UI words
the caller as **verified or not** from the pinned master, exactly as the
chat does — never from the nick alone.

### 10b. shottino (later, not this slice)

shottino is a grappa API client that does not parse IRC
(`frontends/shottino/README.md`), so it joins through the same
`call_signal` event and `POST /calls` door. `shottino-call` is
out-of-process and speaks WHIP/WHEP over HTTP today
(`frontends/shottino/call/whip.h`); it gains a `--sdp-io` mode: JSON lines
on stdin/stdout for offer/answer/ICE, no HTTP, with the frame stream and the
JSON event lines it already owns (`frontends/shottino/call/main.c`). Its E2E
engine gains the two inner types where it already dispatches
`sas.*`/`list`/`chal` (`frontends/shottino/e2e.c:870`). The WHIP/WHEP mode
stays: an SFU room call is a different feature, not a replacement.

### 10c. The SFU path

`shottino-call --whip` keeps working. Calls in a room served by Galène,
LiveKit or MediaMTX are **room calls**, outside this protocol.

## 11. iOS PWA

- WebRTC works in Safari and in an installed PWA; `getUserMedia` requires a
  secure context.
- **No CallKit**: no system call UI, no ringing from the lock screen, no
  call-log integration. A Web Push is the only out-of-app signal (§3c), and
  iOS delivers Web Push only to a PWA added to the Home Screen (16.4+).
- **Autoplay**: a ringtone may not play before a user gesture, so the first
  ring after a cold start may be silent on iOS. Accepted for v1.
- **Background**: WebKit suspends a backgrounded PWA; an active call may be
  interrupted when the app is backgrounded or the screen locks. v1 promises
  calls only with the app in the foreground on iOS; desktop browsers have no
  such limit.
- Echo cancellation is WebKit's; there is no custom AEC in v1.

## 12. Limits (v1)

| limit | value | side |
|---|---|---|
| callid | 11 chars, standard base64, unpadded | caller |
| ring timeout | 30 s | caller |
| answer timeout (ACCEPT → offer, offer → answer) | 60 s | both |
| ICE / DTLS timeout | 60 s | both |
| CALL pacing | 3 frames / 6 s per recipient | grappa |
| SDP | 1..16384 bytes | both |
| ICE message | 1..32 candidates, 512 bytes each | both |
| calls per account pair | 1 | clients |
| TURN allocations per subject | 2 | grappa |
| TURN credential lifetime | 2 h | grappa |

## 13. Versioning

- This design changes nothing today. When implemented, the `call_signal`
  event, `POST /calls`, the push payload and the relay-credentials route are
  wire changes, so `protocol_version` moves once
  (`docs/CLIENT_PROTOCOL.md` §2a).
- `docs/E2E_PROTOCOL.md` §5 gains the two inner rows. The conformance corpus
  does not pin inner message types (§12 there), so no corpus row: each
  endpoint's own suite tests them. The E2E wire version stays 2 — an inner
  message type is not a payload shape.
- An old client ignores the new event kind and the new inner types
  (additive-only), so a call to it rings nowhere and ends in `CANCEL
  timeout` on the caller's side.

## 14. Open questions for vjt

1. **Milestone.** The issue floats 1.6, 1.7 or 2.0; this document does not
   choose.
2. **An INVITE to an account with no connected client**: grappa knows
   presence; auto-REJECT `unavailable`, or let it ring out for 30 s?
   Recommendation: auto-REJECT.
3. **Missed calls leave no trace** if nothing is persisted (§3a). Persist one
   `server_event` row per inbound INVITE as the record? Recommendation: yes,
   the INVITE only.
4. **TURN phasing**: v1 peer-to-peer + STUN, TURN its own slice
   (recommendation), or TURN in the first implementation?
5. **Calls on by default, or behind a per-subject setting** that starts off?
