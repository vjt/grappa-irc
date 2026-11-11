import Config

config :grappa,
  ecto_repos: [Grappa.Repo],
  generators: [timestamp_type: :utc_datetime_usec]

# #399 — where the built cicchetto SPA dist lives. The endpoint's
# `Plug.Static` + SPA history-fallback and `Grappa.Cic.Bundle`'s
# hash/version live-read both resolve against this ONE root, so the
# embedded web server self-serves the frontend (a plain
# `bin/grappa start` works without nginx). Base default is the
# `runtime/cicchetto-dist` build anchor, EXPANDED ABSOLUTE against this
# file's directory (dev inherits); `config/test.exs` points at a committed
# fixture bundle; `config/runtime.exs` reads `CIC_DIST_ROOT` so a packaged
# install (deb/rpm/Arch) can relocate it — and since #1945 it overrides this
# value ONLY when that variable is set, because an unset root used to be
# clobbered with a CWD-relative literal, which is strictly worse than the
# absolute path on this line.
# Read ONCE at boot into `:persistent_term` via `Grappa.Cic.Bundle.boot/1`.
config :grappa, :cic_dist_root, Path.expand("../runtime/cicchetto-dist", __DIR__)

# Visitor-auth cluster (Phase 4) defaults. W3 `max_visitors_per_ip` is
# the per-source-IP active-visitor cap, read via `Application.compile_env/2`
# from `Grappa.Visitors.Login` — `config/test.exs` overrides it to 2 for
# the cap-exceeded test path.
#
# #211 phase 3 — the compile-time `:visitor_network` slug pin is REMOVED.
# Which networks accept visitors is now the runtime DB flag
# `networks.visitor_enabled` (admin-togglable without a restart); login
# reads it via `Networks.list_visitor_enabled/0`. No config key backs it.
config :grappa, :max_visitors_per_ip, 5

# PWA icon-badge count source (door #1 dependency-inversion seam, 2026-06-21).
# Read ONCE at boot into `:persistent_term` by `Grappa.Push.BadgeSource.boot/0`
# and resolved lock-free via `impl/0` (#364 J/cross-module-S2) instead of
# referencing the implementation statically — a static `Push → BadgeCount` edge
# would close the boundary cycle `Push → BadgeCount → Networks → Session →
# Push`. Tests inject a stub (implementing `count/1`) via
# `BadgeSource.put_test_impl/1`, not `Application.put_env`.
config :grappa, :badge_source, Grappa.Push.BadgeCount

# Per-message window_counts push source (#267 dependency-inversion seam).
# Read ONCE at boot into `:persistent_term` by
# `Grappa.WindowCounts.PushSource.boot/0` and resolved lock-free via `impl/0`
# (#364 J/cross-module-S2) instead of referencing the impl statically — a
# static `Session → WindowCounts.Pusher` edge would close the boundary cycle
# `Session → Pusher → ReadCursor → Networks → Session`. Tests inject a stub
# (implementing `push/1`) via `PushSource.put_test_impl/1`, not
# `Application.put_env`.
config :grappa, :window_counts_push_source, Grappa.WindowCounts.Pusher

# Cluster visitor-auth hotfix: pre-crash throttle for `Grappa.IRC.Client`'s
# `handle_continue({:connect, _})` failure path. Read at compile-time via
# `Application.compile_env/3`; production default is 30_000 ms (~2 restart
# attempts per minute per session). The original 5_000 ms still autokilled
# under multi-session load (3 sessions × 0.2/s = 0.6/s sustained tripped
# azzurra's connection-rate filter), so 30_000 is the floor for safety
# margin even under cluster-restart cycling. `config/test.exs` shrinks
# this to 50 ms so the C2 init-non-blocking test stays snappy. Phase 5
# replaces with proper exponential backoff + per-session health.
config :grappa, :irc_client_connect_failure_sleep_ms, 30_000

# #100 — `Grappa.IRC.Client` liveness watchdog. Detects half-open
# upstream sockets (mobile radio drop / NAT idle-eviction with no FIN)
# that {:tcp_closed}/{:ssl_closed} can't see and that would otherwise
# hang until the ~2h OS TCP keepalive. After `liveness_idle_ms` of
# INBOUND silence the client self-PINGs; if `liveness_timeout_ms` passes
# with still no inbound, it stops with :ping_timeout → the existing
# link-EXIT → Session.Backoff → :transient respawn chain. ANY inbound
# line resets the cycle, so a healthy-but-quiet connection never
# false-triggers. Defaults sit well below the OS keepalive and above
# normal IRC ping cadence. Tests inject per-client overrides via
# start_link opts (`:liveness_idle_ms` / `:liveness_timeout_ms`), so —
# unlike the connect-failure sleep — config/test.exs deliberately does
# NOT shrink these (the 60s default is inert within any test's lifetime).
config :grappa, :irc_client,
  liveness_idle_ms: 60_000,
  liveness_timeout_ms: 30_000

# `Grappa.Session.Backoff` — per-(subject, network_id) exponential
# backoff curve for IRC reconnect after Session.Server crashes. Layer
# ABOVE the IRC.Client per-attempt throttle: failure count survives
# Session.Server's :transient restart so a k-line bouncing the
# bouncer's IP doesn't loop at restart-rate. See the module doc for
# the full curve table. `config/test.exs` shrinks both values so test
# delays don't drag.
#
# #100: cap lowered 30 min → 5 min. A whole-network outage means every
# session retries at most every 5 min (vs 30) — more reconnect traffic
# during a long outage, but faster recovery when upstream returns
# (matches the interactive-bouncer expectation; vjt accepted the
# outage-noise trade in the #100 decision record). At base 5s × 2^(n-1)
# the cap is reached at n=7 (5·64 = 320s > 300s).
config :grappa, :session_backoff,
  base_ms: 5_000,
  cap_ms: 5 * 60 * 1_000

# #100 — sustained-reconnect reset gate. `Session.Server` clears the
# Backoff ladder (Backoff.record_success) only after the connection has
# survived `connection_stable_ms` past 001 RPL_WELCOME, NOT on 001
# itself. Without the gate, an upstream that welcomes then drops seconds
# later resets the ladder to count=1 every cycle → welcome-then-drop
# flapping re-hammers at the 5s base delay forever. The gate is a
# Process.send_after(:connection_stable) that fires only if the Session
# is still alive (a sub-threshold drop crashes the Session, killing the
# timer with it — the ladder keeps climbing). Opts-overridable
# (`:connection_stable_ms`) as a test seam; config/test.exs leaves the
# 60s default intact (inert within existing tests' lifetimes).
config :grappa, :session, connection_stable_ms: 60_000

# #336 / #340 / #523 — the SHARED SQLite busy-retry engine
# (`Grappa.Repo.BusyRetry`), reused by EVERY write path: the scrollback hot
# path via `Scrollback.with_pool_retry/1`, and the non-Scrollback web writes
# directly. `Repo.insert`/`Repo.preload`/`immediate_transaction` RAISE a
# `DBConnection.ConnectionError` (pool queue_timeout) or a busy/locked
# `%Exqlite.Error{}` under a write burst; the engine rides those out over a
# wall-clock BUDGET (not a fixed attempt count), so a normal or bursty write is
# never lost — only a flood that keeps the pool saturated the whole budget
# degrades (scrollback → best-effort `:persist_unavailable` drop; a web write →
# `{:error, :db_unavailable}` → a clean 503). Read via `Application.compile_env/3`.
#
#   * budget_ms — total wall-clock spent riding out transient raises before
#     degrading (1.5s: comfortably longer than the ~1s pool-saturation window
#     the #336 incident measured).
#   * backoff_ms — base per-attempt linear backoff (× attempt).
#   * backoff_cap_ms — ceiling per sleep so late attempts don't stretch a
#     single wait past a fifth of a second.
# #1420 — the write-lock holder/waiter observer (`Grappa.Repo.LockWatch`).
# Every DB signal that predates it is completion-driven and therefore measures
# the VICTIM: Ecto's per-query event fires when a query FINISHES, so a process
# holding `RESERVED` while it sits idle emits nothing, and only the 30.1s
# `busy_timeout` of everybody queued behind it reaches the log. This observer
# takes the reading at the `BEGIN IMMEDIATE` seam instead, which separates the
# HOLDER from the WAITERS, and samples the holder's live stack when it stalls.
#
#   * enabled — arms both the watchdog timer and the write-path seam. OFF
#     costs one :persistent_term read per write transaction and nothing more.
#   * stall_threshold_ms — how long a holder must hold before it is reported.
#     🔴 There is no "WITH a queue behind it" any more (issue 1960): the watch
#     table has one producer, so "no waiter registered" meant "no waiter that
#     went through `Repo.immediate_transaction/1`" and silenced five of the
#     nine prod stalls of 2026-09-06. ONE threshold now governs both edges of
#     an episode and all three verdicts. Well under the 30_000 busy_timeout so
#     the report lands while the stall is happening, not after the victims
#     have already timed out.
#   * tick_ms — watchdog scan cadence.
config :grappa, :lock_watch,
  enabled: true,
  stall_threshold_ms: 2_000,
  tick_ms: 1_000

config :grappa, :busy_retry,
  budget_ms: 1_500,
  backoff_ms: 25,
  backoff_cap_ms: 200

# #340 — inbound message-send throttle. `POST .../messages` consumes one
# token from a per-`(subject, network)` bucket; an empty bucket returns 429
# `rate_limited`. This is the DISTINCT flood from the scrollback-persist
# degrade above (that sheds channel spam INBOUND FROM IRC; this caps the
# USER's own OUTBOUND rate to the API). The point is protecting the user
# from an UPSTREAM flood-kill: the bucket sits at or below bahamut/Azzurra's
# flood allowance so cic gets a "slow down" 429 BEFORE the IRC server
# k-lines the connection. Read via `Application.compile_env/3` in
# `GrappaWeb.MessagesController`.
#
# Numbers read from the bahamut source's flood allowance (vjt):
#   * capacity — burst allowance (5, per bahamut's flood burst).
#   * refill_per_sec — sustained rate: 1 token every 2s = 0.5/s (bahamut's
#     ~2s-per-line drip once the burst is spent).
#
# GH #480 — the oper pair. On a connection the ircd meters on its OPER
# path the ordinary numbers stop mirroring anything and start being the
# binding constraint, refusing a line bahamut would have carried. These
# are NOT read off the source: `parse.c` / `s_bsd.c` describe a PATH (the
# penalty accrues on a fraction of messages; the RecvQ check is skipped),
# never a magnitude. 10x the ordinary pair is a CHOSEN headroom — wide
# enough that grappa stops being the ceiling, still a bucket rather than
# an open door, and still a config knob for the operator who measures
# their own network. `Grappa.Session.FloodAllowance` decides which
# session gets them; a session the upstream throttles not at all skips
# the bucket entirely.
config :grappa, :send_throttle,
  capacity: 5,
  refill_per_sec: 0.5,
  oper_capacity: 50,
  oper_refill_per_sec: 5.0

# #1404 — the ORDINARY pair above has a SECOND consumer:
# `Grappa.Session.AutoReplyBudget`, the ceiling on answers a session emits
# on a STRANGER's command (the CTCP VERSION / PING auto-replies). It reads
# these keys rather than owning a knob of its own, because an answer
# emitted on a stranger's command may not consume more of the upstream's
# allowance than the operator's own client is allowed to — so re-measuring
# a network moves one pair of numbers, not two that drift.
#
# The two differ in WHO sets the pace, and that is why the mechanisms
# differ: `:send_throttle` meters a human through a node-global
# `RateLimit.TokenBucket`, while the auto-reply budget is pure arithmetic
# in the session's own state, since a remote-paced path must not be able to
# enqueue serialized calls into a node-global process. The oper pair is
# deliberately NOT read there: it describes a connection the ircd meters
# loosely, which says nothing about courtesy answers.

# #1404 — the archive listing door. `GET /networks/:slug/archive` is the
# one authenticated READ that answers from the whole `(subject, network)`
# partition instead of a page, so it is metered per `(subject, network)`
# like the send door rather than riding the coarse `:request_budget`
# (which meters writes on purpose). Same shared `TokenBucket`, distinct
# bucket atom. Read via `Application.compile_env/3` in
# `GrappaWeb.ArchiveController`; the 429's `retry-after` is derived from
# `refill_per_sec` there, so this pair is the only knob.
#
# The numbers come from the client's shape, not from taste: cic refetches
# the list once per PART (`archive_changed`) in every open tab, plus once
# per modal open.
#
#   * capacity — burst allowance. 20 covers a hand-driven run of parts
#     fanned out across several tabs without ever refusing one.
#   * refill_per_sec — sustained ceiling once the burst is spent. One
#     listing per 5s is far above any human cadence and far below what a
#     scripted caller would want.
config :grappa, :archive_read,
  capacity: 20,
  refill_per_sec: 0.2

# GH #630 — coarse per-subject INBOUND request budget spanning EVERY WS
# `handle_in` verb AND every REST write (POST/PUT/PATCH/DELETE). This is
# the shared OUTER gate that a flooder cannot dodge by switching surface;
# #340's per-(subject, network) send bucket stays ON TOP as the finer
# send limit. Over budget → HTTP 429 / WS `rate_limited` error frame.
# `sever_after` over-budget events within `sever_window_ms` → the web
# session is SEVERED (socket closed + auth session revoked, re-auth
# required) — the IRC `Session.Server` is never touched. Read via the
# `:persistent_term` boot seam in `Grappa.RateLimit.RequestBudget`.
#
#   * capacity — burst allowance across all metered doors. 60 absorbs a
#     login/window-open fan-out; a human interacting peaks well under it.
#   * refill_per_sec — sustained ceiling once the burst is spent. 20/s is
#     generous for interactive use, murderous for a scripted flood.
#   * sever_after — over-budget (429'd) events in one window that mark a
#     client as IGNORING the throttle → sustained abuse. A legit paste
#     burst trips 1-2; only a hammering client reaches 20.
#   * sever_window_ms — the rolling window the count lives in.
config :grappa, :request_budget,
  capacity: 60,
  refill_per_sec: 20.0,
  sever_after: 20,
  sever_window_ms: 10_000

# T31 admission control. Defaults match the design (CP11 S20 →
# CP11 S21 brainstorm). All values configurable per-env via
# config/runtime.exs at deployment time.
#
#   * default_max_per_ip_per_network — global per-(source_ip,
#     network_id) clone cap (#171). Operator can override per-network via
#     the networks.max_per_ip column.
#   * captcha_provider — module implementing Grappa.Admission.Captcha
#     behaviour. Disabled = always :ok (test/dev/private deployments).
#     Plan 2 adds Turnstile + HCaptcha modules.
#   * captcha_secret — provider's verify-side secret (env var in prod).
#   * captcha_site_key — provider's public site key (env var in prod;
#     Task 13.A). Read at request time by FallbackController so a
#     runtime.exs change picks up at boot without a recompile.
#   * login_probe_timeout_ms — Visitors.Login outer wait_for_ready
#     budget (U-2 UD7: was the single budget pre-U-2; now the OUTER
#     guard for the assertion path — must be >= connect + welcome +
#     slop or the inner timeouts can't fire before the outer one wins).
#   * login_connect_timeout_ms — inner TCP/TLS-connect budget (3s).
#     Fail-fast on a leaf that can't even establish a socket.
#   * login_welcome_timeout_ms — inner NICK/USER → 001 RPL_WELCOME
#     budget (30s). Accommodates Bahamut rDNS / ident-lookup blocking
#     (5-20s observed) + cluster-propagation latency.
#   * network_circuit_threshold / window_ms / cooldown_ms — see
#     Grappa.Admission.NetworkCircuit moduledoc.
config :grappa, :admission,
  default_max_per_ip_per_network: 1,
  captcha_provider: Grappa.Admission.Captcha.Disabled,
  captcha_secret: nil,
  captcha_site_key: nil,
  login_connect_timeout_ms: 3_000,
  login_welcome_timeout_ms: 30_000,
  login_probe_timeout_ms: 35_000,
  network_circuit_threshold: 5,
  network_circuit_window_ms: 60_000,
  network_circuit_cooldown_ms: 5 * 60_000

# #252 — vhost reverse-DNS (PTR) name cache. `Grappa.Net.PtrCache` caches
# each source address's cloak name for the record TTL (clamped to
# [min, max]); the DNS is the source of truth, nothing is persisted. A
# no-PTR address is negatively cached for `negative_ttl_ms` (stable — not
# every address has a name); a transient resolver error backs off for the
# shorter `error_ttl_ms` before retry. Defaults live here so an operator
# can tune without a code change; `Grappa.Net.PtrCache` reads them via
# `Application.compile_env/3`.
config :grappa, :vhost_ptr_cache,
  min_ttl_ms: 60_000,
  max_ttl_ms: 24 * 60 * 60_000,
  negative_ttl_ms: 60 * 60_000,
  error_ttl_ms: 60_000

# Channel directory (#84) — per-(subject, network) snapshot of an
# upstream IRC LIST. ttl_ms is the freshness window the REST resource
# uses to label a snapshot :fresh vs :stale (48h, matching the sliding
# scrollback horizon). refresh_timeout_ms bounds a single LIST refresh
# before it's declared failed; progress_throttle_ms rate-limits the
# directory_progress pings. `ingest_batch` is GONE with the mid-stream
# flush it sized (issue 2046): the capture is written once, at the 323, and
# the only chunking left is the SQLite variable-limit one that lives with
# the schema in `Grappa.ChannelDirectory`.
config :grappa, Grappa.ChannelDirectory,
  ttl_ms: 48 * 60 * 60 * 1000,
  refresh_timeout_ms: 60_000,
  progress_throttle_ms: 1_000

# Themes (#75). `image_fetcher` is the fetch-by-URL implementation read ONCE at
# boot into `:persistent_term` by `Grappa.Themes.boot/0` and resolved lock-free
# by `Grappa.Themes.BackgroundImage` (#364 J/cross-module-S2); prod uses the
# real Req+SSRF impl, tests inject a Mox mock via config/test.exs (boot reads
# it). `daily_quota` (default 5, read via compile_env in
# Grappa.Themes) is the per-user/day save+copy cap. `image_ssrf_resolver`
# (default `Grappa.Net.Ssrf`, read via compile_env in ImageFetcher.Req) is the
# rebind-safe resolver seam — test.exs swaps in a loopback-permitting resolver
# so Bypass is reachable while private ranges stay blocked.
config :grappa, :themes, image_fetcher: Grappa.Net.ImageFetcher.Req

# #543 INC-5 — source-alias platform adapter selection. `substrate` selects
# the adapter (`:jail` → FreeBSD, `:linux` → AnyIP no-op, `:docker` →
# Disabled/refuse-to-arm); it is the SAME explicit `:jail|:linux|:docker` axis
# Grappa.Deploy.Preflight uses, NEVER a runtime `:os.type` probe. Default
# `:docker` (dev/CI) so mode 2 stays disarmed unless a real substrate opts in
# via GRAPPA_SUBSTRATE (runtime.exs). `cmd` is the Grappa.Sys.HardenedCmd
# command runner (test.exs swaps a Mox). Read ONCE at boot into
# `:persistent_term` by Grappa.Net.SourceAlias.Config.boot/0.
config :grappa, :source_alias, substrate: :docker, cmd: Grappa.Sys.HardenedCmd

config :grappa, Grappa.Repo,
  adapter: Ecto.Adapters.SQLite3,
  database: "runtime/grappa_dev.db"

# Phoenix endpoint compile-time config — actual values set per-env.
config :grappa, GrappaWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # #1030 — the nginx→BEAM keepalive pool must be closed by its CLIENT.
  # thousand_island's `read_timeout` is the server-side idle between two
  # requests on a pooled connection, and it defaults to 60_000 ms — the
  # SAME value as nginx's upstream idle default. Equal timers arm a race:
  # nginx dispatches onto a socket Bandit is closing in that instant and
  # can only answer 502. Every in-repo upstream now pins `keepalive_timeout
  # 60s` explicitly; this sits strictly above it, with enough headroom that
  # scheduler and clock jitter cannot close the gap.
  #
  # Declared ONCE here, on the env-agnostic endpoint config, and deep-merged
  # into the per-env `http:` lists by Config — the same merge that already
  # carries `url: [host: "localhost"]` into runtime.exs's `url: [host: …,
  # port: 443]` in prod. Phoenix hands `:http` verbatim to Bandit, which
  # accepts `read_timeout` only under `:thousand_island_options`.
  http: [thousand_island_options: [read_timeout: 75_000]],
  render_errors: [
    formats: [json: GrappaWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Grappa.PubSub

# Note: `session_signing_salt` is NOT set here. Pre-REV-C it was a
# compile-time read (`System.get_env("SECRET_SIGNING_SALT") ||
# "build-time-placeholder-not-prod-safe"`) baked into the endpoint
# module's `@session_options` attribute. That broke `.env`-rotation +
# auto-deploy semantics — the new value never reached the running
# BEAM until a full image rebuild (review H21). H21 moved the prod
# read to `config/runtime.exs` alongside `SECRET_KEY_BASE`; the dev +
# test values still come from `config/{dev,test}.exs`. The Endpoint
# module reads via `Application.fetch_env!/2` at first-request time
# (cached in `:persistent_term`); see `lib/grappa_web/endpoint.ex`
# for the runtime plug shape.

config :phoenix, :json_library, Jason

# Phoenix.Logger redacts these keys from the params it logs on every
# request + every Channels socket connect. Since #95 the WS bearer rides
# the `Sec-WebSocket-Protocol` subprotocol (and #202 dropped the legacy
# `?token=` query-string fallback), so it no longer appears in the
# logged connect params — but keeping `"token"` filtered is cheap
# defense-in-depth (any REST body / future param named `token`), and
# `"password"` still redacts the `/oper` + auth request bodies. Bearer is
# the entire identity in this design; anything that lands in stdout
# persists across container restarts and ships out with any log
# forwarder. Per CLAUDE.md Security: "credentials … never logged."
#
# #2606 — the match is a SUBSTRING on the key, so `"password"` never covered
# the three keys that carry an upstream secret under another name:
# `server_pass` (the dedicated PASS slot, #1044), `oper_pass` (the perform
# surface) and `nickserv_pass`. They are listed by their exact names rather
# than by a bare `"pass"`, which would also swallow `passkey_required` and
# friends — redaction is cheap, but a filter that hides the shape of a
# request it is not protecting is a debugging tax with no security return.
config :phoenix, :filter_parameters, [
  "password",
  "token",
  "server_pass",
  "oper_pass",
  "nickserv_pass"
]

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [
    # Identity / location: who, where in the IRC topology, what HTTP request.
    :request_id,
    :user,
    :network,
    :channel,
    # Structured debug context: command being processed, error reason,
    # raw bytes that triggered a parse failure, supervision-tree pid,
    # inspect/1 of an unexpected mailbox message that hit a catch-all.
    :command,
    :reason,
    :raw,
    :error,
    # #523/#518 — BusyRetry tags the transient fault kind (:queue_timeout |
    # :busy_locked) on the warning it logs as a saturating write degrades to 503.
    :fault,
    # #1394 — which outbound path dropped a line at the `send_outbound/3`
    # door (`:ghost_recovery | :event_router_reply`). One warning serves both
    # callers so the message stays a single greppable string; without this
    # key the operator cannot tell a NickServ IDENTIFY that never went out
    # from a lost CTCP reply, which are not the same incident.
    :origin,
    # #1420 — LockWatch tags how long the write-lock holder has held and how
    # many writers are queued behind it. Without these two keys the backend
    # drops the structured half of a stall report, leaving only the prose —
    # and the log line IS the door that reaches CI container logs.
    # `:held_ms` is now the CLOSING bracket's alone (issue 1960) — it is the
    # one edge where a hold is the thing measured.
    :held_ms,
    :waiters,
    # 🔴 issue 1960 — the opening line's own two, and the pair replaces
    # `:longest_wait_ms` + `:longest_parked_ms`. The reason those existed is
    # the #1687 ruling: nothing in an unattributed report observed a hold, so
    # reusing `:held_ms` would have smuggled the claim back into the
    # structured half after the prose was written to leave it out. ONE folded
    # line cannot solve that with three keys — it solves it with a key that
    # claims nothing (`:elapsed_ms`) plus the key that says what it measured
    # (`:attribution`). An operator aggregating `elapsed_ms` MUST filter on
    # `attribution`, which is exactly the discipline the three keys enforced
    # by being separate, now stated instead of implied.
    :attribution,
    :elapsed_ms,
    # #1901 — how many processes were inside the SQLite NIF past the
    # threshold. Still its own key and NOT folded into `:waiters`: that one
    # counts writers PROVABLY blocked at the seam, while this counts a cohort
    # of which one member is the holder and none can be singled out.
    :parked,
    :pid,
    :unexpected,
    # Bootstrap summary: how many credentials we enumerated and how
    # many session starts were freshly spawned, skipped (admission
    # cap-tripped or already-running idempotent NO-OP), or failed
    # (M-life-4 tri-counter — see Grappa.Bootstrap moduledoc).
    # `:visitors` is the parallel count for the visitor-respawn pass.
    # U-2 honest-log split (`feedback_log_honesty`): the legacy
    # `:spawned` + `:failed` + `:skipped` triplet expands into a
    # five-bucket honest set so the operator dashboard separates
    # idempotent restart (`already_running`) from capacity-policy
    # rejection (`capacity_rejected`) from upstream failure
    # (`network_failed`) from config-shape failure (`plan_failed`).
    :credentials,
    :visitors,
    :spawned,
    :skipped,
    :failed,
    :already_running,
    :capacity_rejected,
    :network_failed,
    :plan_failed,
    :subject_row_gone,
    # Per-IRC-event context: who/what an event refers to (KICK target,
    # NICK_CHANGE new-nick, MODE arg, etc. — mirrors the Meta.@known_keys
    # allowlist so the same shape that hits the DB also hits the log line.
    # Drift caught at test time by Grappa.Scrollback.MetaTest "known_keys
    # ↔ Logger metadata allowlist").
    :sender,
    :target,
    :new_nick,
    :modes,
    :args,
    # #25: sender's channel-grade glyph (@/%/+) snapshotted onto content
    # rows at persist time so a later MODE change can't retroactively
    # re-prefix them. In the allowlist to satisfy the known_keys↔metadata
    # sync test even though no Logger call carries it today.
    :sender_prefix,
    :sender_kind,
    # #591 — CTCP frame classification (Grappa.IRC.CTCP.verb_args/1) tagged onto
    # a :notice (peer's CTCP reply) or :privmsg (own /ctcp /ping self-echo) row.
    # In the allowlist to satisfy the known_keys↔metadata sync test even though
    # no Logger call carries them today.
    :ctcp_verb,
    :ctcp_args,
    # #640 — the wire recipient of the operator's own outbound CTCP QUERY
    # self-echo, carried in meta so the echo can be keyed to the SOURCE window
    # (never a query window for the target). In the allowlist to satisfy the
    # known_keys↔metadata sync test even though no Logger call carries it today.
    :ctcp_target,
    # #1225 — the wire recipient of the operator's own outbound /notice
    # self-echo, carried in meta so the echo can be keyed to the SOURCE window
    # (a NOTICE opens no window). In the allowlist to satisfy the
    # known_keys↔metadata sync test even though no Logger call carries it today.
    :notice_target,
    # #1247 — the STATUSMSG membership sigil an inbound message was delivered
    # at (`@#chan` ops-only, `+#chan` voice), kept rather than dropped when the
    # #218 route peels it. In the allowlist to satisfy the known_keys↔metadata
    # sync test even though no Logger call carries it today.
    :statusmsg,
    :nick_fallback,
    # #1675 — the upstream-connect failure carried structured on the
    # `$server` row (the human spelling is the body). In the allowlist to
    # satisfy the known_keys↔metadata sync test even though no Logger
    # call carries it today.
    :link_failure,
    # issue 2430 — how many end-to-end encrypted messages from a peer were
    # never read, on the recipient-only notice row. In the allowlist to
    # satisfy the known_keys↔metadata sync test even though no Logger call
    # carries it today.
    :e2e_undeliverable,
    # issue 2430, multi-device — the did of the device that never read
    # them, on the same notice row. Here for the same sync test.
    :e2e_device,
    # issue 2430 — the msgid of an outbound end-to-end encrypted message the
    # pacer dropped unsent, so the log line matches what the sender is told.
    :msgid,
    # issue 2176 — the denoise classification of a `:mode` row: present and
    # `true` when the line changed the CHANNEL (a ban, a key, a limit, a
    # flag) rather than a member's status prefix. In the allowlist to
    # satisfy the known_keys↔metadata sync test even though no Logger call
    # carries it today.
    :structural,
    # issue 2656 — the keepnick stop facts carried structured on the
    # `$server` row (the human spelling is the body). In the allowlist to
    # satisfy the known_keys↔metadata sync test even though no Logger call
    # carries it today.
    :keep_nick,
    # issue 2692 — the absolute modes of every member a `:mode` row changed
    # (nick → [sigil]), which cic applies to its roster. In the allowlist to
    # satisfy the known_keys↔metadata sync test even though no Logger call
    # carries it today.
    :member_modes,
    # Auth context (Phase 2): bearer-token session lifecycle. `session_ref`
    # is a non-reversible SHA-256 handle of the session-id (S9: the raw id
    # IS the bearer token, so it must NEVER hit the log stream) — it rides
    # the revoke + backward-clock lines to correlate a session without
    # leaking a usable credential. `affected` rides the revoke audit log
    # so a typo'd-id revoke is greppable. `socket_id` rides the
    # logout-side `Endpoint.broadcast(socket_id, "disconnect")` path so an
    # operator grep can correlate a logout with the WS lifecycle line that
    # picked up the disconnect.
    :session_ref,
    :affected,
    :authn_failure,
    :socket_id,
    # Client IP, post-RemoteIp plug rewrite (so what you see is the
    # real client, not the docker-bridge nginx IP). Useful for grep-
    # correlating an authn failure or captcha rejection back to the
    # originating address.
    :remote_ip,
    # Visitor identity (Phase 4 — Task 15): visitor_id rides the
    # +r-observed → commit_password log lines so operator can grep
    # the visitor lifecycle across login + first-IDENTIFY.
    :visitor_id,
    # User identity: `user_id` rides the `revoke_sessions_for_user/1`
    # audit line (admin password rotation, S8) — sibling of
    # `visitor_id` on `revoke_sessions_for_visitor/1`.
    :user_id,
    # Passkey clone detection: an assertion whose signature counter did not
    # advance is refused with the same opaque error every other passkey
    # failure returns, so the wire tells an attacker nothing — which leaves
    # this log line as the only place the operator can see it. It carries
    # both counters so a genuine authenticator glitch can be told apart
    # from a credential that is being replayed.
    :passkey_id,
    :stored_sign_count,
    :presented_sign_count,
    # IRC client (Phase 2 sub-task 2f): SASL handshake numerics
    # (904 / 905 failures, etc.) ride this key so operator log search
    # can grep "sasl" + numeric in a single pass. `:sasl_user` is the
    # SASL identity the failed exchange used (NOT the password — the
    # struct redacts that). `:nick` rides nick-rejection (432/433)
    # log lines to surface the rejected nick directly.
    :numeric,
    :sasl_user,
    :nick,
    # GH #1169: a 904 is the same numeric for a wrong password and for a
    # payload the server could not parse, so the failure line names the
    # mechanism driven and the shape of the authzid field sent
    # (`Grappa.IRC.AuthFSM.sasl_breadcrumb/1`), plus how many fields that
    # payload really carried — the only one of the three that can differ
    # between a healthy handshake and the malformed payload #1169 was
    # about. A count, never the contents: the password and the authcid do
    # not reach a metadata key.
    :mechanism,
    :authzid,
    :sasl_fields,
    # UX-6-B1 (2026-05-20): embedded image uploader reaper failure
    # log lines carry the upload row id + slug so operator can grep
    # per-upload across the reaper + GET surface.
    :upload_id,
    :slug,
    # M3b — peer-avatar reaper failure log lines carry the cached row's
    # id, mirroring the upload_id/slug pair above for the sibling cache.
    :peer_avatar_id,
    # Numeric severity (CP13 server-window cluster): :ok for 1xx/2xx/3xx,
    # :error for 4xx/5xx — rides the :notice persist for routed numerics
    # so log lines are color-greppable. Mirrors Scrollback.Meta.@known_keys
    # (A18 sync rule — meta_test.exs catches drift).
    :severity,
    # CP22 cluster B (channel-client-polish #14) — /who pipeline meta keys.
    # `:who` carries the structured 352 RPL_WHOREPLY payload {nick, modes,
    # user, host, server, hops, realname}; `:who_target` rides the 315 EOF
    # row so log greps can correlate the bundle's start/end without
    # re-parsing the body. Mirrors Scrollback.Meta.@known_keys (A18 sync).
    :who,
    :who_target,
    # CP22 cluster B (channel-client-polish #14) — /names pipeline meta keys.
    # `:names` carries the full `[prefix]nick` token list from a 353
    # RPL_NAMREPLY drained on 366 RPL_ENDOFNAMES; `:names_target` rides
    # both the nick-list row and the EOF terminator so log greps can
    # correlate them. Mirrors Scrollback.Meta.@known_keys (A18 sync).
    :names,
    :names_target,
    # No-silent-drops B6.1 (HIGH-6): EventRouter catch-all persists
    # unknown command verbs as `:notice` rows on $server with FLAT
    # atom-keyed meta — `raw_verb` (string), `raw_sender` (string |
    # nil), `raw_params` ([string]). The pre-B6.1 nested shape
    # (`meta.raw = %{"verb" => ...}`) bypassed both the Meta @known_keys
    # allowlist and this Logger metadata sync. Mirrors
    # Scrollback.Meta.@known_keys (A18 sync; meta_test.exs catches
    # drift).
    :raw_verb,
    :raw_sender,
    :raw_params,
    # Presence-event (join/part/quit) sender user@host — rides the
    # persist meta so cic renders the irssi-style "nick [user@host] has
    # joined/left/quit" line. Parsed from the IRC prefix; both keys
    # present or neither (no half-populated mask). Mirrors
    # Scrollback.Meta.@known_keys (A18 sync; meta_test.exs catches drift).
    :sender_user,
    :sender_host,
    # Nick-mutation tracing (C6 / S13): on RPL_WELCOME reconcile and
    # self-NICK rename, log lines pair `from: old-nick, to: new-nick`
    # so the operator can grep the lifecycle of a nick across a
    # session — the Scrollback rows preserve the moment-of-write
    # nick, but the upstream-driven mutations only land in the log.
    :from,
    :to,
    # Session.Backoff context — observability for the exponential
    # delay applied before a Client respawn. `delay_ms` is the chosen
    # wait window; `failure_count` is the consecutive-failure depth
    # the curve fed off.
    :delay_ms,
    :failure_count,
    # T31 admission. The block used to open with `:cap_kind`, `:cap_value`
    # and `:cap_observed`; #1403's reverse gate found the three occur in no
    # file under `lib/` at all, and they are gone. There is in fact no
    # `Logger.` call anywhere in `lib/grappa/admission/`, so the two below
    # are almost certainly dead as metadata too — they survive the gate on
    # non-Logger occurrences (`circuit_state` inside the ETS table name
    # `:admission_network_circuit_state`, `retry_after_seconds` as a field
    # of `NetworkCircuit.AdminWire`), which is exactly the lower bound that
    # gate documents about itself. Left in place because nothing PROVED
    # them dead; prove it and drop them.
    :circuit_state,
    :retry_after_seconds,
    # IRC outbound verb (cluster #10 S10): identifies which
    # `Grappa.IRC.Client.send_*` helper rejected an invalid_line at
    # the byte boundary so silent rejections are greppable.
    :verb,
    # Push notifications cluster B2 (2026-05-14) — Push.Sender log
    # keys. `:endpoint` is the vendor push URL (greppable across the
    # send / 410-Gone / dead-endpoint-deleted lifecycle); `:status`
    # is the HTTP status from non-2xx-non-410 vendor responses; `:count`
    # is the deleted-row count from `Push.delete_dead/1`. Mirrors the
    # B6.1 Logger-allowlist sync rule.
    :endpoint,
    :status,
    :count,
    # #1321 — `Grappa.Push.VendorLog`'s rejection line. `:vendor` is the
    # HOST of the push service that rejected a delivery: the line records
    # the host only, never the path, because a path segment can itself be
    # a credential. The reason string itself rides the pre-existing
    # `:reason` key, length-capped at the sink.
    :vendor,
    # M-11 admin-events: `:topic` is the PubSub topic that failed (string,
    # e.g. `"grappa:admin:events"`); `:kind` is the typed event-kind atom
    # (`:visitor_deleted`, `:circuit_reset`, etc.) that was about to be
    # broadcast. Surfaces silent-drop class per CLAUDE.md "Log honesty"
    # when AdminEvents fails to fan out to admin sockets.
    :topic,
    :kind,
    # U-5 admin live cap counters (S7 defense-in-depth): the sink-side
    # boundary guard in `Grappa.AdminEvents.handle_cast/2` on the
    # `[:grappa, :session, :lifecycle, _]` clause logs the dropped
    # event's `:subject_kind` (atom inspect — `:user | :visitor` is
    # expected; anything else is a future-shape drop worth investigating)
    # and `:network_id` (integer inspect). Drop is intentionally loud
    # per CLAUDE.md "Don't bake silent fallbacks" — operator log search
    # surfaces unknown shapes before they become production bugs.
    :subject_kind,
    :network_id,
    # #100 liveness watchdog — `Grappa.IRC.Client`'s :liveness_timeout
    # warning logs the configured idle + reply-window budgets so the
    # operator can grep half-open-socket disconnects and confirm the
    # thresholds that tripped. Mirrors the B6.1 Logger-allowlist sync rule.
    :liveness_idle_ms,
    :liveness_timeout_ms,
    # #215 structured session-lifecycle log — `Grappa.SessionLog.emit/3`
    # rides these on the connect / register / +r / disconnect / backoff
    # lines. `:session_id` is the greppable composite
    # `<kind>:<uuid>:<network_id>` (NOT the auth bearer id — that is a
    # secret, see `:session_ref`). `:event` is the closed lifecycle atom
    # (`:connected | :disconnected | …`). `:duration_ms` + `:clean` ride the
    # disconnect line so a 2am grep for a nick surfaces WHY + how long it
    # lasted + whether it was a graceful vs error drop. `:nick`, `:reason`,
    # `:delay_ms`, `:failure_count` pre-exist and are reused.
    :session_id,
    :event,
    :duration_ms,
    :clean,
    # `Grappa.SessionLog`'s "session nick changed" line names the nick we
    # left. Logger-only diagnostics — NOT a scrollback `Meta` key, so it
    # extends the allowlist beyond `Meta.known_keys/0` (the sync test is a
    # subset check: known_keys ⊆ metadata). `:new_nick` pre-exists above.
    # (`:rows_migrated` and `:window` went with the nick-rename migration
    # lines, issue 1365.)
    :old_nick,
    # #800 S7 — `Grappa.IRC.Client`'s per-frame outbound-cost line, at
    # DEBUG (silent in production, which runs at :info). `:sent_bytes` and
    # `:commands_10s` are MEASURED — what this process put on the wire and
    # how much of it is still inside the ten-second horizon. `:penalty_10s_s`,
    # `:bank_model_s` and `:headroom_s` are MODELLED by `Grappa.IRC.FakeLag`
    # from bahamut's published `2 + len/120` arithmetic and must never be
    # quoted as a reading off an ircd. `:command` (the verb, pre-existing)
    # rides the same line; the parameters deliberately do not.
    :sent_bytes,
    :commands_10s,
    :penalty_10s_s,
    :bank_model_s,
    :headroom_s,
    # #934 — `Grappa.TestSupport.SubjectReset`'s per-phase wall-clock. The
    # e2e reset is the most expensive thing the suite does per test and it
    # used to be one opaque number; these name every span it can spend time
    # in, so total minus the parts is the unattributed remainder. `:outcome`
    # rides both lines (`:ok` or the inspected error) — a failed attempt is
    # the one that leaves no other trace, and on #934 that was a 433
    # `nick_rejected`. Test-support only: the module is compile-gated to
    # :dev/:test and does not exist in a release. Declared here because an
    # UNDECLARED metadata key is silently dropped by the formatter — the
    # instrument would compile, run, and print nothing.
    :outcome,
    :total_ms,
    :drain_ms,
    :baseline_ms,
    :seed_ms,
    :respawn_ms,
    :stop_ms,
    :spawn_ms,
    :welcome_ms,
    :autojoin_ms,
    # #224 — how long each demoted socket had been silent when the
    # WSPresence stale sweep flipped it to :hidden. The demotion makes the
    # entry indistinguishable from a page that reported hidden, so the
    # `/admin/ws_presence` snapshot can no longer show it; this line is
    # where that age survives.
    :silent_for_ms,
    # #1416 — what `GrappaWeb.UserSocket.connect/3` made of the client's
    # `client_proto` declaration (`:absent | :declared | :unreadable`).
    # A value the server cannot read is served as CURRENT by design
    # (#447, unknown-is-never-fatal), so the connect result is identical
    # either way and this key is the only place the difference exists.
    # Declared here because an UNDECLARED key is dropped at FORMAT time:
    # without this line the call site compiles, the telemetry twin still
    # fires, and the operator reads the same bare string as before —
    # which is precisely the defect #1416 was filed about.
    :client_proto
  ]

# #1075 — os_mon is loaded for `:cpu_sup.avg1/0` alone (the admin top bar's
# loadavg). Its two other services are started by default and are pure noise
# here: `memsup` polls system memory and raises `system_memory_high_watermark`
# alarms, `disksup` does the same for filesystem occupancy. Nothing in grappa
# subscribes to those alarms or acts on them, so all they can do is log at the
# operator. One sampler in, no alarm traffic.
#
# This is a necessity, not a preference, and it was measured: starting os_mon
# whole inside the production jail raises
# `{set,{system_memory_high_watermark,[]}}` IMMEDIATELY (vjt, 2026-08-09).
# Turning the two services off is what keeps that alarm out of the log.
config :os_mon,
  start_memsup: false,
  start_disksup: false

import_config "#{config_env()}.exs"
