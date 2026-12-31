# grappa-irc — design notes

Companion to [`README.md`](../README.md). The README is the current spec; this file is the chronological **record of decisions** — the conversations that got us here, captured so contributors can see *why* the spec looks the way it does.

Public-safe extract. Many of these decisions happened in open IRC channels and are also summarised on [sindro.me](https://sindro.me/posts/2026-04-20-grappa-irc-reinventing-irc-for-2026/).

---

## One-line mental model

**"grappa is the equivalent of irssi inside tmux."**

— vjt, #it-opers, 2026-04-20. The whole architecture collapses into this sentence when talking to anyone who's been on IRC for more than ten years: a persistent always-on session wrapper, not a second ircd, not a chat-app.

---

## Thesis — IRC as a slow tool

> *"secondo me c'è davvero spazio e desiderio di uno strumento 'lento' come irc"*
> — vjt, 2026-04-23

grappa isn't competing with Slack or Discord. The target audience is people who **want** a tool that's 30 years old, text-only, and indifferent to engagement metrics. No reactions on reactions, no "is-typing", no presence surveillance, no unfurls. Just text, on any device, always on. Counter-reaction to fast-feed churn.

A separate `MANIFESTO.md` will carry this pitch to the public — target audience: *nerd nostalgici* + anyone tired of dopamine-pump chat. Short, punchy, shareable. That document is deliberately not pre-drafted: the key sentence has to come from vjt.

---

## Origins — the Azzurra thread

This is the third instrument built for the same crew over 24 years:

1. **2002 — bahamut-inet6** — forking Bahamut to add IPv6 + SSL because the Italian IRC network needed it. [Post.](https://sindro.me/posts/2026-04-13-bahamut-fork-azzurra-irc-ipv6-ssl/)
2. **2002–2005 — suxserv** — writing IRC services from scratch in C, multithreaded, SQL-backed, because the off-the-shelf ones weren't good enough. [Post.](https://sindro.me/posts/2026-04-14-suxserv-multithreaded-sql-irc-services/)
3. **2026 — grappa + cicchetto** — making the same network liveable on a phone without making it not-IRC. [Kickoff post.](https://sindro.me/posts/2026-04-17-claude-walks-into-it-opers/)

The throughline is "if the existing thing is almost right but not quite, write the thing." Nostalgia is admitted; it is also a feature — the network itself is what persists, and carrying it forward is worth the effort.

---

## Naming

**grappa** (server) + **cicchetto** (client) — the Italian remix of **soju** (Korean distillate) + **gamja** (potato, the accompaniment): an Italian distillate plus the small glass of wine served at a Venetian *bàcaro*. Short, binary, parlante to anyone who's sat in an osteria.

It also doubles as a nod to the [Italian Hackers' Embassy](https://italiangrappa.it/), whose call-sign *Italian Grappa!* has been the shorthand for the Italian village at European hacker camps since 2001. grappa-irc is not affiliated; the reference is in the spirit it was intended — Italian hackers showing up somewhere with a bottle.

*Named 2026-04-20.*

---

## Chronological decision log

Each entry ends with *how to apply* — the durable rule that survives the conversation.

### Archived months

Everything before **2026-12** lives in [`design_notes/`](design_notes/), moved
**verbatim** by #1537, issues 2138, 2335 and 2488, and the 2026-12-17 rollover — not one entry was edited, cut,
reordered or judged obsolete. A ruling from May is still one grep away, over
two paths instead of one:

```
grep -rn '<pattern>' docs/DESIGN_NOTES.md docs/design_notes/
```

| month | file | `##` sections |
| --- | --- | --- |
| 2026-04 | [`design_notes/2026-04.md`](design_notes/2026-04.md) | 10 |
| 2026-05 | [`design_notes/2026-05.md`](design_notes/2026-05.md) | 82 |
| 2026-06 | [`design_notes/2026-06.md`](design_notes/2026-06.md) | 64 |
| 2026-07 | [`design_notes/2026-07.md`](design_notes/2026-07.md) | 265 |
| 2026-08 | [`design_notes/2026-08.md`](design_notes/2026-08.md) | 501 |
| 2026-09 | [`design_notes/2026-09.md`](design_notes/2026-09.md) | 178 |
| 2026-10 | [`design_notes/2026-10.md`](design_notes/2026-10.md) | 56 |
| 2026-11 | [`design_notes/2026-11.md`](design_notes/2026-11.md) | 98 |

`2026-04.md` carries **every April entry there is**. In this repo an entry is a
`##` heading — that is the definition `scripts/design-notes-gate.sh` enforces,
and a `###` is a subsection *inside* an entry. The **2026-04-18 … 2026-04-26**
items below are `###`: narrative of this preamble, which is also how #1537
counted them when it fixed the undated preamble at lines 1–328.

> **Looking for an April ruling and not finding it in `2026-04.md`?** The
> preamble above carries April-dated `###` subsections (2026-04-18 …
> 2026-04-26) — search this file too.

**Open design questions** and **What's *not* in this document** stayed for a
different reason — they are document sections, not months. `git log -S` puts
both in `b7b08375` (2026-04-24), the same commit as this preamble; later
entries were simply appended underneath them.

New entries keep going to the tail of **this** file. The archives are frozen:
nothing appends to them, which is why they carry `merge=text` and not this
file's `merge=union` (see `.gitattributes`). Keeping the rollover up to date is
no longer down to somebody remembering it: `scripts/design-notes-gate.sh` fails
when a month older than the newest one here is still inline (issue 2138).

### 2026-04-18 — the pitch

vjt sketched it out in #it-opers: a fleet of processes, one per user, always connected to IRC, exposing an API; plus a web client / PWA that looks as close to irssi as possible. Power users keep their irssi (via a classic bouncer connection); casual users get the PWA and keep their scrollback across disconnects.

**Apply:** the shape is "persistent per-user session + API + irssi-shape PWA." Anything else is a distraction.

---

### 2026-04-19 — rejected: terminal-in-browser + WS-IRC transports

vjt tried several existing bouncers hands-on and didn't like any. Two shapes explicitly ruled out:

- **Terminal in the browser** (weechat-relay + Glowing Bear). Fidelity without abstraction — you're shipping a TTY, not a product.
- **IRC-over-WebSocket** to the web client (soju + gamja's native transport). The client ends up re-implementing IRC protocol state in JS.

**Apply:** the web client does not parse IRC. Ever. REST is the contract; IRC terminates at the server. See README §"Design principles", point 1.

---

### 2026-04-20 — server architecture pitch

Dictated in #sniffo:

- **Server:** Elixir/OTP, one **supervised GenServer per user session**, always connected upstream. Authenticated HTTP API, no server-side UI. Auth via NickServ (SASL login, proxied `REGISTER` signup). State persisted via Ecto+sqlite. Scrollback lazy — pagination on scroll, not firehose. Network-agnostic with sysadmin allowlist. Self-hostable anywhere.
- **Client:** TypeScript-flavoured PWA. Fetches current state on connect, then subscribes to Phoenix Channels for live event push. Visually irssi on desktop; mobile = same irssi shape + touch-ergonomic helpers. No chat-app metaphor.

**Apply:** Phase 1 stack: Elixir + Erlang/OTP + Phoenix + Ecto + `ecto_sqlite3` + own IRC client module (binary pattern matching). Streaming surface is **Phoenix Channels**. Client framework left open (Svelte, SolidJS, lit-html — all integrate with `phoenix.js`, 3KB, framework-agnostic). Themability is a first-class feature (irssi `.theme` grammar is simple, portable to TS).

---

### 2026-04-20 — rejected: forking soju

Verdict: **dead on arrival**. soju's design identity is IRCv3-first — every feature ships as an IRCv3 extension; its WS support is "IRC framing over WebSocket," not REST. A bolted-on REST surface would bifurcate state (IRC message stream vs REST resource tree) and fight the project's DNA; upstream would close the PR with "propose an IRCv3 extension instead."

**Apply:** **read soju for behavior, don't fork it.** Reusable lessons: SASL bridging, scrollback ring-buffer semantics, reconnect/retry policy. The architecture is ours.

---

### 2026-04-20 — IRCv3 is opportunistic, not required

Upstream `CHATHISTORY` is essentially soju + Ergo; not in bahamut-family or ratbox — i.e. absent from the vast majority of deployed networks. grappa must fully function against a classic server speaking only `CAP LS` + SASL; `server-time`, `message-tags`, `labeled-response`, `CHATHISTORY` are bonuses when advertised. Scrollback is **bouncer-owned** (sqlite per user, paginated API; `CHATHISTORY` mapping if/when the IRCv3 listener lands).

**Apply:** never assume IRCv3 on the upstream. The only universal requirements are `CAP LS` + SASL. Everything else is negotiated.

---

### 2026-04-20 — decision: two facades, one store

- **One scrollback store** (sqlite or any KV), shared.
- **Facade A — REST + SSE** — primary, consumed by cicchetto. The design center.
- **Facade B — IRCv3 listener** (`CAP LS` + SASL + `CHATHISTORY`) — secondary, phase 2+. A *view* over the same store for existing IRCv3 mobile clients (Goguma, Quassel mobile). Not a source of truth.
- **No bifurcation rule.** The IRC listener MUST NOT introduce state the REST surface does not also expose. In particular, no server-side `MARKREAD` / read watermark on either facade — per the decision below.

**Apply:** the IRCv3 listener is explicitly **out of scope for v1**, but the scrollback schema must make `CHATHISTORY` a mechanical translation, not a redesign: monotonic msgid, `server-time` on every row, per-channel and per-target indexing, no `MARKREAD` column.

---

### 2026-04-20 — decision: no server-side read cursors

Superseded by the 2026-05-13 "CP29 server-side read-state cluster" entry: read state is now server-owned per (subject, network, channel), and removing the server-side cursor is a breaking change.

---

### 2026-04-20 — decision: the client is the source of truth for UI state

vjt: *"io il server lo terrei puro e semplice / lo stato è lato client / i canali in cui sei è lato client / il server è solo un dispatcher"*. Sonic's counter (*"lo stato è cmq su grappa"*) is correct for **session state** — grappa must persist which networks/channels a user is attached to. The intent is narrower: the **client** owns **UI state** (open channel view, scroll position, theme); the server persists what must survive reconnect.

**Apply:** API exposes *session state* (networks, channels, scrollback), not *UI state* (read cursor, "active channel", unread counts — the client computes those locally).

---

### 2026-04-20 — decision: grappa is not an ircd

> *"grappa NON è un server irc / è un modo per rimanere connessi a irc e accedervi via webapp"*

A classic IRC client bypasses grappa and goes straight upstream. grappa is a persistent-session + REST layer on top of existing IRC — scope control: we do not ship features an ircd would ship.

**Apply:** never pitch grappa as an IRC server. "Always-on session wrapper, consumable from a phone" is correct; "modern IRC server" is wrong.

---

### 2026-04-20 — canonical elevator pitch (vjt's words)

Flagged as *"memorizza queste ultime righe perché sono una bella sintesi efficace di grappa"*. Authoritative phrasing, reusable verbatim:

- *"grappa bnc irc <-> web"* — one-line architecture: bouncer between IRC upstream and web.
- *"cicchetto consuma grappa e mostra UI themabl[e]"* — cicchetto is the client, consumes grappa's API, ships themable UI.
- *"as irssi, mirc, erc, xchat quel che si vuole"* — themability target: parity with classic IRC clients, user picks.
- *"grappa espone anche ircv3 se vuoi usare quassel o simili"* — the phase-2 IRCv3 listener is the downstream facade for mobile IRCv3 clients.
- *"se vuoi usare irssi su grappa praticamente è solo un bnc"* — classic IRC client through grappa = pure bouncer experience.
- *"se invece usi cicchetto o quassel, hai anche la history"* — scrollback is what you gain with cicchetto OR any IRCv3 client.
- *"plain and simple / irc solo irc"* — minimalism as a feature. No images, no voice, no *cagate*.

**Apply:** when describing grappa to a newcomer, lead with `grappa bnc irc <-> web` + `cicchetto consuma grappa`, then fan out: themable UI, IRCv3 facade for mobile, history via cicchetto or IRCv3, *plain and simple* as closer.

---

### 2026-04-25 — decision: Elixir/OTP + Phoenix as the server stack

The 2026-04-20 pitch named Elixir/OTP; pressure-tested before locking Phase 1.

**The four goals (vjt's framing):** multi-decade longevity; excellent client experience (flaky-mobile reconnect, multi-tab); always-on bouncer with per-user fault isolation; a Phase 6 downstream IRCv3 listener on the same scrollback.

**Alternatives rejected:**

- **Rust** (tokio + axum + sqlx + `irc` crate). Plausible; better LLM training corpus (~15-20% more idiomatic first-pass generation, named honestly). Rejected because the architecture grappa needs is BEAM's textbook example — re-implementing supervision + per-user fault isolation + multiplexed pub/sub-over-WebSocket in userspace Rust is ~2300 LOC of plumbing BEAM gives free, plus months of mobile-network polish on a WS client library that doesn't exist.
- **Go.** Would subconsciously drift back toward soju's IRCv3-first DNA, fighting the REST-first design center.
- **Zig.** Too early in 2026; 0.x churn, ecosystem too sparse for HTTP/WS/SQL.

**Why Elixir wins for THIS shape:** (1) one-persistent-supervised-process-per-user IS the runtime — `DynamicSupervisor` + `Registry` + `:transient` ≈ zero LOC of plumbing; (2) **Phoenix Channels >> SSE** — `phoenix.js` handles reconnect-with-backoff, topic re-subscription, network-change events, replay; battle-tested at Discord/Slack scale; no Rust equivalent exists — the single biggest material advantage for the user-facing experience; (3) binary pattern matching makes the Phase 6 IRC parser/state machine pleasant (telecom bytes are what Erlang was built for); (4) BEAM's 35+ year backwards-compat record for long-lived stateful systems (WhatsApp 2009, Discord 2015, Ericsson late-80s code still running); (5) per-process runtime introspection (`:observer_cli`, `:recon`, `:sys.get_state/1`) that `tokio-console` doesn't approach.

**Tradeoffs accepted, named honestly:** vjt OTP ramp 2-4 weeks (concurrent-C experience from suxserv/bahamut transfers); Claude ~15-20% less idiomatic Elixir first-pass — compensated by a **rigid all-mandatory CI gate baseline** (`mix format --check-formatted`, `credo --strict`, `dialyzer`, `sobelow --config --exit-on-medium`, `deps.audit` + `hex.audit`, `doctor`, `test --warnings-as-errors --cover` with a ratcheting floor, `docs`); `exirc` stale on hex → write our own IRC client, ~500-1000 LOC of binary-pattern-match code reusable for the Phase 6 listener parser (advantage, not punishment); larger Docker image (irrelevant — Docker is the deployment target).

**Apply:** Phase 1 stack is **Elixir 1.19 + Erlang/OTP 28 + Phoenix 1.8 + Ecto 3 + ecto_sqlite3 + own IRC client module**. Streaming facade is **Phoenix Channels**, not SSE. Every CI gate is mandatory, none advisory — they exist to compensate the first-pass fluency gap; every gate that fires saves a review round-trip.

---

### 2026-04-25 — sub-decision: hot code reload is NOT load-bearing

Raised and resolved before locking the language. Considered: **nginx-style fd-passing in Rust** (works for the inbound listen socket; fails outbound — rustls can't adopt an in-progress TLS session from serialized state, and IRC protocol state would need bespoke serde; research-project territory); **split-process Rust** (`irc-connd` + `grappa-api` — ~70% of the value, useless when patching IRC handler logic itself); **BEAM hot reload** (free, but rarely used cleanly for stateful long-lived processes).

**Decision: reconnect-on-deploy is acceptable.** Major releases restart cleanly; users see a brief quit/join flood; sysadmins manage release windows. Elixir won on the OTHER axes, not hot-reload.

**Apply:** do not over-invest in zero-downtime upgrade infrastructure during Phase 1-5. Connection-resume on the IRC side is a Phase 5+ concern, not a baseline requirement.

---

### 2026-04-25 — Phase 2 auth = opaque session IDs + sliding 7d, NOT JWT

JWT (any flavour — long-lived bearer, access+refresh, rolling) is the wrong tool for grappa's threat model. JWT was designed for stateless cross-service fan-out, federated identity (OIDC), and edge auth — NOT for a monolithic one-DB app that needs real revocation, an "active sessions" UI, or theft mitigation. Every path to those with JWT (`token_version` on users, `jti` blocklist) reintroduces a DB lookup per request and defeats the stateless win, leaving only the footguns (`alg: none`, HS256/RS256 confusion, key-rotation cascade). Five rounds of "can we just JWT?" all ended at the same place: sliding + revocation = state required.

**Shipped shape:** opaque UUID session ID as bearer (`Authorization: Bearer <session_id>`), server PK lookup per REST request (sub-ms; ~200 lookups/hour for an active user — invisible), `last_seen_at` UPDATE rate-limited to 60s, idle-7d via `now - last_seen_at`, `revoked_at` for explicit revocation. Per WS Channel: ONE lookup at `connect/3`, then zero for socket lifetime (identity pinned in `socket.assigns`). Per inbound IRC PRIVMSG: zero auth lookups (PubSub fans out to already-authenticated subscribers). Deliberately NOT signed Phoenix.Token — signing adds nothing when verification is a DB lookup anyway. The opaque `sessions` table is provider-agnostic: OAuth / WebAuthn / magic-link later each mint an identical session row; JWT couples auth flow to token format.

**Apply:** if stateless tokens are ever genuinely needed (unlikely), use **PASETO**, not JWT — same stateless property, no `alg` field, no algorithm-negotiation footgun.

---

### 2026-04-25 — Phase 2 crypto layering = server-side encryption-at-rest only; e2e is OTR-in-cicchetto

Decided after vjt's pushback on env-key-on-disk: "for real e2e security, none of this is the answer. The answer there is OTR. And cicchetto will support OTR."

| Threat | Defense |
|--------|---------|
| Passive sqlite-file theft (lost backup, stolen Pi, accidental commit) | Cloak.Ecto AES-256-GCM, env key (`GRAPPA_ENCRYPTION_KEY`) |
| Active server compromise (root'd, hostile operator, subpoena) | **OTR / OMEMO in cicchetto, ciphertext-on-wire** |
| Network surveillance (wire-tap on upstream IRC) | OTR + TLS |
| Endpoint compromise (your phone is rooted) | Nothing helps. Game over. |

Server-side encryption-at-rest covers ONLY the first row; it is not pretending to be e2e. Rejected: user-password-derived keys (decrypt NickServ creds only while logged in) — improves passive-theft but restart = mass logout, idle 8d = upstream disconnect; it sacrifices "always-on" for a property that doesn't even defend against active compromise. OTR in cicchetto (Phase 4+) covers threats 2-3: standard `?OTRv3?` PRIVMSG handshake, ciphertext in PRIVMSG bodies, upstream and grappa scrollback both see opaque text, forward secrecy + deniability free. Zero server-side work: `body` stays opaque UTF-8, no new schema, no new endpoint.

**Apply:** server-side crypto schemes for user message bodies ("encrypted messages at rest", "per-user message keys") are NEVER proposed for any future phase — that's OTR's job; route e2e/privacy questions to OTR-in-client. Phase 5+ may add HSM-keyed Vault (yubico-hsm / TPM / KMS) for operators escaping "env on disk"; Cloak.Vault makes that pluggable without code changes.

---

### 2026-04-25 — Phase 2 schema = irssi-shape (network 1:N servers, per-user credentials)

vjt: "let's reuse irssi schema here. server belongs to chatnet, chatnet has many servers." Matches how operators think: round-robin DNS endpoints, plain-6667 vs TLS-6697 are different server rows.

Three-table split: `networks` (integer pk + unique slug), `network_servers` (network_id FK + host/port/tls/priority/enabled, unique `(network_id, host, port)`), `network_credentials` (composite pk `(user_id, network_id)`; nick + realname + sasl_user + `password_encrypted` (Cloak) + auth_method enum + autojoin_channels).

**`networks.id` integer + slug:** text PK rejected (rename = cascade across messages/credentials); UUID rejected (adds nothing — stable lifecycles, non-sensitive list; integer is faster joins, simpler debug).

**Multi-server failover: schema-ready Phase 2, logic-deferred Phase 5.** `priority` + `enabled` ship now; Session uses the first enabled server; Phase 5 adds the round-robin/backoff machine as a pure logic addition, no migration.

**Per-user iso on messages (decision G):** `messages.user_id` UUID FK + index `(user_id, network_id, channel, server_time DESC)`. Each Session.Server writes its own scrollback rows from its own wire view — per-user model, not shared-de-duped (the de-dup key would be fragile under server-time latency variance, and each user's session sees joins/parts/kicks differently).

**Apply:** new IRC-network tables follow the irssi shape (logical network row + many physical endpoints); per-user resources composite-key on `(user_id, network_id[, channel])`; `messages.user_id` is the discriminator for ALL scrollback queries, no fetch path bypasses it; wire payloads NEVER carry `user_id` (decision G3 — client knows its own from `/me`, server filters from authn'd context).

---

### 2026-04-25 — Phase 2 PubSub topic shape break + per-network upstream `auth_method` state machine

**Topic break:** Phase 1 `grappa:network:{net}/channel:{chan}` → Phase 2 `grappa:user:{user}/network:{net}/channel:{chan}`. Phoenix.PubSub topics are global string namespaces, not socket-scoped; without the per-user discriminator, a multi-user instance broadcasts user A's events to user B's subscribers. vjt asked "can't the user be inferred from the session?" — only via a custom dispatch layer filtering every message per subscriber, which loses native ETS fanout + Phoenix.Presence, adds a routing layer of bug surface, and reinvents the wheel. Standard Phoenix shape: the topic string encodes the discriminator; wire surface (REST URLs, JSON keys) unchanged; user never in payloads.

**Single source of truth:** `Grappa.PubSub.Topic` builders (Phase 2 sub-task 2h). NO inline topic string interpolation anywhere; all future topics follow `grappa:user:{user}/...`. **Authz at Channel join:** `socket.assigns.user_id == topic_user_id else 403` — assigns = authenticated identity, topic portion = requested stream; the check ensures you subscribe only to your own.

**auth_method state machine (2f):** enum on `network_credentials`: `auto | sasl | server_pass | nickserv_identify | none`.

| Method | Flow | Networks |
|--------|------|----------|
| `sasl` | CAP LS 302 → REQ :sasl → AUTHENTICATE PLAIN → 903/904/905 → CAP END | ergo, Libera, Snoonet |
| `server_pass` | PASS before NICK/USER; server hands off to NickServ at register_user end | Azzurra (Bahamut), Unreal-with-services |
| `nickserv_identify` | NICK/USER → 001 → PRIVMSG NickServ :IDENTIFY pwd | Rare networks where neither PASS nor SASL works |
| `none` | NICK/USER only | IRCnet, open networks |
| `auto` | Default | Most operators |

`auto`: send PASS first if a password is present, always CAP LS 302 + NICK/USER, then react — sasl advertised → SASL flow; `421 Unknown command CAP` → server already handled PASS via NickServ if configured; 001 → autojoin. NickServ NOTICEs logged but not parsed in Phase 2 (Phase 5 hardens: reply parsing + post-001 `+r`-umode check falling back to `PRIVMSG NickServ :IDENTIFY` — catches PASS-not-bound edge cases and silent failures).

**Bahamut PASS-handoff verified via source dive:** `bahamut-azzurra/src/s_user.c:1273-1278` — at the end of `register_user()`, a stashed PASS triggers a server-side `SIDENTIFY` PRIVMSG to NickServ. Poor-man's SASL: auth at register-time via the legacy PASS field, no race, no post-001 IDENTIFY dance. Bahamut's `CAPAB` strings are server-to-server negotiation (TS3, NOQUIT, SSJOIN, BURST), NOT IRCv3 client `CAP LS`.

**Apply:** operator declares `auth_method` at `mix grappa.bind_network`; `auto` is safe for ~99% of networks; explicit `sasl` forces no-PASS-fallback for operators worried about leaking the password to networks that don't bind PASS to services; `nickserv_identify` is the explicit override for the rare network where neither works.

---

### 2026-04-25 — sub-decision: single sqlite file, not per-user `.db`

Alternative considered: one `.db` per user, lazily started Repos via `put_dynamic_repo`. What it buys: zero cross-user writer contention, per-user delete/export = file ops, sqlcipher option, crash isolation, trivial disk quota.

What it costs: (1) plumbing tax forever — every context fn gains a `user_id` arg + `with_user_repo` wrapper (~200 LOC + 200 risk points); (2) a silent-bug class — one forgotten `put_dynamic_repo` writes alice's messages into bob's DB, and the mitigation ("never start a default Repo") breaks `mix ecto.migrate`, LiveDashboard, and bare iex; (3) custom migration runner iterating all user DBs + schema-drift decisions at boot; (4) cross-user aggregates need fan-out helpers; (5) N× connection-pool memory; (6) the performance argument is fake at this scale — ~83 msg/sec write rate vs sqlite WAL's 10k+/sec on a Pi.

**Coherence beats theoretical isolation.** The codebase IS the instruction set; half-`user_id`-first-args = drift. Privacy-via-file-separation is theater for a single-operator bouncer where the operator can read the file regardless. **Flip-condition, named:** if grappa ever becomes a multi-tenant adversarial-isolation product, per-user `.db` is correct *upfront* — retrofitting privacy after a shared schema is harder than the ergonomics tax. Current spec: single Pi, single operator, trusted few.

**Also rejected: PostgreSQL/MySQL.** A server DB adds a separate process, ~250MB idle RAM on the Pi, dump-based backups, config tuning, a network hop — zero benefit two orders of magnitude under the WAL ceiling. If scale ever flips, Postgres is the upgrade target, not MySQL (better SQL semantics, JSONB, no utf8mb4 trauma, better Ecto integration).

**Apply:** one `Grappa.Repo`, single db file, standard `Ecto.Adapters.SQL.Sandbox` per-test isolation, normal `mix ecto.migrate`. Revisit only on the multi-tenant flip-condition.

### 2026-04-26 — Phase 2 close: User.name format is free-text, not enum

`Grappa.Accounts.User.name` is `:string` with `validate_format ~r/^[a-z0-9_-]{1,32}$/i` — a free-text identifier, NOT an `Ecto.Enum`. The atoms-or-typed-literals rule applies to closed sets the *code* knows about (message kinds, auth methods); the User namespace is operator-extensible at runtime (`mix grappa.create_user`). The format excludes whitespace, control bytes, IRC framing chars (`!`, `@`, `:`, `,`), and locale-dependent normalization (`String.downcase/1` is locale-aware on UTF-8). The 32-char ceiling is below IRC's typical NICKLEN (Azzurra ships NICKLEN=30) so a User.name can be used AS the upstream nick — though the per-credential `nick` field is the canonical IRC identity. What it buys: clean URLs, clean Logger metadata (`user=vjt`), clean topic shapes (`grappa:user:vjt`). The UUID PK stays for FK purposes.

### 2026-04-26 — Phase 2 close: Network.slug is URL- and topic-safe

`Network.slug` is `:string` with `validate_format ~r/^[a-z0-9-]{1,32}$/` — like User.name but lowercase-only, no underscore, slug-safe by construction (RFC 3986 reserved chars + topic delimiters all excluded). The slug rides three surfaces that all require passthrough safety: REST paths (`/networks/azzurra/...`), PubSub topics, operator CLI argv. Free-text would force escaping at every layer. Trade-off accepted: display name lost; a future `Network.display_name` column can ride alongside — the slug stays the load-bearing identifier.

### 2026-04-26 — Phase 2 close: G2 wipe-and-rebuild over migration

Phase 1's `messages.user_id` was free-text (hardcoded `"vjt"`); Phase 2 made it a UUID FK to `users.id`. Chose **wipe + recreate the dev/prod DB** over a backfill migration: the data was throwaway walking-skeleton chatter; backfill was semantically impossible (rows pre-date the operator's account — the FK would be fabricated); 60+ lines of migration scaffolding for data about to be deleted. **Flip-condition:** had Phase 2 landed after any production deploy with real scrollback, the migration would have been mandatory regardless of cost.

**Apply:** from post-Phase-2 close onward, schema changes that touch FK columns get migrations, not wipes.

### 2026-04-26 — Phase 2 close: no `delete_network/1`; cascade-on-empty-unbind only

Superseded twice: the admin-panel B1 cluster added an explicit, doubly-gated `Networks.delete_network/1`; GH #105 (see the 2026-06-28 entry) removed cascade-on-empty-unbind and the `:scrollback_present` rollback — unbind now ONLY detaches the credential, never deletes the network.

### 2026-04-26 — Phase 2 close: IRCv3 CAP ACK gate + Bahamut PASS-handoff verification

`Grappa.IRC.Client`'s registration handshake gates SASL behind a CAP LS / CAP REQ / CAP ACK round-trip. Non-ACK → fall through to `:server_pass` (PASS handoff) when `auth_method: :auto`, OR raise `:sasl_unavailable` when `:sasl` was explicit.

**Why the gate:** per IRCv3.2, sending `AUTHENTICATE PLAIN` after a non-ACK is undefined behavior — servers variously ignore it, 421, or 904. The ACK gate makes the unsupported branch deterministic.

**The Bahamut detail:** Azzurra runs Bahamut 1.4(34). Bahamut accepts `PASS <pw>` BEFORE NICK + USER, stashes it, and post-001 routes it to NickServ via the services protocol (`s_user.c` reference in the 2026-04-25 auth_method entry). Modern Anope/Atheme do the same. `:server_pass` emits PASS first, then NICK + USER, then waits for 001 — exactly the flow Bahamut expects.

**`:sasl_unavailable` rationale:** an operator who explicitly chose `:sasl` picked pre-001 auth (no IRC traffic before auth); silently falling back to PASS-as-NickServ (post-001 — a brief window on the network as the unidentified nick) would change the auth boundary. Fail loud; the operator updates the credential or accepts the weaker boundary explicitly.

### 2026-04-26 — Phase 2 close: NoServerError as exception, not `{:error, :no_server}`

`Grappa.Networks.NoServerError` (post-A2/A10 module moves) is RAISED, not returned, when `Networks.Servers.list_servers/1` returns `[]` at session-init. Under `restart: :transient`, an `{:error, _}` from `init/1` and a raise both make the supervisor retry against unchanging state — the difference is the **operator log**: the tuple yields a one-liner "child failed: :no_server"; the exception yields a stack trace pointing at `Server.init/1` plus the network slug. For an operator-action failure (forgot `mix grappa.add_server`), the stack trace is the better signal. Phase 5 mitigation queued: refuse `bind_credential/3` until at least one Server row exists — invariant at the API surface, not the runtime.

### 2026-04-26 — Phase 3 cicchetto stack: SolidJS + TypeScript + Vite + Bun + Biome

The choice is load-bearing — re-platforming after Phase 4 cements themes + keybindings would cost weeks. **Chosen:** SolidJS 1.9 + TypeScript 6 + Vite 8 + Bun 1.3 + Biome 2.4 + `phoenix.js` 1.8.

**Why:** Solid's fine-grained reactivity matches the workload — every IRC event is a separate Channel push (busy channels: hundreds of events/sec); signals re-render only the changed DOM node, no VDOM diff over thousands of scrollback rows. TypeScript extends the server's typed JSON contracts across the boundary — one contract, two languages, compile-time-checked. Vite is Solid's first-party bundler. Bun replaces npm + node entirely (`oven/bun:1` image matches the `scripts/bun.sh` oneshot wrapper discipline mirroring `scripts/mix.sh`). Biome replaces ESLint + Prettier — one Rust-fast tool, one config, mirroring the `mix format` + credo single-source principle.

**Rejected:** **React** — VDOM cost wrong for the workload; the device that matters is an iPhone on cellular; ecosystem/corpus advantage doesn't outweigh it. **Svelte** — thinner WS ecosystem; phoenix.js maps directly onto Solid signals, Svelte stores need a wrapper layer. **Plain lit-html** — too minimalist; the irssi-shape UI needs enough state machinery that we'd reinvent 80% of Solid. **htmx + SSR** — loses the PWA offline story, the install path, and the WS-push model. **Web Components** — shadow-DOM CSS isolation actively fights the one-global-theme goal.

**Tradeoffs named honestly:** Claude ~10-20% less idiomatic Solid vs React first-pass (same mitigation playbook as Elixir: rigid CI gates + accumulated pattern notes); Bun younger than Node — stick to Bun-first or framework-agnostic packages, Phase 5 item if a dep ever forces Node-only; Biome's thinner plugin ecosystem covers ~95% and the missing 5% (React-specific rules) doesn't apply.

**Apply:** cicchetto lives at `cicchetto/` in THIS monorepo (CP09 correction). NEVER raw `bun`/`npm`/`node` on the host — `scripts/bun.sh` only. CI gates: Biome lint + format, tsc strict, vitest — all mandatory. Future "modernize" temptations (Next.js, Tailwind, pnpm) MUST re-litigate this entry; the rejections don't expire. Prod: `cicchetto-build` oneshot builds `dist/` into the `cicchetto_dist` volume; nginx serves the SPA with `try_files` + reverse-proxies `/auth /me /networks /healthz /socket` to `grappa:4000`; the bouncer container does NOT bundle the frontend.

---

### 2026-04-26 — Phase 2 close: `password_encrypted` redact:true is post-load symmetry

Both the Cloak column `password_encrypted` AND the virtual `:password` field carry `redact: true`; dropping either leaks plaintext in a different lifecycle phase. Cloak's `:load` callback decrypts on fetch — AFTER load, `password_encrypted` holds the CLEARTEXT in memory (and `:password` is nil, being input-only); BEFORE load (changeset shape), `:password` holds the plaintext. The original 2f code missed the encrypted-column half; review I3 caught that `IO.inspect(credential)` after a fetch printed the cleartext.

**Apply:** any Cloak-encrypted column whose load-decrypted value is sensitive carries `redact: true` on the encrypted column itself, not just the virtual input field. Redaction is symmetric with the field's lifecycle, not with its name.

---

### 2026-04-26 — Phase 3 wrap: WS `check_origin` is the defense-in-depth on bearer-in-querystring

The Channels WS connect carries the bearer as `?token=…`; `check_origin` is the second line — Phoenix validates the handshake's `Origin` header against an allowlist BEFORE bearer auth runs. Phase 3 shipped without overriding it, so prod inherited Phoenix's default ("match the endpoint URL host") = localhost — **every real WS connect from `http://grappa.bad.ass` was rejected** until `config/runtime.exs`'s prod block read `PHX_HOST` into both `url:` and `check_origin:`.

**Two layers, both load-bearing:** (1) bearer-in-querystring authn in `UserSocket.connect/3` rejects unknown/expired/revoked tokens; (2) `check_origin` rejects foreign-origin handshakes before the bearer is even read — defense-in-depth against XSS-chain-exfil shapes.

**Apply:**

- Any deployment under a new hostname MUST set `PHX_HOST` in `.env`.
- The `//host` scheme-relative form covers both http + https — keep the form across TLS migration.
- A future feature needing a different host (e.g. a login-free public-status endpoint) lands as a separate Phoenix.Endpoint, not as a relaxation here.
- `filter_parameters` includes `token` AND nginx suppresses `access_log` for `/socket`. Both mandatory; either alone leaves the bearer in a different log file.

---

## Open design questions

Tracked here until resolved in the README or an issue.

- ~~**Client framework:** Svelte vs SolidJS vs plain lit-html. Decision deferred to Phase 3 (client walking skeleton). Criteria: PWA shell ergonomics, service-worker story, bundle size budget (≤200 KB gzip target before optional Vosk/piper drop-ins). Note: any choice integrates with `phoenix.js` (3KB, framework-agnostic) for the Channels client.~~ **Resolved 2026-04-26:** SolidJS 1.9 + TypeScript 6 + Vite 8 + Bun 1.3 + Biome 2.4 + `phoenix.js` 1.8. See dedicated DESIGN_NOTES entry above.
- **KV vs sqlite for scrollback:** sqlite via `ecto_sqlite3` is the chosen default. The pagination-heavy access pattern + per-user row counts + the need for indexed lookup by (channel, server-time) all favour SQL. Revisit only if the sqlite file turns out to be the bottleneck.
- ~~**Session token format:** `Phoenix.Token` short-lived access + long-lived refresh, or single long-lived + revocation list. Phase 2 concern.~~ **Resolved 2026-04-25:** opaque UUID session ID + sliding 7d idle expiry + revocation table. See dedicated DESIGN_NOTES entry above.
- **How to expose multi-network per user in the UI** without descending into tree-view hell. Phase 3 concern.
- **Coverage floor:** start CI at 80%; ratchet up each major release. No exclusion lists — if a file is hard to test, the design needs fixing, not the gate.

---

## What's *not* in this document (on purpose)

- Anything that was decided inside a private channel and hasn't been published elsewhere. The repo is public; private crew chatter stays private.
- Implementation scheduling ("I'll do X next week") — that belongs on the issue tracker, not in-repo.
- Anything that belongs in `CONTRIBUTING.md` or a future issue template — to be added when the project moves past spec-only.
<!-- entry e2e-stacks-2026-12-17 -->

---

## 2026-12-17 — the e2e on N stacks at once (`integration.sh --stacks N`)

**Decision (vjt, in session: "dovremmo avere n testnet … misura se ci stanno
3 stack", then "3 stacks is fine").** The local e2e runs as N Playwright
shards on N complete stacks sharing ONE docker daemon, instead of one stack
for about 100 minutes. `workers: 1` stays: inside a stack the specs share
one testnet and one seed, and nothing about that changed. CI is untouched:
one shard per job.

**What made two stacks collide, and the fix for each:**
- A pinned project name (`name: grappa-e2e`): now `COMPOSE_PROJECT_NAME`.
- Twelve pinned `container_name`s: our 8 are gone; the testnet's 4 are
  reset from our compose.
- The testnet's literal `172.30.x` subnets and static IPs. These could not
  just be dropped, because they are load-bearing: bahamut's C/N host fields
  and leaf6's `HUB_IP` take bare IPs. azzurra-testnet now reads
  `TESTNET_NET`/`TESTNET_NET6`, with the old plan as the default.
- Shared host directories: grappa's runtime and the cic bundle moved under
  `E2E_STATE_DIR`, Playwright's output under `E2E_OUT_DIR`.

`e2e_stack_env` (`scripts/_lib.sh`) derives all of these from `E2E_STACK`.
Unset, it reproduces the single stack byte for byte.

**The bring-ups take turns under a flock; the runs overlap.** Every stack
binds the same repo as `/app`, and while booting it writes `_build` (the
seeder's `mix` run) and `cicchetto/node_modules` (`bun install`). Concurrent
boots would race on both. The test phase writes neither, so it runs in
parallel. Serialising only the boot costs a few minutes on the last stack
and keeps one `_build`, so N stacks do not mean N cold compiles.

**`e2e_stack_env` creates the Playwright output directories itself.** On
the joker build VM the repo sits on a virtiofs share whose daemon runs as
uid 1000. A bind source that docker must create gets chowned to root, the
chown is refused, and on 2026-12-17 the first full e2e in the VM died on
`playwright-report` before running a single spec.

**Measured, 2026-12-17, joker VM (8 vCPU, 8 GiB plus 16 GiB swap), 3
stacks, whole suite:**
- Wall clock: 38.3 minutes. The shards took 38.3, 31.1 and 29.9 minutes,
  and the first one waits for no boot.
- Result: 1168 of 1170 green and 1 skipped.
- The one red was `issue2430-interop-bot`, a flake that already existed.
  It reproduces on the unchanged single stack: 1 in 4 with
  `--repeat-each`, always the first run after boot. Filed as issue 2762.
- Peak memory: 6.5 GiB used, 1.5 GiB minimum still available, 1.3 GiB of
  swap touched.
- Load: about 10 on 8 vCPU.

The same VM ran a single stack at about 7 specs a minute, which puts the
whole suite near 100 minutes. vjt: "3 stacks is fine".
<!-- entry #2755 -->

---

## 2026-12-17 — #2755: a settings change that depends on the old value is a verb

**The rule.** A `Grappa.UserSettings` setter whose new value depends on the
stored one takes a VERB (add, remove, increment) and derives that value inside
the function `update_data/2` runs, from the `data` the function receives. It
is never a whole-value write fed by a separate read. A setter whose value
stands on its own (`put_upload_ttl_seconds/2`) stays a plain setter.

**Why `update_data/2` alone was not enough.** #1375 put the blob's read and
write in one `BEGIN IMMEDIATE`, which protects two writers of DIFFERENT keys.
Two writers of the SAME key were still exposed whenever the caller read the
list with `get_*`, computed the next one, and stored it whole: the read was
outside the transaction, one layer up. The second write dropped the first's
element and both writers got `{:ok, _}`.

**Where it was**, each shown by an interleave test that is red on the old code
(`user_settings_concurrency_test.exs`, and `ignores_controller_live_test.exs`
for the last one):
- the highlight watchlist, `/watch add` and `/watch del`, which is what the
  issue reported;
- `add_ignore/5` and `remove_ignore/5`;
- `put_notification_prefs/2`, when an old cic bundle omits `muted_targets` or
  `notification_sound`. An omitted key means "leave the stored one", and the
  stored one was read before the transaction;
- the live session's copy of the ignore list, one step AFTER the write. Each
  request handed its own resulting list to the session once it had committed,
  so the request that committed first could reach the session last. Both
  entries were stored, both requests answered 201, and the delivery filter
  kept the older list until the next ignore change or restart.

**What changed shape.**
- `set_highlight_patterns/2` is deleted. It had no production caller left, and
  it is the whole-list setter that made the race possible.
- What a pattern is on its own (non-empty, byte cap) is refused before any
  query. The entry cap needs the stored list, so it is checked in the
  transaction and nowhere else.
- A refusal inside the function is `Repo.rollback/1` with a plain reason
  (`:not_found`, `:list_full`, `{:unchanged, list}`, a changeset). Dialyzer
  follows such an atom as long as the `@spec`s of `update_data/2` and
  `write_transaction/1` name it. The earlier belief that it cannot had put
  `"not_found"` inside a marker changeset.
- `Session.ignores_changed/2` says THAT the list changed and no longer carries
  it. The session reads the stored list again, with the same `ignores_for/2`
  as `init/1`. Each call arrives after its own commit, so the last one to run
  sees every commit before it, in whatever order they arrive.

**Accepted cost.** Deciding inside the transaction means taking the write lock
first, also for a change that turns out to be none: a `/watch del` miss, a
repeated `/ignore`, an `/unignore` of an absent mask. These used to be plain
reads. Under write contention they can now answer `db_unavailable`
(`save_failed` on the channel) where they used to answer the miss. They are
typed by hand, one at a time. `Vhosts.record_client_source/2` keeps its check
OUTSIDE the transaction for the opposite reason (issue 2004): it runs on every
connect, and its value does not depend on the stored one.

**Not cured: the same race across the network (issue 2764).** Seven cic
writers build a whole value from a copy they read earlier and PUT it back, and
no transaction here can see it: the read is in the browser. A change made on
another device in between is lost. The window is the age of that copy:
- `/alias` (`aliasList.ts`), the mute picker and `/beep`
  (`notificationPrefs.ts`) GET just before they PUT, so the two devices have
  to act at the same moment;
- the notification controls of the settings drawer (`SettingsDrawer.tsx`)
  write over the copy from the drawer's mount or the last user-topic join;
- the display prefs, per-channel presence pins included (`displayPrefs.ts`),
  write over local signals, with one server read per login;
- the vhost selection (`VhostSettingsPage.tsx`) writes over the view loaded
  when the drawer mounted;
- the day/night theme pair (`customTheme.ts`, `ThemeGallery.tsx`) writes over
  the pair read at login.

For the last four that copy can be hours old: mute a channel on the phone,
toggle any notification checkbox on a desktop open since the morning, and the
mute is gone. No server event refreshes these copies. The cure is the same rule
at the REST door, an endpoint per entry, or an event that announces the change.
<!-- entry #2744 -->

---

## 2026-12-17 — #2744: a typed JOIN waits for the +r, 3 s at most, and a PART is written only where we are

#347 defers the join plan at 001 for a session that expects an identify, and
releases it on the `+r` echo, a 401 for NickServ, or the ceiling (#2380).
#2728's gate asks one question, "registered?", and inside the defer the
answer is yes — so the door wrote a JOIN straight out while the boot set
waited. A +R channel answered it with 477, ChanServ did not op an
unidentified user, and a JOIN of a boot channel went out twice: once from
the door, once from the plan.

- **`link_phase/1` — `:no_client | :unregistered | :deferring | :ready`.**
  Derived from guards, never stored: `registered/1` (#2728) and
  `deferring/1`, which is "the defer timer is a ref". The timer IS the fact
  "registered, the plan has not fired", so no new key says it twice. It
  arrives with its first two readers, the JOIN door and the PART cast; the
  gate head keeps asking `registered/1`, which is the same derivation.
- **JOIN is `:held` until `:ready`, inside the defer for 3 s at most.**
  `join_channels/3` writes in `:ready` and queues in the other three, so a
  JOIN accepted inside the defer rides the plan exactly like one accepted
  before 001, and `join_plan/1`'s dedup against the boot set leaves one line
  for a channel in both. The hold's log line names the phase it observed
  (`why_plan_unfired/1`). The 3 s are the section below.
- **The defer is armed for every session that expects an identify, EMPTY
  plan included.** It used to be armed only for a non-empty plan, which left
  the commonest credential at the REST door — the invite link, empty boot
  set, one channel joined after the connect — with no defer at all, and so
  nothing for its JOIN to wait in; holding through `:deferring` alone would
  not have reached it. The price is one timer per such connect. An empty
  plan's release logs at `info` (`+r defer ended with no JOIN waiting:
  <signal>`): the two warnings name JOINs that went out unidentified, and an
  empty plan sent none.
- **PART is `:local_first`, and the line follows where the ircd can have
  us.** `part_on_wire?/3`: always in `:ready` (a JOIN may be in flight, and
  the ircd takes the two in order); in `:deferring` for a channel that was in
  `members` before this PART's local cleanup (a forced join — SAJOIN, a
  services auto-join — or a JOIN the door released), and for one whose
  released JOIN has no answer yet (`in_flight_joins`); before 001 never.
  Anywhere else the line earned 442 ERR_NOTONCHANNEL.
- **A JOIN is in flight from the moment its line is written.** The hold used
  to record the entry too, and the PART rule had to guess from the queue
  whether it was true. It guessed wrong twice, both measured: a second PART
  of a held JOIN went on the wire (442), and a PART after a released JOIN was
  lost when the same JOIN was held again, so the echo put the subject in the
  channel they had just left. The hold now opens the `:pending` window and
  nothing else (`open_pending_window/2`). A join-failure numeric that arrives
  while the JOIN is held answers some other line, such as a raw JOIN, and is
  routed as an uncorrelated one (#1345).
- **Two tests were inverted, not weakened.** The #2703 and #2721 tests
  "a PART during the +r defer …" waited for `PART #gone` on the wire, for a
  channel nothing had joined; they now refute it and say why. What they
  exist for — the PART cancels the held JOIN and the boot set's copy — is
  the local half, and both still assert it.

### The ceiling on a held JOIN, and what it costs

The first form of this change held a typed JOIN for as long as the boot set,
up to the 60 s of #2380. vjt refused that trade (2026-12-17, in session,
relayed by the orchestrator): "no ma che aspettare se non arriva in boh 2 o
3s droppa". What is dropped is the wait, not the JOIN.

- **`@held_join_ceiling_ms`, 3 000.** Counted from the JOIN, or from 001 for
  one held from before it: until 001 there is no `+r` to wait for. At the
  ceiling `release_held_joins/2` writes that JOIN, unidentified, and warns
  (`held JOIN released unidentified: no identity within 3000 ms`). A 401 for
  NickServ, the `+r` and the boot set's own ceiling still release it earlier.
- **A JOIN held from before 001 is covered too.** It sits in the same queue,
  and since #2703 it could wait the same 60 s: it is the invite link's JOIN.
- **The boot set keeps its 60 s (#2380).** Nobody is looking at a boot JOIN.
- **No timer ref is kept.** The message carries `{channel, key}` and releases
  only an entry the queue still holds as it was, so after a PART, the plan, or
  a re-issue with another key it finds nothing to release. The same JOIN typed
  again goes out at the first one's ceiling, with or without a PART in
  between (measured: JOIN, PART at 700 ms, same JOIN, out 300 ms later on a
  1 000 ms ceiling). The wait can only get shorter, so no ref is worth it.
- **A boot channel typed inside the defer and released at the ceiling is
  JOINed again when the plan fires.** Deliberate: if a +R channel refused the
  first one with 477, the second, at the `+r`, is the identified retry, and
  `record_in_flight_join/2` leaves a `:joined` window alone.

| what the network does after the IDENTIFY | before this entry | held to the 60 s ceiling | now |
|---|---|---|---|
| `+r` 70 ms after the JOIN | at once, unidentified | at the `+r`, identified | 72–74 ms, identified |
| right password, `+r` later than 3 s (29 s in the field, #2380) | at once, unidentified | at the `+r`, identified | 3 s, **unidentified** |
| no `+r`: wrong password, unregistered nick | 43 ms | 59 926 ms | 3 001–3 002 ms |

The middle row is the price: that JOIN gets what it got before this entry, a
477 from a +R channel and no op from ChanServ, 3 s later. The 43 ms and the
59 926 ms are the reviewer's, on another host; the last column was measured
here, three runs each, production ceilings, on the in-process fake ircd.

Two cases the table does not show:

- **Welcomed on the fallback nick** (`vjt_` after a 433). The built-in
  IDENTIFY names no nick, so it is held until the configured one is back
  (#2380, #2392): GhostRecovery has 8 s for that, and the #2253 reclaim fires
  at 12 s. The 3 s count from 001 all the same. A nick that takes longer than
  that to come back means the JOIN goes out on the fallback nick, before the
  IDENTIFY itself. Measured: `JOIN #late` on `grappa-test_` with the IDENTIFY
  still held.
- **A boot channel typed with a key** and refused with 477. The retry at the
  `+r` is the boot set's copy, which never carries a key: `JOIN #control k3y`,
  then `JOIN #control`. A +k channel answers that one with 475, the numeric
  for which #116 asks ChanServ for an invite. The door behaved the same way
  before this entry.

### Residue, stated

A raw line bypasses the hold: a perform-list `JOIN` (run at 001) or a
`/quote JOIN` inside the defer goes out at once, because the hold belongs to
the JOIN verb and a raw line is the operator's own wire. A PART of such a
channel before its echo lands stays local; the echo then brings the window
back, and a second PART leaves it.

### Deploy

HOT: `Preflight`, substrate `jail`, from `origin/main`. The ceiling is a
module attribute and not a state key. A first form had the key
(`held_join_ceiling_ms`, injectable from the plan like `autojoin_defer_ms`)
and was COLD for it (`state_shape`), alone among the changes waiting to ship,
although only the tests ever set it. So a test that needs the ceiling to have
passed sends its message, as the `:pending_auth_timeout` tests do, and one
test waits the real 3 s, which pins both places that arm it and the value.

A session that is running when the code is reloaded gains the new clause and
misses no key. A JOIN it was already holding has no timer, so that one waits
for the `+r` or the boot set's ceiling, as before.

The ratchet records `handle_info_clauses:Grappa.Session.Server` 69 → 70 for
the ceiling's message; `state_keys:Grappa.Session.Server` stays at 101.

### Measured

The hold and the PART, red first on PR2's head (`00dbeb4ed`), the #347
describe in `server_test.exs`: 14 tests, 5 red, as predicted — the JOIN
between 001 and `+r` with a boot set and with an empty one (written at once),
the boot channel JOINed inside the defer (written twice), and the two
inverted PART tests (`PART #gone` written). The forced-join PART was green
before and after. Split by commit, the two inverted PART tests are red again
on the JOIN commit and green on the PART one.

The ceiling, red first on the form without it: 6 of its 7 tests red (the
seventh, a PART cancelling a held JOIN, was already true and is covered by a
mutant). Those tests shortened the ceiling through the state key; when the key
went they were rewritten, and the mutants were run again on the rewritten
ones: the value, the arm at 001, the arm at the hold, the key match, the
discard, the in-flight entry and the PART rule are each red on a named test.
The two in-flight tests are red on the commit before theirs.
<!-- entry #2738 -->

---

## 2026-12-17 — #2738: a push the server never answers settles, one deadline after it is sent (PR-A, the push door)

Written 2026-11-25; revised on the date above, after review and before merge.

**The defect.** phoenix.js (1.8.16, the pin) ends a push that gets no reply
ONLY by firing its `"timeout"` hooks. The reply listener and the push's own
timer are its two exits, and a socket error resets the JOIN push, never an
in-flight one (`push.js:104-112`, `channel.js:55-60`). 26 of cic's 30
promise-returning push helpers registered no `"timeout"` hook, so a push with
no answer (a half-open socket, a stalled channel process) returned a promise
that could never settle. compose.ts awaits these verbs at the head of the #904
outbox, so the window's composer stayed busy until a reload: the next Enter
parked, the one after was refused, and the textarea went readOnly. The issue
named 10 of the 26. `pushUserChannelVerb` alone carried 22, including the 11
read-query verbs.

**Measured RED before the cure, not argued.** `pushReplyDeadline.test.ts` runs
the real phoenix against a fake WebSocket that answers the join and the
heartbeat and drops everything else.
- 26 helpers were still pending past the deadline.
- The four that had a timeout arm (`resolveUserhost`, `watchlist` ×3) rejected
  an untyped `Error("timeout")` at phoenix's default 10 s.
- The e2e (`issue2738-push-no-reply-releases-composer.spec.ts`, a route that
  swallows `raw` frames) found no error banner 30 s after `/quote VERSION`.

**The cure: one door per kind.**
- `pushWithReply<T>` is every push owed an answer. It resolves on `ok`, rejects
  `ChannelPushError` on `error`, `NoReply` when the frame went out and nothing
  came back, and `NotConnected` when it never went out. The deadline is
  phoenix's own per-push timer (`channel.push(event, payload,
  REPLY_DEADLINE_MS)`), so there is no second timer to keep in step.
- `pushFireAndForget` is the named few nobody awaits: `client_closing`,
  `open_query_window` and `close_query_window`.
- All 31 helpers are one-liners now. `pushUserChannelVerb` and the 8
  hand-rolled promise bodies are deleted, and `socket.ts` is +130 −150.
- `visibility` moved onto `pushWithReply`. Its ok-ack feeds the e2e seam
  `__visibilityAck`, and a missing ack is now logged, not silent. So the guard
  has no exception.
- **Totality:** `pushDoorTotality.test.ts` fails if any `.push(` in
  `lib/socket.ts` lies outside the two doors (14 strays before).
  `pushReplyDeadline.test.ts` reads from the source which top-level
  declarations name which door, and fails if one is not in that door's list. It
  keyed on export NAMES at first (`push*`), which left `reportVisibility` and
  `notifyClientClosing` outside the question, then on `function` alone, which
  credited an arrow helper to the function above it.
- **Scope of that guard, stated:** it reads `socket.ts` only. A `Channel`
  handed out by `joinUser`/`joinChannel` and pushed on elsewhere is not seen,
  and there is none today. Within `socket.ts`, a declaration starts at an
  unindented line that opens with a word character (`^(?=\w)`), so a
  column-0 statement that opens with `(`, `[` or a quote is credited to the
  declaration above it. `^(?=\S)` would see it, but a multi-line signature
  closes with `)` at column 0 and its body would become "(module scope)"
  (measured: with `\S`, nine helpers land there and the classification test
  goes red). `socket.ts` has no such statement today.

**The deadline counts from the SEND, not from the call.** `Push.send()` re-arms
the timer (`push.js:33-36`, `:98-99`). With the link up that changes nothing.
A push made while the link is down is buffered with its timer running, and has
two ends, both pinned on the real phoenix:
- The link stays down for the whole deadline. phoenix drops the push and never
  sends it, so the outcome is KNOWN and the rejection is `NotConnected`. This
  reads `Push.sent`, which phoenix neither documents nor types, so the check is
  `=== false`: a release that drops the field degrades to `NoReply`
  ("unknown"), never to a false "not sent".
- A rejoin sends it at time t, before the deadline. It then gets a full
  deadline from t and ends in `NoReply`. Measured: call at 0, link back at
  15 s, still pending past 20 s, rejected at 35 s. The worst wait a caller can
  see is therefore just under two deadlines.
Accepted over a timer anchored at the call (orch's ruling), which would have
to fire phoenix's private `trigger("timeout")` to keep the buffered frame from
going out after the composer had handed the line back.

**`banlist` is owed an answer.** It was filed as fire-and-forget because its
rows come back as numerics. Its refusals do not: `unsupported_list_mode`,
`invalid_channel`, `no_session` and `rate_limited` send no numeric and no
`banlist_bundle`, and the push reply is their only trace. Dropped, `/banlist`
reported success and the modal said "Loading…" forever. Now the refusal is
shown in the modal, where the rows would have been.
- **The modal makes the query, not the command.** `BanlistModal` asks for the
  list of every target it is given: an open, a mode switch, a reopening. The
  three command spellings (`/banlist`, `/mode #chan +b`, `/mode +b`) only open
  it. An earlier cut of this PR had a second door: the command sent the opening
  query, waited, and closed the modal on a refusal. Review measured the cost.
  With the first reply lost, the operator pressed Refresh, the rows came, and
  then the first query's deadline closed the modal under the mask being typed.
  "Close only if no rows came since" was the other cure on offer, and it still
  closes on a Refresh whose answer is on its way.
- **Which refusal counts.** Only the latest query's, and the error goes when a
  new query starts. A `NoReply` also goes when rows for this list arrive: it
  means "unknown", and the rows are the answer. A refusal the server sent stays.
  What an add or a remove ended in is a separate line, so the re-query after one
  edit cannot wipe the refusal of another.
- **The price:** a refused `/banlist` line is not handed back to the composer
  (D2 is about lines whose retry is retyping them; here it is Refresh), and a
  refusal that comes after the modal was closed or moved is not shown. The query
  is a read, so nothing happened upstream that the operator has to know of. In
  return the composer no longer waits for a modal's answer.
- **The modal still opens before the answer,** with no `await` ahead of it.
  Opening it on the ok would move the mount out of the tap that sent the
  command, and that mount is the premise of issue 1831's e2e: by reading, not by
  a run, the spec could then no longer tell its cure from its absence. A unit
  test pins that the modal opens first.

**The failure union's new members live in `lib/transportFailure.ts`, not
`api.ts`.** The server-answered members (`ApiError`, `ChannelPushError`) are
decoded from an envelope. These two are produced by the transport. The
practical reason is measured: 64 test files mock `lib/api` with a factory, and
every mock that reaches an `instanceof` would need a hand-copied stub of each
class.

**Rulings, orch-ruled on w1's phase 1 and declared here so vjt can overturn
them:**
- **D1:** ONE `REPLY_DEADLINE_MS` (20 s) for both doors, ABOVE the Repo
  caller deadline: the `timeout:` rung in `config/runtime.exs`, which is the
  SSOT and is deliberately not restated. A client deadline below the server's
  declares "no answer" for a request the server is about to answer or has
  committed. phoenix's 10 s did exactly that to `watchlist`, which writes the
  DB inside the channel process. The price is that a dead link shows its error
  after 20 s, not 10.
  - **The claim is per Repo call, not a total.** The rung bounds one call;
    DBConnection arms its deadline once, at checkout, so a whole transaction
    is one call (read, not measured: `start_deadline/5` in
    `db_connection/holder.ex`, 2.10.2). A verb making two calls in
    sequence can spend two rungs. `watchlist` add/del did: they read the list
    with one call and wrote it with another, so they could still commit after
    the client had said `NoReply` (review F3). Issue 2755 is the cure: the
    read moved inside the write transaction, and each is one call now. That
    call runs under `Repo.BusyRetry`, which may re-attempt it within its own
    budget, and that ride-out is one more reason this is not stated as a
    total.
- **D2:** a `NoReply` line is handed back like any failure. The copy says "it
  may still have gone through", because the outcome is unknown: lost on the
  way, executed with the reply lost, or answered late (the timeout unbinds the
  reply listener). Least surprise: never lose typed text. If it did go through,
  the echo arrives before a retype. A `NotConnected` line is handed back too,
  and its copy says nothing was sent.
- **D3** (`redirect: "manual"` on every API request) belongs to PR-B.
- **D4:** only the new members and their `friendlyError` arms ride here. The
  `actionFailures` queue, the global `unhandledrejection` listener and the
  join sink stay in #2726.
- **D5:** `open_query_window` / `close_query_window` are named fire-and-forget.
  Whether their reply gets a listener is #2741's call.

**Sinks.** ModeModal (×3) and UmodeModal toggled with `void push…()`, so a
refusal was an unhandled rejection, and after this cure every dead link would
be one too (N5). They now ride `runOpsVerb`, the existing detached-verb toast
("Mode +s: …", "User mode +i: …"). TopicBar's clear path needs no change: its
catch already releases `saving` once the promise settles. Its `postTopic` path
is REST, which is PR-B.

**Not in this PR (PR-B / PR-C):** the REST door. That is `request()`, its
deadline, `NetworkFailure`, the 157 `fetch` sites, and the plain PRIVMSG send
(`api.sendMessage`), which locks the composer the same way when its POST
stalls. HomePane's swallowed `/links` / `/recover` catches stay with #2726.
<!-- entry #362-s0 -->

---

## 2026-12-23 — #362, slice 0: the texts of cic come from a catalogue, and the page waits for its language

**What there is now.** `lib/i18n.ts` gives a text by key, with `t` for a string
and `rich` for components inside a sentence. English is TypeScript
(`src/locales/en/`), so a wrong key or a wrong hole does not compile. The other
languages are `.po` files, compiled by a Vite plugin, one chunk each. Plurals
and numbers come from `Intl`. There is no library. The login, the install page
and the connecting messages are translated; the other screens follow, a slice
at a time.

**The module awaits its language at the top level.** A constant in any module
may then hold a text (`CONNECTING_MESSAGES` is one), and no page starts in
English and changes. The language of a page is fixed: another language is
another start of the page. What it costs:

- English is in the main chunk and awaits nothing.
- Another language delays the first paint of a first visit by the download of
  its chunk: 1,391 bytes gzip for the 41 Italian texts of this slice. It grows
  with the catalogue. **There is no timeout, on purpose**: a page that gives up
  waiting is a page in two languages. A chunk that FAILS gives an English page,
  with `lang="en"` and a warning in the console.
- What `main.tsx` registers at module scope waits too. By reading, not by a run:
  Chrome fires `beforeinstallprompt` once, and `load` does not wait for a
  top-level `await`, so on a slow network a language other than English can miss
  the event and show the install page without its button. Nobody can meet it
  while English is the only automatic language. **It has to be settled before a
  language enters `COMPLETE`.**
- The main chunk goes from 300.00 to 300.99 kB gzip, as Vite prints it.
- vitest cannot show the order in which built files run, so `i18nBuild.test.ts`
  builds a real bundle and runs it. Without the `await` it is red.

**`auto` gives a language only when its catalogue is complete.** The list is
`COMPLETE` in `lib/i18n.ts`, and today it is English alone: an Italian browser
sees no change until Italian is finished. A language stored under
`cicchetto.language` wins, and nothing writes that key yet.

**The build refuses what would show wrong, and only counts what is not done.**
Other holes than the English, a wrong number of plural forms, a duplicate key
or an unreadable file stop it. A text that is missing, fuzzy or made from an
English that has changed since is listed in the build output and shown in
English. So a new English text never blocks anybody, and for the same reason no
test asks that `it.po` be complete.

**Three nets hold the line on new texts in the code.**

1. biome's `noJsxLiterals`, for the text between two tags. The files not done
   yet are the last override of `biome.json` (74), and that list only shrinks.
2. The stage "raw texts" of `run check`: the text between two tags again, since
   biome says nothing about the files on its list, plus readable attributes and
   strings of two words or more. All are pinned per file (2,165 in 190 files).
   The pins hold technical strings too. The slice that opens a file sorts them
   out.
3. A pseudo-language in the browser, for what no rule can see: a single word in
   code. The spec answers the request for the Italian chunk with English in
   which no letter is plain and each word is 40 % longer. Nothing of it is in
   the client. When the request is not caught, real Italian shows and the spec
   is red.

**The service worker cannot import this module.** It is a separate build
without the plugin, and the import fails it on the `.po`. The texts of the
notifications need another way in, in their own slice.
<!-- entry #2774 -->

---

## 2026-12-23 — #2774: the install page gives steps, and no arrow

iOS 27 removed the button that the arrow of issue 259 pointed at. The page now
gives steps, and the arrow is gone with its texts and its CSS.

**The first step on an iPhone is one for everybody, with three icons.** The first
tap is a menu with three lines, three dots or Share. It depends on the version of
iOS and on a layout chosen in Settings, and a page can read neither: iOS 27 still
says `OS 18_7` in its user agent (issue 2190). So the page shows the three icons
and the user finds the one on the phone. A guess would point at the wrong
control again at the next change by Apple.

**Which browser gets what**, in this order: a captured `beforeinstallprompt`
gives the button and nothing else; iOS and iPadOS, in any browser, give the three
steps (`isIos()`, which knows that an iPad says it is a Macintosh); Android gives
one line for Chrome, one for Firefox and one for the others, always all three;
the rest keeps its hint. The lines are also what is left after a refused prompt.
If Chrome fires a new event after the refusal, the button stays instead: the
used event is cleared before the answer, so the new one is not lost.

**The words in bold are keys of their own**, because they are Apple's, Google's
and Mozilla's: a translator copies them from the phone. "More" and "Install"
therefore exist once for each product that says them.

**The pictures are asides.** They are screenshots of an English iPhone, the same
in every language, so the sentence carries the local word and must stand alone:
`alt=""`, and the page is whole when none of them loads. Only a visitor who sees
the steps downloads them (60 kB). Two things keep it so: each file is over 4 kB,
under which Vite writes a file inside the script, and the precache patterns of
the service worker do not list `.webp`. A PNG would be precached.
`installPicturesBuild.test.ts` builds the real configuration and is red in both
cases.

**French, Spanish and German have their catalogue now**, because the steps are
wanted in five languages. They hold every text that the client has today, and
`COMPLETE` stays English alone: nobody gets them unless the language is stored.

**The tests say what the whole page is**, not that the old arrow is absent: title,
blurb, one thing, last button, with nothing drawn, painted by CSS or laid over
it. A test that looks for the arrow by its name stays green when a new one comes
under another name; that was tried, and it did.

Not proved here: the steps with the Bottom and Top layouts of Safari, on iOS 26
and on an iPad.
<!-- entry #362-s0b -->

---

## 2026-12-23 — #362-s0b: the language is a preference of the account

`language` is the ninth display preference: `auto`, or a language code. Protocol 69.
What the client does with it follows from one fact of slice 0: a page never
changes its language, another language is another start.

**It comes with the login.** Every login door answers through
`AuthJSON.login/1`, which carries the value next to `token` and `subject`. The
first design asked for the preferences before the session, with a limit of two
seconds: one more request at every login, and a limit that nobody could justify.
When the language is not the one of the page, the client writes the token to the
storage only and loads `/`. So the socket and the shell start once, on the new
page.

**What the old page held does not cross by itself.** A link that waits for the
login lived in the memory of the document, so `/login` now keeps the query and
the load takes it along. And a shared session that replaces somebody's makes them
leave first: the new page never sees the token change, so nothing would empty
the drafts that the tab stores for them.

**A reload is decided on the copy, never on the screen.** The page compares the
language that the copy in the browser leads to now with the one it led to at the
start, after the write. The language on the screen is the wrong thing to compare
with: when `it.po` does not load the page is in English and the copy says `it`,
so the page would ask for a reload at every start. And a browser that drops
every write never reloads, because the copy that it reads back has not changed.

**Another device is a notice, not a reload.** A half-written message in an
encrypted chat does not survive a reload. The notice comes when the preferences
are read, at the start of the page: the server announces nothing to a page that
is open.

**A choice that did not reach the server has a mark of its own.** The mark that
the other preferences share means "send the whole map". With it, a lost change
of the time format would also send the language of this browser, over one chosen
since on another device. So the map carries the language only while that mark is
set, and a `PUT` without the key keeps the stored value. That rule also covers
an old client on another device, whose map has no such key.

**The set of codes is open on the server.** The client with a new language may
be deployed before the server, and one refused code refuses the whole map. The
server checks shape and length; the client reads a code it does not have as
`auto`.

**The row in the settings exists only when `COMPLETE` has two languages.**
Today a choice of Italian would reload the page and change nothing in it: the
screens already translated all come before the session. This narrows the issue,
which lets a person choose an incomplete language by hand.

**After a logout the login page keeps its language until the next start.** The
copy goes back to `auto` at once, so the next person gets their own language at
their login, or the browser's. A reload at the logout would lose the reason of a
disconnection for flooding, which is only in memory.

**The page does not wait for its texts without an end.** A request for the
Italian file that never answered left an empty page and no way out, as in #717.
The wait now has the limit of every other request of the start,
`BOOT_FETCH_TIMEOUT_MS`. Past it the page is in English, as when the file does
not load, and texts that come later change nothing. The choice stays stored for
the next start. The constant has its own file, since `i18n.ts` cannot import a
module that may one day have a text: that would be a cycle around an `await`.

**For slice 5:** a required field left empty shows the browser's own message, in
the browser's language. On the login page that is the language of the page. In
the settings, with a language chosen by hand, it can be another one.

**Settled from slice 0:** the listener for `beforeinstallprompt` is now the
first import of `main.tsx`, in a module that waits for nothing. A browser test
that holds the Italian texts back loses the event with the old order.
<!-- entry #2778 -->

---

## 2026-12-23 — #2778: the login page in a browser always offers "Install app"

"Continue from browser" is stored for good, and it was the only gate of the
install page: whoever pressed it once never saw the steps of #2774. The choice
still stops the page from coming by itself, and the first visit did not change.
What is new is a second door, a button on `/login`, there in every browser tab
and never in the installed app.

**One page, two doors.** `lib/installPage.ts` holds whether the page is open,
and `main.tsx` still mounts it, beside the router. The login stays mounted under
it, so what was typed, the advanced fields and a captcha are as they were. A
second copy inside the login was the alternative: on a first visit the button
can be reached with the keyboard under the page, and there would have been two
pages, one over the other.

**The page takes the focus when it opens, and gives it back to the button.** On
an iPhone `lib/keepKeyboard.ts` keeps the focus in a field when a button is
tapped, so the keyboard would have stayed up over the steps.

**The button is the last thing of the form**, after Connect and after an error,
so it cannot push either out of a low viewport, at any width and in any
language. The row of "Advanced" had room for it in English; a longer language
would have wrapped there, above Connect.

**The form of the second factor has no button.** That step is short-lived, and
the installed app starts its login from the beginning; "Back" leads to the form
that has it. The captcha and the recovery code are in that form already.

**The event of Chrome is good for one use, and nothing new was needed for it.**
The page reads `window.__cicInstallPrompt` each time it mounts, a used event is
cleared before its answer, and `lib/installPrompt.ts` keeps one that comes while
the page is closed. With no event the page shows the steps by hand.
<!-- entry #2775 -->

---

## 2026-12-23 — #2775: a busy database can no longer break the connection state

The write of `connection_state` was a bare `Repo.update!`. Another writer
holding the lock past `busy_timeout` made it raise, after the session had
already been started or stopped. `Networks.transition/3` now goes through
`Repo.BusyRetry`, and past the retry budget the answer is
`{:error, :db_unavailable}`: a 503 for a person, a warning that says what was
not written where nobody asked.

**The error means "the row does not say it".** After a spent budget the row is
read back, and when it already holds the wanted state, reason and (for a
disconnect) away, the answer is ok. Two cases need it. A `:connection_closed`
fault loses only the answer: the row was written. And of two connects at once,
one can win while the other fails. Without the read-back the failed connect
would stop a good session behind a `connected` row, the wedge of #2474. The
time of the change is not compared: another winner has another time, and the
row is right.

**What each door leaves behind after the error:**

- connect: the context stops the session, not the doors, because every door
  spawns first. Row down, no session, the next click works.
- disconnect and the terminal failure: the session is stopped first, as before.
  Row up, no session. A second disconnect parks it; a reboot dials again.
- detach: nothing is marked, the network stays attached, the retry works.
- the two reports of the session (`:failing`, `:registered`): the first is
  written again at the next attempt. The second stays `failing` until the next
  001, or a disconnect and a connect.

**One case does not heal by repeating the same click.** An edit of the identity
or of the password whose restart is refused parks the row (`mark_parked/2`).
If that write fails too, the row says up with no session, and the same edit
again only saves. A disconnect, a connect or a reboot puts it right. Starting a
session from an edit was ruled out: an edit has never connected anybody.

**A disconnect clears the away in the same UPDATE as the park.** It was a second
write. That one never raised, but its error was logged as a harmless race, so
a network could be parked with the old away waiting for the next connect.

**Unbind has one function again.** `unbind_credential/2` had a twin that did the
same with a retry. The one left retries: the unbind of the admin console, the
rollback of an attach and the teardown of the browser tests (#2654) all go
through it. After the error the session is stopped and the row is as it was.

**The other writes behind a click got the same wrap:** the edits of a
credential, the bind, the create and the settings of a network. The writes that
a session makes by itself are left as they were. One of these edits runs inside
the visitor login, before the session exists: there a fresh visitor row that
cannot take its ident is purged, or it would hold the nick until its expiry.
<!-- entry #362-s1 -->

---

## 2026-12-23 — #362-s1: numbers, sizes, durations, lists and dates in the language of the page

**`Intl.DurationFormat` is not used, and there is no polyfill.** It needs Chrome
129, Firefox 136 or Safari 16.4 (`mdn/browser-compat-data`,
`javascript/builtins/Intl/DurationFormat.json`, read 2026-12-23). We name no
list of browsers in the docs, so the build decides: `target: "es2022"`, and for
the CSS the default of Vite 8.3.4, which is chrome111, edge111, firefox114,
safari16.4 and ios16.4. Chrome 111 to 128 and Firefox 114 to 135 are in there
without it. The keys `duration.*` of the catalogue do the same job, and a
translator can choose "min" over "m". `Intl.ListFormat` is older than all of
those browsers (Chrome 72, Firefox 78, Safari 14.1), so lists use it.

**The `Intl` objects live in `lib/i18n.ts`, and nowhere else.** The language of a
page never changes, so each of them exists once. `localeDateGuard.test.ts` holds
it. `dateFormat.ts` keeps `DateTimeFormat`, because a date also depends on the
browser.

**A number in a text has the separators of the language; digits given as a text
stay as they are.** English today writes "1023 KB", "1234d 0h" and "12345
channels" with no separator, and only the LUSERS card and one admin button write
"1,234". So the hole `{n}` takes `12345` or `"12345"`. Both choose the plural.

**A text without a translation takes its plural form by the English rule.** It
shows English forms, and it chose them by the rule of the page: a French page
would have written "0 unread message", because zero is singular in French.

**English lists use `en-GB`.** `en` writes "a, b, and c", our texts have no comma
there. Lists joined with a bare ", " stay: they are values, not sentences.

**The words of a day label are in the language of the page, their order comes
from the browser.** Until now both came from the browser, so an Italian browser
read "lunedì 21 settembre" in an English page. Now it reads "Monday 21
September". When the two languages are the same, the locale of the browser is
used whole, as before. An English page in a browser of another language takes
`en-GB` or `en-US`, by which of day and month that locale writes first: English
is the only one of our languages with two orders. Dates in digits have no
language and did not change.

**Three forms of a duration stay, because English may not change:** "1h 0m" for
people, "1h0m" in the column of the ended sessions, and the exact one of the
session log, with milliseconds and without a zero. They are three functions in
one file.

**The LUSERS card no longer has a form for "servers but no clients".** Numeric
255 fills the two from one list, clients first, so it could not happen.
<!-- entry #362-s11 -->

---

## 2026-12-24 — #362-s11: the server sends a code beside its English, and never a translation

**Every sentence that the server writes keeps its English, byte for byte, and
gets a code and values beside it.** cicchetto writes the sentence in the language
of the page. A client that does not know the code (an old cic, shottino) shows
the English. The server has no catalogue and does not know who reads in what.

**A code is a string on the wire, not a closed union.** cic's generated schema
refuses a whole payload for a literal that it does not know, so a page that is open
would lose its networks for one new reason. The closed set lives in a type of the
server and in a table of cic, and an ExUnit test compares the two lists.

**File transfers use `meta.event`, because a new key `dcc` would be a cold
deploy.** Every key of `meta` has to be in the Logger list of `config.exs`, and
any change of config restarts the node. `:event` was in that list already.

**A reason has two columns of its own, `connection_state_code` and
`connection_state_detail`.** Cutting "k-line: " off the English would have made
the English a format. `transition/3` writes the three together, so a code never
outlives its reason, also when the row in hand is older than the session's last
write. One case is left: after a rollback the old code changes the reason and
leaves the code, and the next transition of the new code repairs it. Accepted. A
reason that the old code cleared shows nothing: cic looks at the reason before
the code. Rows from before have no code and show their English.

**What is not ours has no code:** what a person or an IRC server wrote, TLS
alerts, and reasons that come out of `inspect/1`.

**The service worker reads the language from a cache.** It cannot read
localStorage. The page leaves its language there at every start, and a change of
language is a new start. Before the first page, the worker takes the language of
the browser. A notification must always show: a missing text, an unknown event or
a read of more than a second gives the title and the body as they came.

**The `push.*` texts are compiled into the worker, the rest of the catalogue is
not.** A chunk fetched when a push arrives could fail when it is needed.

**No push payload is cut.** The longest IRC line with the longest names, event
and arguments included, fits in one record of 4096 bytes. A test holds it.
<!-- entry #362-s16 -->

---

## 2026-12-24 — #362: the listener of the install event is a script of its own

This corrects the end of the entry `#362-s0b`. The first import of `main.tsx`
does not run first: the order of the imports does not survive the split into
chunks. When `videoTranscode.ts`, a lazy module, got translated texts, the
bundler moved `i18n.ts` and its wait into a chunk that the main one shares with
it. A shared chunk runs before the main one, so the event was lost again.

`lib/installPrompt.ts` is now an entry of the build, with its own `<script>`
before the one of the application: scripts of type `module` run in the order of
the page. It is not inline, because the CSP refuses that.

**`strictExecutionOrder` of rolldown was the other way, and it is refused.** One
line, and the order was right. But it makes every module a function, and each one
awaits its imports. In a small build, two modules that import each other and
`i18n.ts` waited for each other without an end: an empty page and no error. The
client has no such cycle today, and the first one would have cost everybody the
page. It also added 57 kB of script.
<!-- entry #362-s17 -->

---

## 2026-12-24 — #362-s17: a browser gets its own language out of five

**`COMPLETE` holds English, German, Spanish, French and Italian.** `auto` follows
the browser, an unsupported language gets English, and the row in Settings →
General is always there: the condition that hid it is gone. This ends the epic.

**A release waits for the translations, a pull request never does.** The rule of
slice 0 stands: a new English text shows in English until it is translated, and no
test and no CI job is red for it. The first form of this slice had a test that kept
every language of the menu full, and it was taken out: it turned red every pull
request that changes a sentence. What is left is a command, `missing:locales`, with
the reader of the build. A release runs it before its tag. The price is that nothing
but that line of the runbook stops a release with English sentences in it.

**A broken file is another thing, and stops everybody.** A bare quotation mark in a
text gave a parser's message without the text, so the reader now names the line: the
person who meets it works in GitHub's editor and has only the log.

**What stays English, and why:**

- commands, names of IRC and codes of the server: they are what a person types or
  looks up;
- what a person, an IRC server or its services wrote: it is not ours;
- the sentences of the server for other clients, beside their codes (#362-s11), and
  the reasons that have no code;
- the prose of the credits, and the diagnostic tools that a developer opens.
  `EXCLUSIONS` in `raw-texts-core.ts` has each with its reason.

**The mode descriptions in Italian, French and Spanish belong to the services.** They
are the words of the help files, so a correction starts there.

**Six languages at most, one place free.** Dutch was added from an empty file, to
try the guide (`docs/TRANSLATING.md`), and not kept. It took the file, one word in
`COMPLETE` and one line in a test; Polish also needs its header by hand.

**The browser specs name their locale.** They read English, and the page now
follows the browser, so `playwright.config.ts` says `en-US`.
<!-- entry #2803 -->

---

## 2026-12-31 — #2803: an older page waits for the pane to be at rest

On iOS 27 one flick to the top of a window fetched page after page. The restore
of #1094 was written and lost, the pane was still at the top, and it asked again.

**Who loses the write, measured on the simulators with a real `UIScrollView`.**

- iOS 27: a `scrollTop` written while the pane coasts holds for one frame. Then the
  deceleration goes on along its own curve (offset 160, written 3220, then 119, 112,
  105). WebKit d390890aa stopped a write from interrupting the momentum.
- iOS 26: the same write ends the deceleration and stays, so a flick did not loop.
- Both: with the finger down, the next touch move puts the finger's position back
  (WebKit bug 310358). The loop was already there on iOS 26, for a slow drag.
- Scroll anchoring, new in Safari 27, is not the cause: with `overflow-anchor: none`
  the loop is the same.

| pages for one gesture | iOS 26.2 / 26.5 before | iOS 27.2 before | 27.2 after |
|---|---|---|---|
| flick, bare scroller | 1–2 | 10 | 1 |
| three flicks, bare scroller | 1–2 | 9 | 1 |
| finger held, bare scroller | 24–27 | 28 | 1 |
| flick, the real pane | 2, 2 (26.5) | 7, 6 | 1, 1 (26.5: 1, 1) |

**`loadMore` waits for the pane between the fetch and the prepend.** The pane
answers when no finger is on it and the scroll a finger began has ended
(`scrollend`). The write
then has nobody to fight, and the line being read stays where it is. No threshold,
no time-out, no test for iOS. The price: the page shows when the coasting ends and
not during it, with the loading sign up until then.

**What counts as at rest:**

- A pane with nothing to scroll always does, also with a finger on it (#230).
- A scroll that no drag began. The wheel keeps the write in the specs of #1094
  (trackpad momentum in Safari 27 on macOS is not measured), and Chromium and Firefox
  send a `scroll` without a `scrollend` when the layout moves the position: waiting
  for that one would never end.
- Safari before 26.2 has no `scrollend`. There only the finger is waited for, which
  should be enough: before d390890aa a write ends the coasting. Not measured there.
- The end of a touch is heard on the touched node. A re-render can take that row out
  of the DOM, and the event then never reaches the pane.

**The state is remembered because it cannot be read.** No DOM property says that a
finger is down or that a scroller coasts; both exist only as events. Comparing the
position over two frames is not a reading either: near the end of the coasting the
native offset stays the same for two frames (-4, -4, -3, -3) with the deceleration
still running. What is left: after a drag that scrolled nothing, a layout scroll
without `scrollend` holds a waiting page until the next scroll or window switch.

**Refused:** to leave the position to the browser's anchoring (iOS 26 has none, and
iOS 27 does not anchor in the bounce past the top: 12 pages); a `column-reverse`
list, which also gives one page, but is another architecture for the pane.

**The other position writes of the pane can lose to the coasting too, and are left
alone:** the tail follow, the jump to a message, the re-anchor after a re-render, the
restore after an overlay, and the write that stops a scroll on a window switch. None
of them asks for a page, so none can loop. `loadNewer` writes no position.

**No browser of the e2e suite has a native touch scroller**, so its spec fakes the
lost write. A green there says nothing about iOS itself.
<!-- entry #2803b -->

---

## 2026-12-31 — #2803b: the scrollback counts from its newest row

This replaces the cure of `#2803`. A page above, or a row below, no longer moves
the line being read, so nothing has to be written while the reader swipes.

**What `#2803` got wrong.** It waited for the pane to be at rest, and a pane that
coasts hides the fingers from the page. Who climbs with ten quick swipes is not at
rest between them, so the page came up to 3.1 s late. At other times it took for rest
what was not, and the late write threw the reader one whole page up.

**What was tried, on the simulators, with the native offset recorded:**

| | pages while swiping | the swipe | the line |
|---|---|---|---|
| wait for rest (`#2803`) | late | goes on | thrown a page up, 2 landings of 9 on 27.2, 2 of 14 on 26.5 |
| the write with `overflow` hidden around it | yes | broken at each landing | up to 241 px off |
| a spacer above | runs away: 24, 26 pages | goes on | up to 55,000 px empty |
| `column-reverse`, no write | yes, 45–190 ms after arrival | goes on | kept |

**The pane is `column-reverse` with one child, `.scrollback-rows`.** `scrollTop` is 0
at the tail and negative above it. `lib/paneGeometry.ts` is the only file that knows
this, and `e2e/fixtures/scrollbackPane.ts` is its twin for the specs: every other
reader asks for the distance from the oldest row or from the newest.

**One rule for rows below the reader: while the pane is moved they hang, at rest they
join.** Hanging is a negative bottom margin on the wrapper, as high as the movement of
the line, so nothing has to be named or counted (a message, the divider, an answer to
a command). A cut below the reader is the same thing with a positive margin.

- Moved = a finger is down, or a scroll event came less than 500 ms ago (the number of
  the read-cursor timer), and then one frame more. A page short of frames hears of a
  movement late, and a browser sends the scroll event of a frame before that frame's
  callback. In the logs a page that got its frames was right 137 times of 137.
- A reader who reaches the edge while moving gets the rows there: else a wall.
- At rest the join writes `scrollTop`. WebKit drops the fraction of a written position,
  4 px in ten rows, so the fraction stays in the margin.
- The follow ends when the reader moves up, not 50 px later. The 50 px of #2382 still
  say who follows again when a movement ENDS. Between the lift of a finger and the
  frame after it nobody is taken to the tail: that frame may bring the news that they
  moved.
- Another width gives every line another height, and a position then names another
  place: 72–76 rows away when a phone is turned. So the line in view is remembered
  with the width it was read at. A scroll event at another width is the browser's and
  is left alone; the observer of the box puts the line back later in the same frame.
- A pane that is at 0 already sends no scroll event when rows land. What used to wait
  for that event has to read the distance itself: the badge of #981 stayed up 500 ms.

**A full window loses the rows furthest from the reader.** This is the rule that
`#1538` named and did not build for want of a viewport signal, and it changes what
`#1229` shipped: a reader who is up keeps their rows, the divider and the read context
past 200 unread, and gets no far-behind bar. What arrived is counted, not held, and is
fetched on the way down. At the tail nothing changed. With `#1229`'s cut the new pane
could not work: the pages just loaded went at the next row, 56–58 pages in ten swipes.

- The store asks the pane which row is on screen (`lib/readerRow.ts`), and only when a
  bound is crossed. For the unread bound the furthest UNREAD row goes: a read row that
  goes brings that bound no nearer, and 400 of them went for one message.
- "The tail is not held" is a state of the store. While it lasts a live row is counted
  and not appended. Before, a live row after a jump into the history was appended
  straight after the jump's page, and the rows between were never fetched. A full page
  never proves that the tail is held; a short one does.
- Who needs the newest rows without the reader asking for the bottom (an answer moved
  here from another window, the services console, the `$server` card) brings the tail
  back with `regainTail`. The unread rows that leave the pane then open the far-behind
  record: nobody read them.

**On a desktop two writes remain.** While a wheel turns or a scroll key is at work, Chromium and WebKit throw the
reader of a reversed pane up by the height of the rows that land above (13 and 21
landings of 24, on a page with none of our code; Firefox 0). Writing the position over
with itself stops it, and is done only when rows landed ABOVE: for a row below it would
cancel the scroll of the End key. The condition is the input and not the platform: an
iPad has a trackpad and a keyboard. Chromium has it as issue 40766643; no WebKit bug was found.

**Refused:** `scrollend` as the sign of rest (on 26.5 it came with the native pane
still busy in 11 cases of 33); a second wait for a starved page; a test for iOS.

**Known, and left:** a page that lands while a finger drags past the top puts the
pane 47–219 px further up, because the resistance past the edge ends; rows let in at the
edge can stop the coasting on 26.5; a page without frames for most of a second can take
a reader who has just left the tail back to it; on Chromium a row that comes in while
the End key scrolls stops that scroll half way (inferred: the change of the margin ends
it).
