defmodule Grappa.Session.Server do
  @moduledoc """
  GenServer that owns one `(user_id, network_id)` upstream IRC session.

  Supervises one `Grappa.IRC.Client` (linked via `start_link`) which owns
  the TCP/TLS socket. Inbound parsed `Grappa.IRC.Message` structs arrive
  in this GenServer's mailbox as `{:irc, msg}` tuples; outbound
  protocol-level work (handshake on init, PONG on PING, JOIN on autojoin)
  is performed via the high-level `Grappa.IRC.Client` helpers.

  Registered under `{:via, Registry, {Grappa.SessionRegistry, key}}`, where
  `key` is `Grappa.Session.registry_key/2`, so the public `Grappa.Session.whereis/2`
  facade can resolve a pid from the internal identifiers (UUID +
  integer FK) that every authn'd request handler already has.

  ## Cluster 2 — A2 cycle inversion

  `init/1` is a pure data consumer: it takes the fully-resolved
  `t:Grappa.Session.start_opts/0` map (host / port / tls / nick /
  realname / sasl_user / password / auth_method / autojoin_channels
  / subject / subject_label / network_slug, plus network_id merged
  in by `Grappa.Session.start_session/3`) and does NO DB reads — no
  `Grappa.Accounts`, no `Grappa.Networks`, no `Grappa.Repo`,
  no `Grappa.Visitors`. The
  server-pick policy + credential resolution live on
  `Grappa.Networks.SessionPlan.resolve/1` (Networks owns the data, Session
  owns the connection).

  `:transient` restart replays the SAME cached opts the supervisor
  child spec captured at first start, BUT `init/1` re-resolves the
  plan from the DB on every invocation via the injected
  `refresh_plan` closure — credential / visitor row rotations
  (`update_nick/2`, `update_last_joined_channels/2`, operator
  config edits) propagate to live state on the very next restart.
  See `t:refresh_plan_check/0` for the contract + the Azzurra
  2026-05-27 incident driver.

  ## Phase 1 protocol scope

  This is the walking-skeleton implementation:

    * Upstream registration handshake (PASS, CAP LS, NICK, USER,
      AUTHENTICATE, CAP END) is owned by `Grappa.IRC.Client` —
      `init/1` drives the state machine per `:auth_method`.
    * Autojoin fires on `001 RPL_WELCOME`. Phase 5 hardens this to also
      handle `376 RPL_ENDOFMOTD` / `422 ERR_NOMOTD` and a watchdog
      timeout in case neither arrives.
    * `PRIVMSG` is the only inbound event that gets persisted to
      `Grappa.Scrollback` AND broadcast over `Phoenix.PubSub`. Other
      event types (`JOIN`, `PART`, `QUIT`, `NICK`, `MODE`, `TOPIC`,
      `KICK`) get a `Logger.info` line only — broadcasting them
      requires channel-membership tracking that lands in Phase 5.
    * No reconnect/backoff. A socket close stops the linked Client,
      which kills this Session via the link signal; the
      `DynamicSupervisor` restart policy (`:transient`) brings it back
      with a fresh socket. Phase 5 adds exponential backoff inside
      the Client's connect path.

  ## Wire shape (broadcast contract)

  PRIVMSG broadcasts emit `Grappa.Scrollback.Wire.message_payload/2`
  via `Grappa.PubSub.broadcast_event/2` on the per-(subject, network,
  channel) topic built via `Grappa.PubSub.Topic.channel/3`.
  `state.subject_label` is the first segment (sub-task 2h, generalized
  in Task 6.5) so multi-user + visitor instances cannot leak broadcasts
  across subjects — payload-level iso (decision G3 dropped `user_id`
  from the wire) needed routing-level iso to actually keep alice / vjt
  / visitor PubSub mailboxes separate.

  ## Outbound API (Task 9)

  `handle_call({:send_privmsg, target, body}, _, state)` persists a
  scrollback row with `sender = state.nick`, broadcasts on the
  per-channel PubSub topic, AND sends the PRIVMSG upstream — atomic
  from the caller's view, single source for the row + wire event.
  `{:send_join, [ch, …], key}` (a canonical-folded channel LIST — #382)
  / `{:send_part, ch, reason}` are upstream-only (channel-membership tracking
  lands in Phase 5 alongside JOIN/PART persistence).
  `{:send_statusmsg, target, body}` (issue 2179) is the same persist +
  broadcast + wire triple for a channel addressed at a MEMBERSHIP level
  (`@#chan`), differing only in that the row's key is peeled out of the
  target here rather than taken from it.
  """
  use GenServer, restart: :transient

  alias Grappa.{
    Accounts,
    ChannelDirectory,
    Dcc,
    E2eInbox,
    E2eKeys,
    E2eRequests,
    Log,
    Mentions,
    QueryWindows,
    Scrollback,
    ServerSettings,
    Session,
    SessionLog,
    Typespec,
    UserSettings,
    WSPresence
  }

  alias Grappa.Dcc.{Policy, Report, Transfer}
  alias Grappa.E2eRequests.Request, as: E2eRequest
  alias Grappa.E2eRequests.Wire, as: E2eRequestsWire
  alias Grappa.IRC.{AuthFSM, Client, CTCP, E2e, Identifier, Ignore, LineSplit, Message}
  alias Grappa.IRC.DCC.Offer
  alias Grappa.Net.SourceAliasManager
  alias Grappa.PubSub.Topic
  alias Grappa.Push.Triggers, as: PushTriggers
  alias Grappa.Scrollback.Wire

  alias Grappa.Session.{
    AutoReplyBudget,
    AwayState,
    Backoff,
    Broadcaster,
    DccOffers,
    Deps,
    DirectoryIngest,
    E2eKeyAnswers,
    E2ePacer,
    E2eReassembly,
    EventRouter,
    FloodAllowance,
    GhostRecovery,
    IdentityState,
    ISupport,
    KickRejoin,
    LinksAccum,
    ListModeAccum,
    ListModes,
    LusersAccum,
    ModeChunker,
    NSInterceptor,
    NumericRouter,
    PartCleanup,
    PerformList,
    Persistor,
    Presence,
    RecoverIdentity,
    RecoverProgress,
    WhoisAccum,
    WhowasAccum,
    WindowState
  }

  alias Grappa.Session.Wire, as: SessionWire

  require Logger

  @typedoc """
  A window reference — the `kind:` discriminator plus optional `target:` name.
  Used as the value type for `last_command_window` and `labels_pending` entries.
  The `kind:` closed set mirrors `NumericRouter.window_kind()`.

  Declared here (not in NumericRouter) because Session.Server owns the state;
  NumericRouter imports the type. Matching the exact shape lets NumericRouter
  pattern-match on it directly.
  """
  @type window_ref :: %{kind: NumericRouter.window_kind(), target: String.t() | nil}

  # issue 2388 — the pending-auth rendezvous window. It was 10s, sized for a
  # NickServ → +r round-trip that "even a sluggish ircd" should finish in <2s,
  # and so it also threw away a typed VISITOR IDENTIFY whose `+r` was merely
  # LATE: 29s measured in the #2380 investigation, and the password is
  # unrecoverable once dropped.
  #
  # The number is a CEILING, not an SLA — the same shape as #2380's
  # `@autojoin_defer_ms`: ~2× the measured slow case, and the normal case does
  # not pay it. The release signal is the NORMALIZED identity transition
  # (`:session_identity_changed, :acquired` → EventRouter's
  # `identity_secret_effects/2`), which commits the secret and cancels this
  # timer the moment it lands, whatever the source (`+r` umode, 900,
  # account-notify, 330). Only a slot no identity TRANSITION releases waits
  # the ceiling — no identity ever, or an IDENTIFY sent while already
  # identified — and on elapse the secret is STILL discarded: that is the
  # fail-safe that keeps a wrong password out of the visitor DB.
  #
  # No 401-NickServ early release here, unlike #2380's autojoin: there the
  # release fires JOINs, here it would DROP a secret, so the bounded side is
  # to wait. Copied into state at init (opts-overridable as a test seam),
  # like `autojoin_defer_ms`.
  @pending_auth_timeout_ms 60_000

  # 8s is the GhostRecovery 4-step round-trip budget (NICK_ → GHOST →
  # NickServ NOTICE → WHOIS → 401-vs-311). NickServ acknowledgements
  # are typically sub-second; an 8s ceiling protects against an upstream
  # services outage holding the FSM open indefinitely.
  @ghost_recovery_timeout_ms 8_000

  # issue 2253 — how long after 001 the bounded nick reclaim fires when the
  # registration landed on a nick other than the configured one.
  #
  # STRICTLY GREATER than `@ghost_recovery_timeout_ms`, and that is the whole
  # reason for the number. GhostRecovery's 8s timer is armed at the 433, which
  # necessarily PRECEDES the 001 this one is armed at, so a 12s delay past 001
  # cannot overlap the ghost window — the reclaim can never race the machine
  # that is already trying to win the same nick. Shrink this below 8s and that
  # guarantee is gone; the `ghost_recovery` arm in `reclaim_configured_nick/1`
  # is what keeps the test seam honest, not a substitute for the ordering.
  #
  # Opts-overridable (`:nick_reclaim_ms`) as a test seam, mirroring
  # `@connection_stable_ms` / `@autojoin_defer_ms`; production inherits this.
  @nick_reclaim_ms 12_000

  # issue 2656 — how often keepnick asks again for the configured nick while
  # the credential opts in. 30s is ZNC keepnick's own cadence (`CTimer(pMod,
  # 30, 0, …)`), read at the source; it is NOT measured on our networks. The
  # FIRST try is still `@nick_reclaim_ms` past 001 — that delay is an
  # ordering against the ghost window, and keepnick inherits it unchanged.
  # Opts-overridable (`:keep_nick_interval_ms`) as a test seam.
  @keep_nick_interval_ms 30_000

  # issue 2656 — the NICK-family refusals keepnick reads while one of its own
  # tries is in flight. 433/437 are swallowed when they name the target nick
  # (somebody holds it, or a nick delay); every other answer here is about
  # THIS session's standing and ends the attempt: 432 erroneous / Q:line /
  # RESV, 435 banned on a channel, 437 naming a CHANNEL (bahamut: banned or
  # moderated), 438 a `+d` channel or nick-flood, 484 IRCnet's restricted
  # client, 447 UnrealIRCd `+N`. See `keep_nick_refusal/2`.
  @keep_nick_refusals [432, 433, 435, 437, 438, 447, 484]

  # The same closed set as a type, built FROM the attribute so the two cannot
  # drift: `432 | 433 | … | 484`, the stop reasons a refusal can carry.
  @typep keep_nick_refusal_code :: unquote(Typespec.union(@keep_nick_refusals))

  # #581 — overall deadline for the recover-identity sequence (IDENTIFY →
  # +r → NICK → RECOVER/RELEASE → settle → NICK). Larger than the ghost
  # budget: it spans an IDENTIFY round-trip, the +r MODE echo, a NICK, an
  # optional services verb, the settle tick, and a final NICK. A blown
  # deadline fails the modal (never hangs it).
  @recover_timeout_ms 15_000

  # #581 — the post-verb settle tick. After RECOVER/RELEASE, wait this
  # long before the ONE final NICK (services need a beat to drop the
  # hold / kill the ghost). This is STEP TIMING, not a retry: a refused
  # final NICK is terminal (F2). Starting value — if it proves flaky it
  # is a FINDING to raise, not a number to inflate until green.
  @recover_settle_ms 800

  # #513b — /links in-flight window. A second `:send_links` within this many ms
  # of a still-pending one is REFUSED (rather than clobbering the un-keyed
  # accumulator and losing the first bundle); past it the pending is treated as
  # abandoned (a withheld 365 / 481-denial never clears `links_pending`) and a
  # fresh /links clobbers + re-sends. Measured round-trip is 15-17ms, so 10s is
  # ~600× the happy path — long enough to never refuse a legitimately-slow
  # reply, short enough that a stuck request self-heals on the next user retry.
  @links_stale_ms 10_000

  # issue 2430 — how often the session sweeps its offline queue
  # (`Grappa.E2eInbox`): drops what waited past the TTL and tells the
  # recipient. Hourly against a 7-day TTL, so a notice lands at most an hour
  # late; the first sweep runs at init. Issue 2486 hangs the sweep of the
  # incoming encrypted-chat requests past their 24 h on the same tick: cic
  # hides a banner at its deadline without waiting for it, so an hour late
  # only leaves the row in the table a little longer.
  @e2e_inbox_sweep_ms 60 * 60 * 1_000

  # #347 — deferred-autojoin fallback for `:nickserv_identify`. NickServ
  # IDENTIFY is sent async at 001 and the upstream sets the self `+r` umode
  # only AFTER 001/end-of-MOTD, so firing the autojoin JOINs on 001 races the
  # identify: +R (registered-only) channels reject the JOIN (477) and ChanServ
  # won't +o an unidentified user. We defer the JOINs until the EARLIEST of the
  # self-MODE +r echo (EventRouter's `:session_identity_changed, :acquired` —
  # NOT NickServ NOTICE-text parsing), a 401 for NickServ (the identify went
  # nowhere), OR this ceiling — bounded so a silent NickServ never hangs
  # autojoin (JOIN best-effort on elapse).
  #
  # issue 2380 — this was 500ms, sized for a `+r` that is never coming, and so
  # it also cut off a `+r` that was merely LATE: 29s measured on a reconnect
  # with slow services, every channel JOINed unidentified, a ChanServ kickban on
  # an access-list channel. A JOIN cannot be taken back by the later `+r`. The
  # number is now a CEILING, ~2× the measured slow case; the normal case does
  # not pay it, because the identity echo releases the JOINs the moment it lands
  # (70ms measured on a prompt reconnect). Only the "no identity ever" paths
  # wait it out, and those JOIN unidentified exactly as before, just later.
  #
  # Copied into state at init, so a hot deploy reaches a live session at its
  # next `init` — every reconnect, which is the only moment this timer runs.
  # Opts-overridable (`:autojoin_defer_ms`) as a test seam; production inherits
  # this default.
  @autojoin_defer_ms 60_000

  # Issue 2744 — how long the door holds a JOIN for the `+r`, counted from the
  # JOIN, or from 001 for one that arrived before it. Past it the JOIN goes
  # out unidentified. vjt's ruling (2026-12-17): a typed JOIN does not wait
  # out the 60 s above, which stays the BOOT set's ceiling — nobody is looking
  # at a boot JOIN, somebody is waiting for this one. The prompt `+r` (70 ms
  # measured, #2380) is well inside it; the 29 s one is not, and that JOIN
  # goes out unidentified as it did before issue 2744.
  #
  # Opts-overridable (`:held_join_ceiling_ms`) as a test seam, copied into
  # state at init like `autojoin_defer_ms`.
  @held_join_ceiling_ms 3_000

  # #100 — sustained-reconnect reset gate. On 001 RPL_WELCOME we arm a
  # `:connection_stable` timer instead of resetting the Backoff ladder
  # immediately; only if the Session survives `@connection_stable_ms`
  # does `Backoff.record_success/2` fire. A welcome-then-drop flap
  # crashes the Session (link EXIT from the dead Client) before the timer
  # elapses, so the timer dies with the process and the ladder keeps
  # climbing — the flap is paced instead of resetting to the 5s base
  # every cycle. Opts-overridable (`:connection_stable_ms`) as a test
  # seam. See `config :grappa, :session, connection_stable_ms:`.
  @connection_stable_ms Application.compile_env(
                          :grappa,
                          [:session, :connection_stable_ms],
                          60_000
                        )

  @typedoc """
  GH #417 — the away snapshot `SessionPlan.resolve/1` read back from the
  credential's `away_reason` / `away_since` columns, threaded into
  `init/1` opts. `{reason, since}` seeds `:away_explicit` (via
  `AwayState.restore_explicit/2`); `nil` boots `:present`.
  """
  @type restored_away :: {String.t(), DateTime.t()} | nil

  @typedoc """
  The KVIrc-style CTCP USERINFO profile (age/gender/location/languages/
  custom), threaded into `init/1` via `SessionPlan.base_plan/6`'s
  `:restored_profile` opt and updated live on a
  `{:credential_profile_changed, network_id, profile}` message from the
  `user_settings` bridge topic. `EventRouter`'s `{"USERINFO", _}` CTCP
  clause reads this straight off `state.profile` — no DB hit per query.

  Deliberately NOT `Grappa.Networks.Credential.profile()`: `Session`
  must not statically alias `Networks` (Networks already deps Session;
  the reverse closes a Boundary cycle — same reasoning as
  `away_persister`'s closure indirection above). The shape is
  duplicated, not shared, on purpose.
  """
  @type profile :: %{
          age: String.t() | nil,
          gender: :male | :female | :nonbinary | nil,
          location: String.t() | nil,
          languages: String.t() | nil,
          custom: String.t() | nil
        }

  @typedoc """
  Opaque function-reference indirection that lets `Session.Server`
  ask the producing context (Networks / Visitors) "re-resolve the
  fresh plan from the DB" without statically aliasing either module.
  Boundary-clean for the same reason as `visitor_committer` +
  `credential_failer`: both context boundaries already deps
  `Grappa.Session` for `stop_session`, so the reverse direction
  cannot be expressed without closing a cycle.

  Called at the top of `Session.Server.init/1` on EVERY init —
  both first boot AND `:transient` respawn. The closure returns
  `{:ok, plan}` where `plan` is the fresh `t:Grappa.Session.start_opts/0`
  the producer just re-derived from the current DB row(s); init then
  merges it over the cached opts via `Map.merge(opts, plan)` so DB
  values win on shared keys (`:nick`, `:autojoin_channels`,
  `:password`, `:host`, `:port`, `:tls`, etc) while opts-only keys
  (`:network_id`, `:notify_pid`, `:notify_ref`, test fixtures) survive.

  `{:error, :not_found}` replaces the prior `subject_row_present? ->
  false` branch — same `:ignore` semantics, strictly more
  informative shape (the producer says "row is gone" with the same
  call that would otherwise return the fresh plan).

  ## Why this matters — the zombie-respawn class of bug

  `DynamicSupervisor.start_child/2` caches the original child spec
  (`{Server, opts}`) at spawn time. A `:transient` restart replays
  the SAME cached opts — credential / visitor row changes in the DB
  do NOT propagate. Pre-`refresh_plan`, every restart re-registered
  upstream with the boot-time nick and the boot-time autojoin set,
  even if the user had `/NICK`ed away or joined channels since.

  Incident driver (2026-05-27 Azzurra): visitor connected as
  `kazam02`, `/NICK kazamobile` persisted (`visitors.nick` rotated),
  upstream `:ssl_closed` triggered restart, respawn used the cached
  `kazam02` + empty autojoin → zombie session, DB and live state
  divergent, no channels rejoined.

  The closure also subsumes the prior delete-race fix: if the
  operator removes the row between spawn and restart, `:not_found`
  ends the restart loop on the very first cycle (same outcome as
  the old `subject_row_present? -> false`).
  """
  @type refresh_plan_check :: (-> {:ok, map()} | {:error, :not_found})

  @typedoc """
  Per-channel window state (CP15 — event-driven windows). The Session
  Server is the single source of truth; cic projects from the live
  broadcasts on the USER topic (F1 — see `broadcast_window_state/2`)
  plus the per-channel cold-subscribe snapshot.

  Storage owned by `Grappa.Session.WindowState` (cluster #6 extraction).
  This typedef is the on-process atom shape; see that module for the
  full state-machine documentation.

  - `:joined` — own-nick JOIN echo received (B1).
  - `:failed` — server replied with a join failure numeric (B2).
  - `:kicked` — own-nick was the target of a KICK (B3).
  - `:parted` — currently unused (PART removes the entry entirely; cic
    derives `:archived` from absence + scrollback presence via B4 archive
    surface).
  - `:parked` — T32 disconnect/connect: connection is intentionally idle
    (B3 wires the broadcast).
  - `:pending` — outbound JOIN recorded as in-flight (CP17). Written
    by `record_in_flight_join/2`; cleared when the channel transitions
    to `:joined` / `:failed` / `:kicked` or removed on PART. Broadcast
    on `Topic.user/1` (NOT per-channel — chicken-and-egg: cic only
    subscribes to per-channel after seeing `:pending`).
  """
  @type window_state :: WindowState.window_state()

  @typedoc """
  In-flight JOIN tracking entry (CP15 B2). Recorded on every outbound
  JOIN — both cic-initiated `Session.send_join/4` calls and the 001
  RPL_WELCOME autojoin loop — keyed by `Identifier.canonical_target/1`
  (ASCII, #364/#525) of the channel so a 471/473/474/475/403/405 failure
  numeric can correlate even when the upstream echoes a case-folded
  channel name. The fold is A-Z-only (CASEMAPPING=ascii) — brackets
  `[ ] \\ ~` are NOT folded, so `#chan[1]`/`#chan{1}` stay DISTINCT
  windows. It beats a bare `String.downcase` because downcase
  Unicode-over-folds non-ASCII (`#CAFÉ`/`#café` would wrongly merge).

  - `channel` — case-preserved as written by the caller (the form we
    use when broadcasting `kind: "join_failed"`, so cic addresses the
    same window the user typed).
  - `at_ms` — `System.monotonic_time(:millisecond)` at insert time.
    Drives the lazy 30s TTL sweep on next insert.
  - `label` — labeled-response correlation tag if the upstream caps
    `labeled-response`; else `nil`. Layer 1 (label-match) and layer 2
    (channel-param fallback) per the impl plan Q8 resolution.
  """
  @type in_flight_join :: {channel :: String.t(), at_ms :: integer(), label :: String.t() | nil}

  @typedoc """
  Internal init arg — `t:Grappa.Session.start_opts/0` plus the
  `network_id` key `Grappa.Session.start_session/3` merges in. The
  `subject` field is already in `start_opts/0` (Task 6.5 — subject
  is no longer a separate positional, it's part of the resolved plan
  alongside `subject_label`).
  """
  @type init_opts :: %{
          required(:subject) => Grappa.Session.subject(),
          required(:subject_label) => String.t(),
          required(:network_id) => integer(),
          required(:network_slug) => String.t(),
          required(:nick) => String.t(),
          required(:ident) => String.t(),
          required(:realname) => String.t(),
          required(:sasl_user) => String.t(),
          required(:auth_method) => AuthFSM.auth_method(),
          required(:password) => String.t() | nil,
          # GH #1044 — the server `PASS` secret, the second of the credential's
          # two. OPTIONAL for the same reason as `:tls_verify` above: a live
          # pre-#1044 plan map survives a hot reload without it, and
          # `client_opts/1` reads it with a nil default, which is the posture
          # every row had before the slot existed.
          optional(:server_pass) => String.t() | nil,
          required(:autojoin_channels) => [String.t()],
          required(:host) => String.t(),
          required(:port) => :inet.port_number(),
          required(:tls) => boolean(),
          # #1677 — per-server certificate-verification posture, from the same
          # plan row as `:tls`. OPTIONAL because a live pre-#1677 plan map
          # survives a hot reload without it; `client_opts/1` reads it with a
          # `true` default, which is the STRICT direction, so the missing key
          # can only over-verify.
          optional(:tls_verify) => boolean(),
          # #543 INC-4 — mode 2 (`static_mapping_with_reservations`) may
          # resolve `{:hold, reason}` (no derivable source); `init/1`
          # intercepts it (parked-with-reason) and never reaches `do_init`.
          required(:source_address) => String.t() | nil | {:hold, atom()},
          # #543 INC-6 — the derived `::cb` alias to acquire/release for this
          # session's upstream lifetime (equals `source_address` when set), or
          # absent/nil for a non-derived source. Pre-computed by
          # `Networks.SessionPlan` via `Vhosts.derived_source?/2`.
          optional(:managed_source_alias) => String.t() | nil,
          optional(:notify_pid) => pid(),
          optional(:notify_ref) => reference(),
          optional(:visitor_committer) => Deps.visitor_committer(),
          optional(:visitor_password_rotator) => Deps.visitor_password_rotator(),
          optional(:visitor_nick_persister) => Deps.visitor_nick_persister(),
          optional(:credential_failer) => Deps.credential_failer(),
          # #1675 — non-terminal link-state reporter; BOTH subject tags
          # inject it (the `connection_state` write set is subject-blind).
          optional(:link_state_reporter) => Deps.link_state_reporter(),
          optional(:credential_committer) => Deps.credential_committer(),
          optional(:registration_committer) => Deps.registration_committer(),
          optional(:last_joined_persister) => Deps.last_joined_persister(),
          # #581 — visitor-only reader for the /recover secret source (user
          # plans omit it; recover is visitor-only).
          optional(:recover_source) => Deps.recover_source(),
          # GH #417 — persist/restore the EXPLICIT away across crash/reconnect.
          # User-only (visitor plans omit both).
          optional(:away_persister) => Deps.away_persister(),
          optional(:restored_away) => restored_away(),
          # KVIrc-style CTCP USERINFO profile snapshot — BOTH subjects
          # (unlike away, this isn't user-only). Omitted opt boots an
          # all-nil profile (`empty_profile/0`).
          optional(:restored_profile) => profile(),
          # Issue 2657 — the kick-rejoin opt-in snapshot, BOTH subjects. An
          # omitted opt boots `:off`, the column default.
          optional(:restored_kick_rejoin) => KickRejoin.config(),
          # M3a — the credential's own avatar, absolute URL (already
          # `nil`-safe: `Grappa.Networks.Wire.avatar_url/1` returns `nil`
          # when unset). Same both-subjects, omitted-boots-nil shape as
          # `:restored_profile` above.
          optional(:restored_avatar_url) => String.t() | nil,
          optional(:query_window_open?) => EventRouter.query_window_open?(),
          # issue 2137 — REQUIRED; kept in step with the
          # `Grappa.Session.start_opts/0` twin.
          required(:refresh_plan) => refresh_plan_check(),
          # #100 sustained-reconnect reset gate — test seam. Production
          # omits it and inherits `@connection_stable_ms`.
          optional(:connection_stable_ms) => pos_integer(),
          # #347 deferred-autojoin fallback window — test seam. Production
          # omits it and inherits `@autojoin_defer_ms`.
          optional(:autojoin_defer_ms) => pos_integer(),
          # issue 2744 ceiling on a JOIN the door holds — test seam. Production
          # omits it and inherits `@held_join_ceiling_ms`.
          optional(:held_join_ceiling_ms) => pos_integer(),
          # issue 2388 pending-auth ceiling — test seam. Production omits it
          # and inherits `@pending_auth_timeout_ms`.
          optional(:pending_auth_timeout_ms) => pos_integer(),
          # issue 2253 bounded nick-reclaim delay — test seam. Production
          # omits it and inherits `@nick_reclaim_ms`.
          optional(:nick_reclaim_ms) => pos_integer(),
          # issue 2656 keepnick re-arm cadence — test seam. Production omits it
          # and inherits `@keep_nick_interval_ms`.
          optional(:keep_nick_interval_ms) => pos_integer(),
          # GH #189 — on-connect perform list + its `$oper_pass` secret,
          # decrypted plaintext from the credential (nil when unset). Run at 001
          # before the built-in identify and before autojoin. The `$nickserv_pass`
          # variable still expands, but #124 collapsed its VALUE onto the
          # credential password (`pending_password`) — there is no second secret
          # to thread any more.
          optional(:perform_list) => String.t() | nil,
          optional(:oper_pass) => String.t() | nil,
          # issue 2656 — the credential's keepnick switch (omitted = off).
          # Kept in sync with the `Grappa.Session.start_opts/0` twin.
          optional(:keep_nick) => boolean()
        }

  @type t :: %{
          subject: Grappa.Session.subject(),
          subject_label: String.t(),
          network_id: integer(),
          network_slug: String.t(),
          nick: String.t(),
          # #885 — the nick this session was CONFIGURED with (`opts.nick`,
          # i.e. the credential's `nick` column). Never mutated: `nick` above
          # is the LIVE nick and every rename path moves it (`on_own_nick_change/2`
          # lists the three obligations that ride that trigger), so after a 433
          # fallback, a services rename or a `/nick` the two diverge — and it is
          # precisely then that `$nick` in the perform list has to still name the
          # ACCOUNT. Read via `configured_nick/1`, never dot-access.
          configured_nick: String.t(),
          members: %{String.t() => %{String.t() => [String.t()]}},
          seeded_channels: MapSet.t(String.t()),
          topics: %{String.t() => EventRouter.topic_entry()},
          channel_modes: %{String.t() => EventRouter.channel_mode_entry()},
          # Cluster `channel-created-notice` 2026-05-13 — per-channel
          # creation timestamp from 329 RPL_CREATIONTIME. Lifecycle
          # mirrors `topics` (populated on JOIN-time numeric, dropped on
          # self-PART/self-KICK). Empty map until first 329 lands;
          # Azzurra/Bahamut historically don't emit 329 so this stays
          # empty for that network. Wire event `channel_created` carries
          # the DateTime (via SessionWire.channel_created/3) so cic's
          # `channelCreated` store seeds JoinBanner's "Channel was created
          # on …" line.
          channels_created: %{String.t() => DateTime.t()},
          userhost_cache: EventRouter.userhost_cache(),
          # The ceiling on answers this session emits on a stranger's
          # command (CTCP VERSION/PING). Read with a `Map.get` default so a
          # process hot-reloaded across the field's introduction answers
          # instead of KeyError-crashing (the #216 contract).
          auto_reply_budget: AutoReplyBudget.t(),
          # M2 — network-wide cache of what THIS session has learned about
          # peers' CTCP USERINFO profile (currently just `:gender`), via a
          # query WE sent. Same lifecycle as `userhost_cache` (evicted on
          # QUIT/PART/KICK/NICK) and same key fold (`normalize_nick/2`).
          # Presence in this map (even with `gender: nil`) means "already
          # queried this session" — the lazy-query trigger's dedup gate.
          peer_profile_cache: EventRouter.peer_profile_cache(),
          # M2 — the subject's `show_peer_profiles` opt-in, read by `init/1`
          # (mirrors `auto_away_debounce_ms`). `false` means the lazy CTCP
          # USERINFO/AVATAR query never fires for this session.
          show_peer_profiles: boolean(),
          # CP15 B1 + cluster #6 extraction: per-channel window state
          # bundle (states + failure_reasons + failure_numerics +
          # kicked_meta in one struct). Sibling to `members` —
          # identical lifetime + supervision (in-process struct,
          # derived on boot from autojoin's natural transition flow
          # per Q5; no persistence). CP17 made `:pending` explicit
          # (written by `record_in_flight_join/2`); self-JOIN echo
          # writes :joined; B2 adds :failed, B3 adds :kicked /
          # :parted / :parked. Absence after PART = :archived (derived
          # externally by cic from the archive surface, B4). See
          # `Grappa.Session.WindowState` for the full state machine.
          window_state: WindowState.t(),
          # issue 2089: DCC SEND offers held awaiting the operator's
          # consent, keyed by minted handle. Memory only and deliberately
          # so — an offer names a live TCP endpoint of the peer's and is
          # worth nothing once this process dies, so a crash reaps it for
          # free. See `Grappa.Session.DccOffers`, whose `defstruct` is on
          # `HotReload.LongLivedModules` `@state_helpers` for that reason:
          # a field-add here is a state-shape change for every live
          # session and must earn a COLD deploy.
          dcc_offers: DccOffers.t(),
          # issue 2430: inbound E2E fragments waiting for the rest of their
          # message. Memory only, deliberately: an incomplete message is
          # discarded by the protocol anyway, so a crash that loses it has
          # the outcome a timeout would have had. The sweep timer is armed
          # while anything is buffered, and only to free the memory —
          # `E2eReassembly.expire/2` runs before every fragment as well.
          e2e_reassembly: E2eReassembly.t(),
          e2e_reassembly_timer: reference() | nil,
          # issue 2430: outbound E2E lines waiting for their recipient's
          # FLUD window or for room in the connection's fake-lag bank (see
          # `Grappa.Session.E2ePacer`), and the timer of the next release.
          e2e_pacer: E2ePacer.t(),
          e2e_pacer_timer: reference() | nil,
          # issue 2430: the hourly sweep of the offline queue
          # (`Grappa.E2eInbox`), and the messages the queue REFUSED since the
          # last one, per folded sender: `{raw nick, count}`. The sweep tells
          # the recipient about both, then empties this. Memory only: a crash
          # loses the counts of refused messages, never a stored message.
          e2e_inbox_timer: reference() | nil,
          e2e_unqueued: %{{String.t(), String.t()} => {String.t(), String.t(), pos_integer()}},
          # issue 2430: the KEYS answers grappa sent for the subject, per
          # nick and in all (`Grappa.Session.E2eKeyAnswers`), so a stranger
          # can neither drain the bundle nor the connection's bank. Memory
          # only: a crash grants fresh limits, never a key twice.
          e2e_key_answers: E2eKeyAnswers.t(),
          # CP15 B2: in-flight JOINs awaiting upstream confirmation
          # (self-JOIN echo) or failure numeric (471/473/474/475/403/405).
          # Keyed by lowercase channel so the failure-numeric correlation
          # is case-insensitive per RFC 2812 §2.2; entry is stripped on
          # either resolution. Lazy 30s TTL sweep on next insert keeps the
          # map bounded under upstream silence.
          in_flight_joins: %{String.t() => in_flight_join()},
          # #116: channels for which we sent a ChanServ INVITE after a
          # 473/475 autojoin failure, keyed lowercase. Monotonic per
          # session (never cleared) — doubles as the one-attempt-per-
          # channel dedupe. Read via Map.get / written via Map.put so a
          # HOT code-reload of a pre-#116 process (state map lacks the
          # key) does not crash — same defensive contract as
          # in_flight_joins (event_router.ex:1323).
          awaiting_invite: MapSet.t(String.t()),
          # Issue 2657 — the credential's kick-rejoin opt-in
          # (`KickRejoin.config/0`), booted from the plan's
          # `:restored_kick_rejoin` and re-tuned live by
          # `{:credential_kick_rejoin_changed, network_id, _}`. Read again when
          # a rejoin's delay ends, so switching it off inside the delay cancels.
          kick_rejoin: KickRejoin.config(),
          # Issue 2657 — the self-KICK stamps the kick-loop guard counts, per
          # folded channel (`KickRejoin.kicks/0`), recorded on every self-KICK
          # whether or not the opt-in is on. Memory only: a crash forgets the
          # count, and the respawn rejoins through the #2317 plan regardless.
          kicks: KickRejoin.kicks(),
          auth_method: AuthFSM.auth_method(),
          # The boot set: `merge_autojoin(autojoin_channels,
          # last_joined_channels)` as `init/1` read it, folded. Narrowed by a
          # PART (issue 2721, `drop_from_autojoin/2`), which takes the channel
          # out of both columns; never widened by a JOIN (see `queued_joins`).
          # An admin edit of `autojoin_channels` does not reach it: the edit
          # takes effect at the next `init/1` (issue 2724).
          autojoin: [String.t()],
          # #347 — deferred-autojoin fallback window (config default
          # @autojoin_defer_ms, opts-overridable for tests) + the one-shot
          # latch timer. Non-nil timer = JOINs deferred (waiting on the +r
          # self-MODE echo or this fallback); nil = fired already / never
          # deferred (SASL/:none fire on 001). Every session that expects an
          # identify arms it at 001, empty plan included, and the door holds
          # its JOINs while it is set (issue 2744, `deferring/1`), each for
          # `held_join_ceiling_ms` at most. See `maybe_autojoin_or_defer/1`.
          autojoin_defer_ms: pos_integer(),
          autojoin_defer_timer: reference() | nil,
          held_join_ceiling_ms: pos_integer(),
          # issue 2114 / issue 2703 / issue 2744 — JOINs the door accepted
          # before `:ready` (`link_phase/1`), held for the join plan,
          # oldest-last (prepend + reverse at flush), one entry per
          # network-folded channel with its optional +k key. They stay out of
          # `state.autojoin`, the boot set: folding user intent into it would
          # also hand it to `maybe_request_chanserv_invite/3`'s `in_autojoin?`
          # gate, which is a different question. Emptied by
          # `fire_join_plan/1`, or entry by entry at the door's ceiling
          # (`release_held_joins/2`). Read via `Map.get` — a live pre-2114 process
          # hot-reloaded mid-session has no such key.
          queued_joins: [{String.t(), String.t() | nil}],
          client: pid() | nil,
          # #550 — the upstream peer the live socket connected to, captured
          # once from the Client at connect (`{:irc_peer, _}`) and invalidated
          # on client EXIT + the next connect attempt. Cached (not re-derived
          # per read) because it is immutable for the connection's lifetime;
          # `nil` in every not-connected window is the honest degraded signal
          # the admin Sessions inventory surfaces. Address stored as a string
          # (`:inet.ntoa/1`) at capture so the read side stays format-free.
          peer_address: String.t() | nil,
          peer_port: :inet.port_number() | nil,
          # #474 B — the dialled transport's TLS posture (from the resolved
          # plan); immutable for the session. Read alongside peer_address +
          # the +r umode by `handle_call({:connection_info}, ...)`.
          tls: boolean(),
          notify_pid: pid() | nil,
          notify_ref: reference() | nil,
          pending_auth: nil | {String.t(), integer()},
          pending_auth_timer: reference() | nil,
          # issue 2388 — the pending-auth CEILING (config default
          # `@pending_auth_timeout_ms`, opts-overridable for tests), copied
          # into state at init. Read via `Map.get` (hot-reload). See
          # `stage_pending_auth/2`.
          pending_auth_timeout_ms: pos_integer(),
          pending_registration_secret: String.t() | nil,
          pending_password: String.t() | nil,
          # issue 2380 — the built-in identify a drifted 001 welcome held for
          # the configured nick, sent on the reclaim's NICK echo. Read via
          # `Map.get` (hot-reload). See `maybe_builtin_identify/4`.
          deferred_identify_secret: String.t() | nil,
          # GH #1044 — whether a NickServ secret was staged at init. Survives
          # the one-shot clearing of `pending_password` above, which is the
          # only reason it exists; see `identify_expected?/1`.
          nickserv_secret_staged?: boolean(),
          # GH #189 — the on-connect perform list (raw text) + its `$oper_pass`
          # secret, decrypted plaintext threaded from the credential at boot.
          # Read at 001 by `run_perform_and_identify/2`. nil when unset.
          perform_list: String.t() | nil,
          oper_pass: String.t() | nil,
          # #1390 — the ten injected callbacks, bundled. See `Deps`.
          deps: Deps.t(),
          ghost_recovery: GhostRecovery.t() | nil,
          ghost_timer: reference() | nil,
          # #676 h14 — the `nick_fallback` advisory built at 001 but held
          # back while `ghost_recovery` is in flight, because the rename it
          # describes may be about to be undone. Released at either failure
          # terminal, dropped on success. Nil whenever no ghost is armed.
          parked_nick_fallback: {:persist, atom(), map()} | nil,
          # #581 — the visitor "recover my identity" FSM + its two timers
          # (overall deadline + the post-verb settle tick). All nil unless
          # a recovery is in flight; the FSM is a sibling to
          # `ghost_recovery`, driven by `advance_recover/2`.
          recover_identity: RecoverIdentity.t() | nil,
          recover_timer: reference() | nil,
          recover_settle_timer: reference() | nil,
          away_state: AwayState.t(),
          profile: profile(),
          avatar_url: String.t() | nil,
          auto_away_timer: reference() | nil,
          # #671 — the auto-away debounce window (ms), read by `init/1` (the
          # subject's #348 preference over the site default). `:disabled`
          # (#348) means auto-away is off for this subject: the arm site
          # arms nothing rather than arming a very long timer.
          auto_away_debounce_ms: pos_integer() | :disabled,
          # issue 2150 — the reason sent with the automatic `AWAY`, read by
          # `init/1` next to the window above and re-tuned live
          # by `{:auto_away_reason_changed, _}`. Always a binary: the
          # resolver substitutes `AwayState.auto_away_reason/0` when the
          # subject stored none, so no consumer has a nil case to handle.
          auto_away_reason: String.t(),
          # #1894 — the suffix appended to the nick on auto-away, `nil` when
          # the subject has not switched the rename on (the default). Sits
          # next to the reason above and is re-tuned live by the same bridge
          # topic, via `{:away_nick_suffix_changed, _}`.
          away_nick_suffix: UserSettings.away_nick_suffix(),
          # #1894 — the nick to send ourselves back to when the away clears,
          # `nil` whenever no away rename of ours is outstanding.
          #
          # It is a STORE and not a derivation, and the difference is one
          # corner: stripping the suffix off `state.nick` would look like
          # the same answer, and gives the wrong one for a subject whose
          # real nick ALREADY ends in their suffix (`pippo-away` with
          # `-away` set) on a cycle where the rename did not land — there
          # the strip invents a rename that never happened and walks them
          # to `pippo`. Once we have renamed, `state.nick` holds the
          # decorated nick and nothing else in the process remembers the
          # bare one, so this duplicates no existing state.
          away_nick_restore: String.t() | nil,
          # S4.2: IRCv3 caps confirmed active by upstream CAP ACK. Keys are
          # lowercase cap names (e.g. "labeled-response"). Empty until the
          # upstream ACKs at least one cap. Added on ACK and retired on a
          # registered-phase CAP DEL (2097): until then this set only ever
          # grew, so an upstream that withdrew a capability mid-session left
          # us acting on a bit that had stopped being true. Every reader
          # derives from the set at call time (the `labeled-response` gate in
          # `prepare_label/2`, `IdentityState`'s account axis), so retiring
          # the name IS the teardown for both. A CAP NEW does NOT add: it
          # advertises that a cap became AVAILABLE, and enabling one still
          # takes a CAP REQ and its ACK.
          caps_active: MapSet.t(String.t()),
          # S4.2: in-flight label → origin_window correlations for the
          # `labeled-response` cap. Entries are removed on the labeled numeric
          # arriving (see handle_numeric_with_routing/2). S10: a withheld
          # labeled reply (dropped line / non-conforming ircd) would otherwise
          # strand the entry for the process lifetime, so `labels_pending_at`
          # stamps each prime and the next prime sweeps entries older than
          # @pending_ttl_ms — same lazy-TTL bound as `in_flight_joins`. Kept
          # as a sibling stamp map so the value stays a pristine `window_ref()`
          # (NumericRouter's closed type). NOT persisted across crashes.
          labels_pending: %{String.t() => window_ref()},
          # S10: monotonic-ms prime stamp for each `labels_pending` label,
          # driving the lazy TTL sweep. Swept + written in lockstep with
          # `labels_pending` (prime in `prepare_label/2`, drop in the labeled-
          # numeric drain) so the two never diverge. Read via Map.get /
          # written via Map.put (NOT map-update) so a HOT reload of a pre-S10
          # process — whose state map lacks this key — does not crash; same
          # defensive contract as `awaiting_invite` / `in_flight_joins`.
          labels_pending_at: %{String.t() => integer()},
          # S4.3: last window that originated a cicchetto command. Updated
          # on every `:send_*` call that carries an origin_window. Used by
          # NumericRouter as the `:active` fallback when labeled-response
          # is unavailable and param-derived routing returns {:active, nil}.
          # `nil` until the user issues the first command in this session.
          last_command_window: window_ref() | nil,
          # #216: per-network capability table parsed from 005 RPL_ISUPPORT.
          # Broadcast to cic (the `/mode` modal drives its available toggles
          # from it) AND read by EventRouter's MODE-string walkers (single
          # source of truth for per-user vs channel modes + param arity —
          # replaces the former hardcoded event_router constants). Since
          # #1390 it also carries `MODES=` and `LINELEN=`, which used to sit
          # here as two loose integers with a scanner of their own: one 005,
          # one parse, one merge rule. `ModeChunker` and `LineSplit` read
          # them through `ISupport.modes/1` / `ISupport.linelen/1`. Defaults
          # to `ISupport.default/0` (bahamut/Azzurra values) until a 005
          # arrives. See `Grappa.Session.ISupport`.
          isupport: ISupport.t(),
          # #247: authoritative /notify presence map for this session,
          # keyed by ASCII-folded nick (#121/#525) — `:unknown` until the first
          # MONITOR/WATCH report after arm. Seeded from `Grappa.Notify`
          # at end-of-MOTD (376/422 — post-005, when the mechanism pick
          # is known; 001 is too early). Dies with the process: a
          # reconnect gets a fresh seed + re-arm, which is the whole
          # point of server-side /notify.
          presence: Presence.state_map(),
          # #247: end-of-MOTD arm latch. An explicit /motd re-fires
          # 376 mid-session — without the latch that would re-send the
          # full MONITOR/WATCH arm burst on every /motd.
          presence_armed: boolean(),
          # #247 — the RESOLVED watch mechanism for this connection.
          # `nil` until the end-of-MOTD arm; advertised 005 pick, or the
          # optimistic WATCH default that the 421 fallback chain may
          # downgrade to MONITOR and finally `:none` (review 2026-07-19:
          # /notify must work on ircds that support WATCH but don't
          # advertise it).
          presence_mechanism: ISupport.presence_mechanism() | nil,
          # #162 / issue 2294: the /ignore entries for THIS network — a
          # normalised `nick!user@host` glob and an optional glob over the
          # message text. Loaded from UserSettings at init and re-synced on
          # every mutation, so EventRouter's delivery filter stays a pure
          # read of state — no IO on the inbound hot path.
          ignores: [Ignore.compiled()],
          # #1946: the ISON polling loop. `presence_poll_ref` is the armed
          # timer (nil when the mechanism is not `:ison`, or when the watch
          # list is empty — an empty list arms nothing at all).
          # `presence_sweep` is the in-flight sweep: how many `303` replies
          # are still expected and the union of the names seen so far. It is
          # nil between sweeps, and a sweep still in flight when the next tick
          # fires is DISCARDED rather than merged — an incomplete sweep must
          # diff nothing.
          presence_poll_ref: reference() | nil,
          presence_sweep:
            %{
              expected: pos_integer(),
              received: non_neg_integer(),
              # A LIST, not a MapSet: MapSet is opaque, and embedding one in
              # this map type leaks that opacity into every function that
              # returns state (dialyzer rejects it). The set is built inside
              # `Presence.sweep_reports/2`, where it never crosses a boundary.
              online: [String.t()]
            }
            | nil,
          # #229: per-session USER-mode set (the operator's own umodes on
          # this network) — a sorted list of single-letter strings. Seeded
          # by the 221 RPL_UMODEIS reply to the bare `MODE <selfnick>` query
          # grappa issues at 001, and folded on every self-MODE echo. Unlike
          # channel_modes (per-channel), umodes are per-session; broadcast to
          # cic as `umode_changed` on Topic.user for the `/mode <nick>` modal.
          # Defaults to `[]` until the 221 arrives.
          umodes: [String.t()],
          # #388: the services ACCOUNT name this session is logged in as, or
          # nil when logged out. Seeded by IRCv3 `account-notify` (inbound
          # `ACCOUNT`, with `*` normalized to nil) and by a self-targeted 330
          # RPL_WHOISLOGGEDIN. This is the FLAVOUR-AGNOSTIC half of the
          # identity signal: solanum/atheme networks have no registered
          # umode, so on those it is the only evidence an identify landed.
          # Never read directly for an identity verdict — ask
          # `IdentityState.identified?/1`, which folds it with the umode axis.
          account: String.t() | nil,
          # #388: the network's operator-set NickServ services flavour,
          # injected at spawn by `Networks.SessionPlan.base_plan/6` (shared by
          # user + visitor plans). Its ONLY job in the session is telling
          # `IdentityState` which umode letter means "registered": lowercase
          # `r` everywhere by default, uppercase `R` on OFTC — where the
          # lowercase letter is an unrelated oper notice mode. nil for a
          # network the operator never classified (treated as the default).
          services_flavor: atom() | nil,
          # #249: per-session SUPPORTED user-mode set — the umode letters the
          # server advertises in 004 RPL_MYINFO (param index 3), a sorted list
          # of single-letter strings. Unlike `umodes` (the operator's ACTIVE
          # set from 221), this is the AVAILABILITY set that drives the cic
          # `/umode` modal's togglable letters (the umode analogue of #216's
          # `isupport` CHANMODES for channels). Broadcast to cic as
          # `supported_umodes_changed` on Topic.user. Defaults to `[]` until
          # the 004 arrives.
          supported_umodes: [String.t()],
          # #215 session-lifecycle log — `started_at` stamps process spawn
          # (init/1); `connected_at` stamps the upstream TCP/TLS connect
          # (`:irc_connected`), nil until then. `disconnected` duration is
          # `now - (connected_at || started_at)` — connection uptime when we
          # ever connected, process uptime when we died pre-connect.
          started_at: DateTime.t(),
          connected_at: DateTime.t() | nil,
          # issue 2097 — stamped on 001 RPL_WELCOME, nil until then. Read
          # ONLY through `registered/1` (issue 2728), the one "has the network
          # registered us" question: the verb gate, the JOIN hold, PART, the
          # keepnick arm, the live-nick publish, and the CAP NEW re-REQ, which
          # must never fire while `AuthFSM` still has a CAP REQ outstanding.
          # An ACK we elicit during negotiation is indistinguishable, to the
          # FSM, from the ACK of ITS request: `auth_fsm.ex` matches ACK in the
          # three `:awaiting_cap_ack*` phases, finds no "sasl" in our blob and
          # calls `cap_unavailable/1` — which CRASHES the session on
          # `auth_method: :sasl` and silently drops SASL on `:auto`. The FSM
          # phase lives in the Client process, so this stamp is the cheapest
          # thing Session.Server can read to know that window has closed.
          # A force-reloaded pre-2097 process has no such key; `registered/1`
          # reads that as registered (issue 2703's rule).
          registered_at: DateTime.t() | nil,
          # #1088 — EVERY accumulator below that is primed by a `:send_*`
          # request also carries a `:reply_to` key: the `socket_ref` of the
          # WebSocket that asked, or `nil`. It is routing metadata, not
          # payload — the drain lifts it into the effect's last element and
          # `apply_effects` addresses the bundle with it, while the wire
          # builders extract their fields explicitly so it never reaches the
          # client (same invisibility as `:__primed_at_ms`). The effect-shape
          # comments below name the pre-#1088 arity; the current union is
          # `t:Grappa.Session.EventRouter.effect/0`, which is the SSOT.
          # `lusers_pending` is the one exception — see the `:lusers_bundle`
          # arm of `apply_effects/2` for why it keeps the fan-out.
          #
          # C2 — per-target WHOIS accumulator. Keyed by lowercased target
          # nick. Entry shape (all fields optional except target_display):
          # `%{target_display, user, host, realname, server, server_info,
          # is_operator, idle_seconds, signon, channels}`. Populated by
          # EventRouter on 311/312/313/317/319 and drained by 318
          # RPL_ENDOFWHOIS into a `{:whois_bundle, target, accum}` effect.
          # Bounded by in-flight /whois commands (typically 0-1 at a time)
          # AND a lazy @pending_ttl_ms sweep (S10) — a withheld 318 can't
          # strand the entry. Each value carries an internal `:__primed_at_ms`
          # stamp (invisible to the wire builder's explicit field extraction).
          whois_pending: %{String.t() => WhoisAccum.t()},
          # CP22 cluster B — per-target WHO accumulator. Keyed by
          # lowercased target channel. Entry shape:
          # `%{target_display: String.t(), replies: [map()]}` where each
          # reply is `%{nick, modes, user, host, server, hops, realname}`.
          # Populated by EventRouter on 352 RPL_WHOREPLY and drained by
          # 315 RPL_ENDOFWHO into N+1 `{:persist, :notice, attrs}` effects
          # (one per reply + one EOF terminator), routed to the target
          # channel if joined or `$server` otherwise. Bounded by in-flight
          # /who commands (typically 0-1 at a time) AND the S10 lazy
          # @pending_ttl_ms sweep (withheld 315 can't strand the entry).
          who_pending: %{String.t() => map()},
          # P-0d — pending LUSERS accumulator. Bahamut emits a fixed
          # sequence (251 → 252 → 253? → 254 → 255 → 265 → 266) on connect-
          # welcome AND on operator-issued /lusers; there's NO terminator
          # numeric. Implicit-end strategy: any non-LUSERS-class numeric
          # flushes the accumulator into a `:lusers_bundle` effect.
          # `nil` = no bundle in progress (idle); the map starts on the
          # first LUSERS numeric and fills until flush. NOT persisted
          # across crashes — operator types /lusers to refresh.
          lusers_pending: LusersAccum.t() | nil,
          # #238/#513 — pending LINKS topology accumulator. Un-keyed (one
          # topology per network, like LUSERS) but PRIMED on `:send_links`
          # (unlike LUSERS): `nil` = idle, `%{entries: [...], mask: mask,
          # requested_at: ms}` = an explicit /links is in flight. The prime
          # gate makes an unsolicited 364/365 a no-op (an ircd never emits
          # LINKS unrequested). 364 RPL_LINKS appends a `%{server, linked_to,
          # hopcount, description}` entry; 365 RPL_ENDOFLINKS emits
          # `{:links_bundle, accum}` — carrying `mask` so cic splits "mask
          # matched nothing" from "topology restricted" (#513a) — and clears
          # to nil. `requested_at` is a `System.monotonic_time(:millisecond)`
          # stamp used to gate re-priming (#513b): a second /links WHILE one
          # is in flight is REFUSED (`{:error, :links_in_flight}`) instead of
          # clobbering the accumulator — the pre-#513 unconditional clobber
          # dropped the first request's bundle on the floor (two /links within
          # ~15ms → second silently lost, ordering inherent in the un-keyed
          # accumulator). The clobber REMAINS the recovery for a withheld 365
          # or a 481-denied request (neither clears links_pending), but is now
          # GATED on staleness: past `@links_stale_ms` the pending is treated
          # as abandoned and a fresh /links clobbers + re-sends. So restricted
          # networks are never bricked. NOT persisted across crashes.
          links_pending: LinksAccum.t() | nil,
          # #127 — per-source server-text-reply accumulators, primed by
          # `:send_info` / `:send_version` / `:send_motd`. `nil` = idle (no
          # explicit request in flight); `%{lines: [...]}` = collecting the
          # reply burst. EventRouter folds the INFO/MOTD burst and drains ONE
          # `{:server_reply, source, lines}` modal effect on the terminator
          # (374 / 376|422 / 351). The pending flag is what distinguishes an
          # explicit /motd (→ modal) from the connect-time MOTD (→ $server);
          # unset for INFO/VERSION means the reply falls back to $server.
          # NOT persisted across crashes.
          info_pending: nil | map(),
          version_pending: nil | map(),
          motd_pending: nil | map(),
          admin_pending: nil | map(),
          # #140 — pending NAMES accumulators keyed by lowercased target
          # channel. Set up on `:send_names`; 353 RPL_NAMREPLY rows append
          # their `[prefix]nick` tokens into the entry; 366 RPL_ENDOFNAMES
          # drains it into ONE ephemeral `{:names_reply, channel, roster}`
          # effect (broadcast on the user topic, NOT persisted — mirror of
          # the whois_pending accumulator). The drain is gated on a pending
          # entry, so a bare JOIN seeds members without opening a modal.
          # Bounded also by the S10 lazy @pending_ttl_ms sweep (withheld 366
          # can't strand the entry). NOT persisted across crashes.
          names_pending: %{String.t() => map()},
          # P-0c — pending WHOWAS accumulators keyed by lowercased target
          # nick. Set up on `:send_whowas`; 314 RPL_WHOWASUSER appends an
          # entry `%{user, host, realname}` to `entries`; 312 (gated for
          # WHOWAS in EventRouter) merges `server` + `logoff_time` into
          # the LAST entry; 369 RPL_ENDOFWHOWAS emits `{:whowas_bundle,
          # target, accum}` and 406 ERR_WASNOSUCHNICK emits a bundle with
          # `not_found: true`. Bounded by in-flight /whowas commands
          # (typically 0-1 at a time) AND the S10 lazy @pending_ttl_ms sweep
          # (withheld 369/406 can't strand the entry). NOT persisted.
          whowas_pending: %{String.t() => WhowasAccum.t()},
          # #376/#1251 — pending channel LIST-MODE accumulators keyed by
          # `{FOLDED channel (#364), mode letter}`, not nick. A type-A mode is
          # a LIST (`b` bans, `e` exempts, `I` invex, `z`/`q` restrict/quiet),
          # so the key carries WHICH list: two lists of the same channel can
          # stream concurrently without colliding. Set up on
          # `:send_list_mode`; each row numeric appends a
          # `%{mask, setter, set_ts}` entry to `entries`; the end numeric
          # emits `{:list_mode_bundle, channel_display, mode, accum}` and
          # clears the entry. Bounded by in-flight queries AND the S10 lazy
          # @pending_ttl_ms sweep (a withheld terminator — e.g. the 482 an
          # ircd answers a non-op `MODE #chan e` with — can't strand the
          # entry). NOT persisted across crashes.
          list_mode_pending: %{{String.t(), ListModes.mode()} => ListModeAccum.t()},
          # #1390 slice 2 — the channel directory (#84) `LIST` ingest: the
          # three config tunables plus the in-flight tracker, in one struct
          # that owns the parse / batch / throttle decisions. Always present;
          # `run == nil` IS the in-flight guard the four former fields
          # expressed with `directory_refresh == nil`. See `DirectoryIngest`.
          directory: DirectoryIngest.t(),
          # #100 sustained-reconnect reset gate. `connection_stable_ms` is
          # static config for the process lifetime; `connection_stable_timer`
          # is the armed-on-001 ref (nil until 001, nil again once it fires
          # or is cancelled). See `@connection_stable_ms`.
          connection_stable_ms: pos_integer(),
          connection_stable_timer: reference() | nil,
          # issue 2253 — the bounded nick-reclaim delay. Static config for the
          # process lifetime, like `connection_stable_ms` above; unlike it there
          # is NO sibling timer ref, because the tick is a one-shot that no-ops
          # when the nick already converged. See `@nick_reclaim_ms` and
          # `reclaim_configured_nick/1`.
          nick_reclaim_ms: pos_integer(),
          # issue 2656 — keepnick. `keep_nick` is the credential's switch
          # (boot value from the plan, retuned live by
          # `{:credential_keep_nick_changed, _, _}`); `keep_nick_interval_ms` the
          # re-arm cadence. The other two are per-REGISTRATION and cancelled at
          # every 001: the tick ref (unlike the #2253 one-shot, a re-arming
          # tick must be cancellable, or a re-welcome would start a second
          # chain at double cadence) — a pending ref IS a running chain, and a
          # stop is its cancel — and whether one of OUR tries is awaiting its
          # answer (so a refusal is attributed to keepnick and not to the
          # operator's own `/nick`). "Trying" itself is DERIVED from the live
          # nick, never stored. Read via `Map.get` (#229). See
          # `keep_nick_tick/1`.
          keep_nick: boolean(),
          keep_nick_interval_ms: pos_integer(),
          keep_nick_timer: reference() | nil,
          keep_nick_in_flight?: boolean(),
          # #543 INC-6 — the derived `::cb` source alias this session owns for
          # its upstream lifetime, or `nil` when the source is not a managed
          # alias (mode 1, a reservation, an admin `server_source` pin, or no
          # static-mapping). Pre-computed by `Networks.SessionPlan` via
          # `Vhosts.derived_source?/2` so `Session.Server` never re-derives.
          # Acquired on the connect path (`do_start_client`) + released on
          # `terminate/2`; drives the `Grappa.SourceAliasHolders` registration.
          managed_source_alias: String.t() | nil
        }

  ## API

  @spec start_link(init_opts()) :: GenServer.on_start()
  def start_link(%{subject: subject, network_id: network_id} = opts)
      when is_integer(network_id) do
    GenServer.start_link(__MODULE__, opts, name: via(subject, network_id))
  end

  @doc """
  Turns a stored #348 preference into the window this session waits.

  `nil` (no preference) resolves to the SITE default
  (`ServerSettings.auto_away_default_ms/0` — the admin-stored value, else
  the boot fallback; issue 2359), which may itself be `:disabled`;
  `:disabled` passes through as the OFF state the arm site refuses to
  arm on; a seconds integer becomes milliseconds.

  The single resolver for both entry points — `init/1`, which reads the
  stored preference, and the live refresh, which is handed the new one by
  the settings broadcast.
  """
  @spec resolve_auto_away_debounce(UserSettings.auto_away_debounce()) ::
          pos_integer() | :disabled
  def resolve_auto_away_debounce(nil), do: ServerSettings.auto_away_default_ms()
  def resolve_auto_away_debounce(:disabled), do: :disabled

  def resolve_auto_away_debounce(seconds) when is_integer(seconds) and seconds > 0,
    do: seconds * 1_000

  # The auto-away window for `subject`: their #348 preference resolved over
  # the site default. Read by `init/1` so a session starts on the value the
  # user chose, and by the site-default refresh.
  @spec auto_away_debounce_for(Grappa.Subject.t()) :: pos_integer() | :disabled
  defp auto_away_debounce_for({_, _} = subject) do
    subject
    |> UserSettings.get_auto_away_debounce_seconds()
    |> resolve_auto_away_debounce()
  end

  @doc """
  Turns a stored auto-away reason into the text a session sends
  (issue 2150).

  `nil` — no preference — resolves to `AwayState.auto_away_reason/0`, so
  a subject who never touched the setting is BYTE-IDENTICAL on the wire
  to one from before it existed. That equivalence is the contract; it is
  why the resolver substitutes here rather than leaving `nil` to be
  handled at the emit site, where a missed clause would send `AWAY :`.

  The single resolver for both entry points, mirroring
  `resolve_auto_away_debounce/1`: `init/1`, which reads the stored value,
  and the live refresh, which is handed the new one by the settings
  broadcast.
  """
  @spec resolve_auto_away_reason(UserSettings.leave_reason()) :: String.t()
  def resolve_auto_away_reason(nil), do: AwayState.auto_away_reason()
  def resolve_auto_away_reason(reason) when is_binary(reason), do: reason

  # The auto-away reason for `subject`: their stored preference resolved
  # over the default. Read by `init/1`, the twin of
  # `auto_away_debounce_for/1`.
  @spec auto_away_reason_for(Grappa.Subject.t()) :: String.t()
  defp auto_away_reason_for({_, _} = subject) do
    subject
    |> UserSettings.get_auto_away_reason()
    |> resolve_auto_away_reason()
  end

  # #162 — the stored `/ignore` list, compiled. Read by `init/1` and again on
  # every `:ignores_changed`, so the delivery filter has one source.
  @spec ignores_for(Grappa.Subject.t(), String.t()) :: [Ignore.compiled()]
  defp ignores_for({_, _} = subject, network_slug) do
    subject
    |> UserSettings.get_ignores(network_slug)
    |> Ignore.compile_all()
  end

  @doc "Returns the via-tuple for the session registered for `(subject, network_id)`."
  @spec via(Grappa.Session.subject(), integer()) ::
          {:via, Registry, {atom(), Grappa.Session.registry_key()}}
  def via(subject, network_id) when is_integer(network_id) do
    {:via, Registry, {Grappa.SessionRegistry, Session.registry_key(subject, network_id)}}
  end

  ## GenServer callbacks

  # `init/1` defers the UPSTREAM SOCKET, not everything —
  # `Client.start_link/1` runs in `handle_continue(:start_client, _)`
  # so a slow upstream cannot serialize Bootstrap's per-credential
  # `Enum.reduce` start_child loop. Pairs with
  # `Grappa.IRC.Client.init/1`'s own `{:continue, :connect}` deferral;
  # together they keep boot O(1) in upstream reachability.
  #
  # It is NOT read-free, and the older wording ("intentionally
  # non-blocking", full stop) read as if it were: the `refresh_plan`
  # closure below re-resolves the plan from the DB, so Bootstrap's loop
  # does pay those queries per credential. Synchronous by necessity —
  # `:ignore` is the spawn door's only synchronous "not viable" signal
  # (see `Grappa.Session`'s A2 section for why `handle_continue` cannot
  # carry it).
  #
  # The cost is now measured, and it is NINE queries per `init/1`, not
  # the three the issue derived from the call chain — the five nobody
  # counted are `SessionPlan.base_plan/7`'s source resolution
  # (`server_settings` twice, then `vhost_grants` / `vhosts` /
  # `user_settings` through `Vhosts.effective_source/3`), uncached and
  # paid by both plan producers. Bootstrap pays FIFTEEN per credential:
  # six in its own `resolve/1` plus these nine. Pinned per door in
  # `Grappa.Session.RefreshPlanCostTest`; #1410. Still unmeasured: the
  # wall-clock of the loop, and N on any real deployment.
  #
  # The subject's settings add SIX more (`user_settings` five times, plus
  # `server_settings` for the site default when no preference is stored;
  # five when one is), measured 2026-10-24 and not pinned. On the spawn
  # door that cost was already paid, by `start_session/3`'s caller; issue
  # 2463 moved it here so a `:transient` restart pays it too, which is what
  # makes a restart come back on the stored values.
  @impl GenServer
  def init(opts) do
    :ok = Log.set_session_context(opts.subject_label, opts.network_slug)

    # Operator-deleted subject row → terminate cleanly so the
    # DynamicSupervisor stops the `:transient` respawn loop.
    # Stale-cached-opts (the zombie respawn class — 2026-05-27
    # Azzurra `kazamobile`/`kazam02` incident) → re-resolve the plan
    # from the DB so `state.nick` / `state.autojoin` / credentials
    # reflect live truth instead of the supervisor's frozen child
    # spec. Both failure modes share one closure: `refresh_plan`
    # returns `{:ok, plan}` (we merge it over the cached opts so DB
    # wins on shared keys) or `{:error, :not_found}` (`:ignore`
    # breaks the respawn loop — `:transient` treats init's `:ignore`
    # as normal termination, supervisor drops the child permanently).
    #
    # The closure is NOT optional (issue 2137). Both production producers
    # (`Networks.SessionPlan.resolve/1` + `Visitors.SessionPlan.resolve/1`)
    # inject it, and `Deps.refresh!/2` now refuses a plan that omits it or
    # answers out of contract — so the former `nil ->` arm, which quietly
    # continued on the supervisor's CACHED opts, is gone with its cause.
    # That arm was the silent half of the zombie-respawn class it was
    # written to fix: it handled the closure's absence by doing exactly
    # what a missing refresh does, which is nothing observable.
    case Deps.refresh!(opts.subject, opts) do
      {:ok, fresh_plan} ->
        init_or_hold(Map.merge(opts, fresh_plan))

      {:error, :not_found} ->
        Logger.info("session init: subject DB row gone — stopping cleanly to break respawn loop")

        :ignore
    end
  end

  # #543 INC-4 — a mode-2 (`static_mapping_with_reservations`) plan whose
  # source could not be derived threads `{:hold, reason}` into
  # `source_address` (`Grappa.Vhosts.effective_source/3`). The session must
  # NEVER connect from a shared kernel-default source (the exact bug #543
  # kills), so before building any state we intercept the hold, mark the
  # credential FAILED with a distinct reason (reusing the same terminal
  # machinery #554's KILL path uses — no new state atom), and `:ignore` so
  # the `:transient` supervisor drops the child instead of respawn-looping.
  # A resolved `String.t()` / `nil` source proceeds to `do_init` unchanged
  # (mode 1 never produces a hold). The check sits AFTER `refresh_plan` so
  # the DB-re-resolved source (live truth) is the one inspected.
  @spec init_or_hold(map()) :: {:ok, t(), {:continue, term()}} | :ignore
  defp init_or_hold(%{source_address: {:hold, reason}} = opts) do
    hold_session(reason, Map.get(opts, :credential_failer))
  end

  defp init_or_hold(opts), do: do_init(opts)

  # Fire the credential_failer (if injected) with a "static-mapping: …"
  # reason and stop cleanly. The failer runs in a detached, SUPERVISED Task
  # (`Grappa.TaskSupervisor`) — same shape + rationale as
  # `handle_terminal_failure/2`: it must outlive this init returning
  # `:ignore`, and an unsupervised raise would silently drop the `:failed`
  # transition (Bootstrap would then respawn the held session every deploy).
  # Takes only what it needs — the reason + the (optional) failer — NOT the
  # whole opts map: the reason is typed to the EXACT closed set (not
  # `atom()`), which satisfies the closed-set rule, keeps zero boundary edge
  # to `Grappa.Vhosts`, FORCES a sync here when INC-5 adds `:mode2_disarmed`,
  # AND keeps the spec off a `contract_supertype` (a `map()` arg would be
  # wider than the narrow success typing Dialyzer infers). No failer (test
  # fixtures / a bare Bootstrap plan) → just `:ignore`.
  @spec hold_session(
          :no_client_source | :no_static_prefix | :mode2_disarmed,
          Deps.credential_failer() | nil
        ) :: :ignore
  defp hold_session(reason, credential_failer) do
    text = "static-mapping: #{hold_reason_text(reason)}"

    Logger.warning(
      "session init held — no derivable outbound source (#{text}); " <>
        "marking credential :failed instead of egressing from a shared pool"
    )

    # `_ =` — the detached Task's on_start result is intentionally discarded
    # (mirror of `handle_terminal_failure/2`); the failer runs for effect.
    _ =
      if is_function(credential_failer, 1) do
        Task.Supervisor.start_child(Grappa.TaskSupervisor, fn -> credential_failer.(text) end)
      end

    :ignore
  end

  # Human-facing phrasing for each hold reason (closed set — mirrors
  # `Grappa.Vhosts.hold_reason/0`; Session.Server only RENDERS the reason it
  # is handed). No catch-all: a NEW hold reason (e.g. INC-5's
  # `:mode2_disarmed`) MUST add its clause here, or the missing-clause crash
  # surfaces the gap loudly rather than rendering a silent blank. cic renders
  # the credential's connection_state_reason verbatim, so it is user-facing.
  @spec hold_reason_text(:no_client_source | :no_static_prefix | :mode2_disarmed) :: String.t()
  defp hold_reason_text(:no_client_source), do: "no known client source address"
  defp hold_reason_text(:no_static_prefix), do: "no static-mapping prefix configured"
  defp hold_reason_text(:mode2_disarmed), do: "source-alias platform not armed"

  defp do_init(opts) do
    # Trap exits so a `Client` crash arrives as `{:EXIT, client_pid,
    # reason}` in our mailbox instead of brutally killing this Session
    # via the link. Lets us record a Backoff failure BEFORE returning
    # `{:stop, _, _}` to the supervisor — without trap_exit the crash
    # would propagate through the link and the failure count would
    # never be incremented (the `:transient` respawn would then read
    # 0 ms wait, defeating the whole backoff).
    #
    # Safe because `Client.start_link/1` is the only linked spawn from
    # this process — see `start_link` block + `do_start_client/2`. The
    # supervisor's :shutdown EXIT is handled by GenServer's default
    # behaviour (it stops cleanly even under trap_exit).
    Process.flag(:trap_exit, true)

    state = %{
      subject: opts.subject,
      subject_label: opts.subject_label,
      network_id: opts.network_id,
      network_slug: opts.network_slug,
      nick: opts.nick,
      configured_nick: opts.nick,
      members: %{},
      # CP24 bucket E web/S8: tracks per-channel "366 RPL_ENDOFNAMES
      # observed at least once" so `list_members/3` can discriminate
      # `{:ok, :uninitialized}` (joined, no NAMES burst yet) from
      # `{:ok, []}` (joined, NAMES emitted empty list). MapSet of
      # channel name (case-sensitive — matches `state.members` key
      # casing). Wiped on self-PART of a channel + on self-JOIN
      # (reconnect path resets per-channel NAMES expectations
      # symmetrically with `state.members[channel]`).
      seeded_channels: MapSet.new(),
      topics: %{},
      channel_modes: %{},
      channels_created: %{},
      userhost_cache: %{},
      auto_reply_budget: AutoReplyBudget.new(System.monotonic_time(:millisecond)),
      peer_profile_cache: %{},
      show_peer_profiles: UserSettings.get_show_peer_profiles(opts.subject),
      window_state: WindowState.new(),
      dcc_offers: DccOffers.new(),
      e2e_reassembly: E2eReassembly.new(),
      e2e_reassembly_timer: nil,
      e2e_pacer: E2ePacer.new(),
      e2e_pacer_timer: nil,
      e2e_inbox_timer: nil,
      e2e_unqueued: %{},
      e2e_key_answers: E2eKeyAnswers.new(),
      in_flight_joins: %{},
      awaiting_invite: MapSet.new(),
      # Issue 2657 — an omitted opt boots `:off`, the column default (a plan
      # always carries it; a hand-built test plan may not).
      kick_rejoin: Map.get(opts, :restored_kick_rejoin, :off),
      kicks: %{},
      # UX-4 bucket A — canonicalise the autojoin list at boot so the
      # 001 RPL_WELCOME loop sends `JOIN #chan` (canonical) regardless
      # of whether the operator typed `#Chan` in a mix task pre-
      # bucket-A or the credentials row was migrated post-bucket-A.
      # Symmetric with `Session.send_join/4`'s entry-point canonical
      # rebind. Sigil-aware: nick-shape entries (not valid here, but
      # the predicate is defensive) pass through unchanged.
      auth_method: opts.auth_method,
      autojoin: Enum.map(opts.autojoin_channels, &Grappa.IRC.Identifier.canonical_target/1),
      # #347 — deferred-autojoin fallback window + one-shot latch. Timer stays
      # nil until 001 arms it (only for :nickserv_identify with autojoin).
      autojoin_defer_ms: Map.get(opts, :autojoin_defer_ms, @autojoin_defer_ms),
      autojoin_defer_timer: nil,
      held_join_ceiling_ms: Map.get(opts, :held_join_ceiling_ms, @held_join_ceiling_ms),
      # issue 2388 — the pending-auth ceiling, same init-time copy as above so
      # a hot deploy reaches a live session at its next `init`.
      pending_auth_timeout_ms: Map.get(opts, :pending_auth_timeout_ms, @pending_auth_timeout_ms),
      # issue 2114 / issue 2703 — empty at spawn: a fresh process holds no
      # JOIN yet.
      queued_joins: [],
      client: nil,
      # #550 — nil until the Client pushes {:irc_peer, _} at connect.
      peer_address: nil,
      peer_port: nil,
      # #474 B — the dialled transport's TLS posture, from the resolved plan
      # (SessionPlan.resolve sets it from the network's server row). Immutable
      # for the session; surfaced (with peer_address + the +r umode) by
      # `Grappa.Session.connection_info/2` for the server-window rail card.
      # `opts.tls` (not `Map.get` default): `:tls` is a REQUIRED start_opt
      # (`client_opts/1` reads it directly at connect too) — a plan that
      # omitted it must crash loud here, not silently render plaintext. The
      # hot-safety default lives ONLY in the handler's `Map.get(state, :tls)`
      # (a pre-#474 live proc lacks the state key; a fresh opts map never does).
      tls: opts.tls,
      notify_pid: Map.get(opts, :notify_pid),
      notify_ref: Map.get(opts, :notify_ref),
      pending_auth: nil,
      pending_auth_timer: nil,
      pending_registration_secret: nil,
      pending_password: pending_password_from_opts(opts),
      deferred_identify_secret: nil,
      # GH #1044 — the STABLE record of "a NickServ secret was staged", which
      # `pending_password` stops being the moment the one-shot identify clears
      # it. Derived from the same function on the same opts, so the two cannot
      # disagree; read by `identify_expected?/1` to decide the #347 autojoin
      # defer. Two methods stage a secret now, so the method alone no longer
      # carries this fact.
      nickserv_secret_staged?: pending_password_from_opts(opts) != nil,
      perform_list: Map.get(opts, :perform_list),
      oper_pass: Map.get(opts, :oper_pass),
      # #1398 — the subject tag decides WHICH closures are due, so the
      # door takes it: a user plan missing `away_persister` raises here,
      # a visitor plan without one is correct by construction. Reached
      # only from `do_init/1`, so the `{:hold, _}` arm above (which
      # `:ignore`s before any state is built) never pays the check.
      deps: Deps.from_opts(opts.subject, opts),
      ghost_recovery: nil,
      ghost_timer: nil,
      parked_nick_fallback: nil,
      # #581 — recover-identity FSM + timers idle until /recover (or the
      # home button) fires `handle_call(:recover_identity, ...)`.
      recover_identity: nil,
      recover_timer: nil,
      recover_settle_timer: nil,
      # GH #417 — restore a persisted EXPLICIT away (crash/respawn/reconnect)
      # from the plan; boots `:present` on first connect / when nothing was
      # persisted. The `AWAY :<reason>` is re-emitted upstream at 001 by
      # `maybe_resend_away/1` (the ircd connection is fresh and away-blind).
      away_state: restore_away_state(Map.get(opts, :restored_away)),
      # KVIrc-style CTCP USERINFO profile — boots from the plan's
      # `:restored_profile` snapshot (empty when omitted, e.g. a test
      # seam that doesn't set it). Updated in place, without a
      # reconnect, on `{:credential_profile_changed, network_id, _}`.
      profile: Map.get(opts, :restored_profile, empty_profile()),
      # M3a — boots from the plan's `:restored_avatar_url` (nil when
      # omitted or unset), updated live on `{:credential_avatar_changed,
      # ...}` — same shape as `profile` above.
      avatar_url: Map.get(opts, :restored_avatar_url),
      auto_away_timer: nil,
      # The subject's settings — these three, plus `show_peer_profiles` and
      # `ignores` elsewhere in this map — are read HERE, on every start, and
      # never taken from
      # opts: a `:transient` restart replays the child spec cached at spawn,
      # so a value resolved into it came back stale after a crash (issue
      # 2463). A running session is kept current by the live refreshes
      # below — every setting here but `show_peer_profiles`, which has none
      # by design (`UserSettings.get_show_peer_profiles/1`).
      auto_away_debounce_ms: auto_away_debounce_for(opts.subject),
      auto_away_reason: auto_away_reason_for(opts.subject),
      away_nick_suffix: UserSettings.get_away_nick_suffix(opts.subject),
      # Never injectable: an away rename can only be outstanding because
      # THIS process sent one, so a fresh session has none by construction.
      away_nick_restore: nil,
      caps_active: MapSet.new(),
      labels_pending: %{},
      # S10 — sibling prime-stamp map for the labels_pending lazy TTL sweep.
      labels_pending_at: %{},
      last_command_window: nil,
      # #216: default capability table until 005 arrives — MODES/LINELEN
      # included since #1390.
      isupport: ISupport.default(),
      # #162: /ignore masks, read with the settings above so the very first
      # inbound line is filtered — after a reconnect AND after a crash.
      # Compiled ONCE here and on every `:ignores_changed`, never per message.
      ignores: ignores_for(opts.subject, opts.network_slug),
      # #247: /notify presence map — seeded at the end-of-MOTD arm.
      presence: %{},
      presence_armed: false,
      presence_mechanism: nil,
      # #1946: no ISON timer and no sweep until the 421 chain resolves `:ison`.
      presence_poll_ref: nil,
      presence_sweep: nil,
      # #229: empty umode set until the 221 RPL_UMODEIS reply arrives.
      umodes: [],
      # #388: no services account until an `ACCOUNT` or a self 330 says so.
      account: nil,
      # #388: which umode letter means "registered" on this network. `Map.get`
      # (not a required fetch) so a plan predating the key — or a pure test
      # opts map — takes the lowercase default rather than crashing at spawn.
      services_flavor: Map.get(opts, :services_flavor),
      # #249: empty supported-umode set until the 004 RPL_MYINFO arrives.
      supported_umodes: [],
      # C2 — pending WHOIS accumulators keyed by lowercased target nick.
      # Set up on `:send_whois` (the operator issued /whois); 311/312/313/
      # 317/319 fold into the entry; 318 emits `{:whois_bundle, ...}` and
      # drops it. Bounded by in-flight WHOIS commands (typically 0-1 at a
      # time). NOT persisted across crashes.
      whois_pending: %{},
      # CP22 cluster B — pending WHO accumulators keyed by lowercased
      # target channel. Set up on `:send_who`; 352 RPL_WHOREPLY rows fold
      # into the entry; 315 RPL_ENDOFWHO emits N+1 `{:persist, :notice,
      # attrs}` effects (one per reply + one EOF) and drops the entry.
      # Bounded by in-flight /who commands (typically 0-1 at a
      # time). NOT persisted across crashes.
      who_pending: %{},
      # P-0d — pending LUSERS accumulator. nil when idle; map populated
      # by EventRouter on 251/252/253/254/255/265/266 folds; flushed via
      # `{:lusers_bundle, accum}` on the next non-LUSERS numeric (implicit
      # end). Bounded by the fixed 7-numeric sequence Bahamut emits;
      # NOT persisted across crashes.
      lusers_pending: nil,
      # #238 — pending LINKS topology accumulator. nil when idle; primed to
      # `%{entries: []}` by `:send_links`; 364 appends entries; 365 emits
      # `{:links_bundle, accum}` and clears. See the state typedef above.
      links_pending: nil,
      # #127 — server-text-reply accumulators (idle until /info /version
      # /motd primes the matching flag). See the state typedef above.
      info_pending: nil,
      version_pending: nil,
      motd_pending: nil,
      admin_pending: nil,
      # CP22 cluster B — pending NAMES accumulators keyed by lowercased
      # target channel. Set up on `:send_names`; 353 RPL_NAMREPLY rows
      # merge nick lists into the entry; 366 RPL_ENDOFNAMES drains via
      # 2 `{:persist, :notice, attrs}` effects (one row carrying the
      # full nick list + one EOF) when NOT joined to target — joined
      # targets defer to the existing members_seeded refresh path. NOT
      # persisted across crashes.
      names_pending: %{},
      # P-0c — pending WHOWAS accumulators keyed by lowercased target nick.
      # Set up on `:send_whowas`; 314 appends entries; 312 (gated) merges
      # logoff_time into the last entry; 369 emits :whowas_bundle and 406
      # emits a not_found bundle. Bounded by in-flight /whowas commands
      # (typically 0-1 at a time). NOT persisted across crashes.
      whowas_pending: %{},
      # #376/#1251 — pending list-mode accumulators keyed by `{folded channel
      # (#364), mode letter}`. Set up on `:send_list_mode`; the row numeric
      # appends entries; the end numeric emits :list_mode_bundle and clears.
      # Bounded by in-flight queries. NOT persisted across crashes.
      list_mode_pending: %{},
      # Channel directory (#84) ingest — config defaults from
      # `config :grappa, Grappa.ChannelDirectory` (the `DirectoryIngest`
      # struct defaults), opts-overridable so tests can pin a short timeout
      # or a small batch. No refresh in flight at boot.
      directory: DirectoryIngest.from_opts(opts),
      # #100 sustained-reconnect reset gate — config default, opts-overridable
      # for tests. Timer armed on 001, nil until then.
      connection_stable_ms: Map.get(opts, :connection_stable_ms, @connection_stable_ms),
      connection_stable_timer: nil,
      # issue 2253 bounded nick reclaim — config default, opts-overridable for
      # tests. No timer ref: the tick is a one-shot that reads the live nick.
      nick_reclaim_ms: Map.get(opts, :nick_reclaim_ms, @nick_reclaim_ms),
      # issue 2656 keepnick — the switch from the plan (off when omitted), the
      # cadence (config default, opts-overridable for tests), and the
      # per-registration pair, idle until a drifted 001 arms the chain.
      keep_nick: Map.get(opts, :keep_nick, false),
      keep_nick_interval_ms: Map.get(opts, :keep_nick_interval_ms, @keep_nick_interval_ms),
      keep_nick_timer: nil,
      keep_nick_in_flight?: false,
      # #215 — spawn stamp; `connected_at` fills on `:irc_connected`.
      started_at: DateTime.utc_now(),
      connected_at: nil,
      # issue 2097 — fills on 001; gates the CAP NEW re-REQ. See the typedoc.
      registered_at: nil,
      # #543 INC-6 — the derived `::cb` alias this session manages (nil for a
      # non-derived source). Acquired in `do_start_client`, released in
      # `terminate/2`. Pre-resolved by the plan (`Vhosts.derived_source?/2`).
      managed_source_alias: Map.get(opts, :managed_source_alias)
    }

    # S3.1 / S3.2 / #182: subscribe to the WSPresence PubSub topic for
    # this subject so the auto-away debounce arms and cancels on the
    # `:ws_visible` / `:ws_all_hidden` (device-foreground) transitions.
    #
    # #348 — BOTH subject kinds subscribe. This used to be gated to
    # `{:user, _}` on the reasoning that a visitor's disconnect is a
    # bouncer disconnect (ephemeral credential), so auto-away was moot;
    # what that missed is the case auto-away exists for — a device that
    # BACKGROUNDS without disconnecting. A visitor who locked their
    # phone therefore stayed visibly present upstream for as long as the
    # socket held. Their preference has a home already (`user_settings`
    # is subject-scoped, XOR user_id/visitor_id) and they resolve the
    # same server-wide default as users, so nothing here is
    # visitor-specific any more.
    :ok =
      Phoenix.PubSub.subscribe(
        Grappa.PubSub,
        Topic.ws_presence(opts.subject_label)
      )

    # #348 — and to the settings bridge, so retuning (or switching off)
    # the auto-away debounce takes effect on a live session instead of
    # waiting for its next restart.
    :ok =
      Phoenix.PubSub.subscribe(
        Grappa.PubSub,
        Topic.user_settings(opts.subject_label)
      )

    # M3b — and to this NETWORK's peer-avatar-cache bridge, so a fetch
    # that completes off-mailbox (`Grappa.Avatars.fetch_and_cache/3`,
    # running in a detached `Grappa.TaskSupervisor` task) can fold its
    # result into `state.peer_profile_cache` and push an incremental
    # WHOIS-card update, even when the fetch finishes after the 318 that
    # closed the bundle. Keyed by network_id (not subject_label) — see
    # `Topic.peer_avatar_cache/1`'s moduledoc for why.
    :ok =
      Phoenix.PubSub.subscribe(
        Grappa.PubSub,
        Topic.peer_avatar_cache(state.network_id)
      )

    emit_lifecycle(:spawned, state)

    # #498 — seed the cheap live-nick copy with the initial (configured)
    # nick so `current_nick/2` returns `{:ok, nick}` for a live session
    # from the moment it registers, before any reconcile/rename. Seeded as
    # NOT registered (issue 2597): until 001 this nick is a wish, not a fact.
    :ok = publish_live_nick(state.subject, state.network_id, state.nick, state.subject_label, false)

    # issue 2430 — the first offline-queue sweep, as soon as the session is
    # up: whatever expired while it was down is told to the recipient now,
    # not an hour from now. The handler arms the hourly timer.
    send(self(), :e2e_inbox_sweep)

    {:ok, state, {:continue, {:start_client, client_opts(opts)}}}
  end

  # `pending_password` carries the `:nickserv_identify` upstream secret
  # forward in `Session.Server` state so the single 001 handler can both
  # (a) feed the built-in `PRIVMSG NickServ :IDENTIFY <pw>` from
  # `run_perform_and_identify/2` and (b) expand `$nickserv_pass` in the
  # perform list. Both leave through the outbound choke point
  # (`Client.send_raw → capture_outbound_ns_secret`), so `NSInterceptor`
  # self-stages the +r MODE `pending_auth` rendezvous uniformly — GH #189
  # moved the built-in identify out of `AuthFSM` and DELETED the host-side
  # `maybe_stage_pending_password/1` staging helper. It is also read on the
  # 433 ghost-recovery path (433 precedes 001) and cleared one-shot after
  # the identify. Anon visitors (`auth_method: :none`) and SASL/server-pass
  # users keep `pending_password = nil`; an empty-string password is treated
  # as absent (nothing to identify with, so `$nickserv_pass` stays unbound).
  #
  # GH #1044 widened the METHOD set, not the source. `:server_pass` joins
  # `:nickserv_identify` because the gate secret moved to its own slot on such
  # a row, which leaves `:password` meaning NickServ exactly as it does
  # everywhere else — so a self-hoster on a password-gated network finally
  # gets both. `:server_pass` is precisely the one the sentence above used to
  # exclude; SASL still keeps `pending_password = nil` (it spends `:password`
  # on the SASL payload, so that column is not a NickServ secret there).
  # `Grappa.Networks.Credential.nickserv_secret_methods/0` is the same list on
  # the persistent side, and the two are pinned against each other by test.
  @spec pending_password_from_opts(init_opts()) :: String.t() | nil
  defp pending_password_from_opts(%{auth_method: m, password: pw})
       when m in [:nickserv_identify, :server_pass] and is_binary(pw) and pw != "",
       do: pw

  defp pending_password_from_opts(_), do: nil

  # Backoff layer: read the per-(subject, network_id) failure count via
  # `Grappa.Session.Backoff.wait_ms/2` and defer the actual Client spawn
  # by that many milliseconds. The count survives `:transient` restart
  # so a crash-respawn cycle (k-line bounce, repeat ECONNREFUSED, etc.)
  # waits exponentially longer between attempts. Fresh sessions read
  # 0 ms and start the Client immediately.
  #
  # The defer is non-blocking: `Process.send_after/3` schedules the
  # `:start_client_now` info, init/1 returns to the supervisor
  # immediately. Bootstrap's per-credential start_child loop stays O(1)
  # regardless of how deep into the backoff curve a particular session
  # is — pairs with the Client's own non-blocking `init/1`.
  @impl GenServer
  def handle_continue({:start_client, client_opts}, state) do
    case Backoff.wait_ms(state.subject, state.network_id) do
      0 ->
        do_start_client(client_opts, state)

      ms when is_integer(ms) and ms > 0 ->
        # #215 — the backoff delay IS a session-lifecycle event (reconnect
        # gated by the exponential ladder). `SessionLog.emit/3` owns the
        # Logger line now (single emit path); it rides `delay_ms` + `attempt`
        # onto the persisted session log so the reconnect/backoff history is
        # visible in the admin viewer, not just greppable.
        SessionLog.emit(:backoff, state,
          delay_ms: ms,
          attempt: Backoff.failure_count(state.subject, state.network_id)
        )

        Process.send_after(self(), {:start_client_after_backoff, client_opts}, ms)
        {:noreply, state}
    end
  end

  defp do_start_client(client_opts, state) do
    # #543 INC-6 — bind the derived source alias BEFORE the linked Client
    # spawns (its `source_bind/2` binds the outbound socket to this address).
    # Synchronous on the connect path (~11ms attributable here per #543
    # measurements). A NON-derived source (mode 1, reservation, admin pin,
    # nil) skips this entirely — the manager is never touched. On acquire
    # failure we STOP LOUDLY: NEVER fall through to a shared kernel-default
    # source (the #1 Global Constraint — the exact bug #543 kills). The
    # `{:source_alias_acquire_failed, _}` stop routes through terminate/2's
    # abnormal clause → Backoff, so a transient platform failure retries on
    # the exponential ladder rather than egressing wrong.
    case acquire_source_alias(state) do
      :ok ->
        # #100 — presentational "connecting…" badge: we're about to establish
        # the upstream socket (initial spawn OR a :transient respawn after a
        # drop). Emit before the connect attempt so cic shows the badge for the
        # whole connect+register window; it clears on 001 (connection_connected).
        # This is NOT a connection_state change — the DB row stays :connected.
        broadcast_connection_progress(state, :connecting)
        start_linked_client(client_opts, state)

      {:error, reason} ->
        # Acquire failed → this session holds NOTHING (the manager did not
        # increment the ref-count on a failed bind). Null `managed_source_alias`
        # in the stopped state so `terminate/2`'s release is a true no-op —
        # otherwise the manager logs a spurious "release of unheld address"
        # warning on every acquire failure, eroding that warning's real value
        # (it exists to catch a genuine release-without-acquire refcount bug).
        {:stop, {:source_alias_acquire_failed, reason}, %{state | managed_source_alias: nil}}
    end
  end

  defp start_linked_client(client_opts, state) do
    case Client.start_link(client_opts) do
      {:ok, client} ->
        # #550 — a fresh connection attempt: clear any stale peer until this
        # new Client pushes {:irc_peer, _} on connect (honest nil in the
        # connect window; future-proofs an in-process reconnect that reuses
        # this process instead of the transient full-restart today).
        {:noreply, %{state | client: client, peer_address: nil, peer_port: nil}}

      {:error, reason} ->
        # Inline start failure (Client.init/1 rejected the opts —
        # malformed AuthFSM state, etc.). Treat as a failure for
        # backoff purposes: respawn-cycle on this would be the same
        # hammer pattern as a connect-fail loop. The `:client_start_failed`
        # stop reason routes through terminate/2's abnormal-reason
        # clause which is the single record_failure funnel (H12, REV-D).
        {:stop, {:client_start_failed, reason}, state}
    end
  end

  # #543 INC-6 — acquire this session's derived source alias via the
  # ref-counting manager and register into the crash-survival holder index.
  #
  # A `nil` `managed_source_alias` (mode 1, a reservation, an admin
  # `server_source` pin, or no static-mapping) is a NO-OP: the manager is
  # NEVER touched, so a non-derived session pays zero cost. When set, the
  # manager binds the OS alias on the 0→1 ref-count transition (many
  # NAT-collapsed sessions sharing one `/64` acquire the same address, binding
  # it once); on success we register self under the address in
  # `Grappa.SourceAliasHolders` (a `:duplicate` Registry, auto-GC'd by the BEAM
  # on our death) so a MANAGER restart can rebuild its held set from the live
  # holders and not release the alias out from under us. Registration happens
  # ONLY after a successful acquire — a failed bind leaves no holder entry.
  @spec acquire_source_alias(t()) :: :ok | {:error, term()}
  defp acquire_source_alias(%{managed_source_alias: nil}), do: :ok

  defp acquire_source_alias(%{managed_source_alias: addr}) when is_binary(addr) do
    case SourceAliasManager.acquire(addr) do
      :ok ->
        {:ok, _} = Registry.register(Grappa.SourceAliasHolders, addr, nil)
        :ok

      {:error, _} = err ->
        err
    end
  end

  # #543 INC-6 — best-effort release of this session's derived source alias on
  # terminate/2. `Map.get` (not `state.managed_source_alias`) is HOT-SAFE: a
  # session hot-reloaded from a pre-INC-6 state map lacks the key and must
  # degrade to a no-op rather than KeyError-crashing terminate (mirror of the
  # `connected_at` / umodes / isupport hot-safety guards). A nil / absent alias
  # never touches the manager. The BEAM auto-GCs our `Grappa.SourceAliasHolders`
  # entry on death, so no explicit unregister — only the ref-count drop remains.
  @spec maybe_release_source_alias(t()) :: :ok
  defp maybe_release_source_alias(state) do
    case Map.get(state, :managed_source_alias) do
      addr when is_binary(addr) -> release_alias_best_effort(addr)
      _ -> :ok
    end
  end

  # Since issue 2697 the manager starts BEFORE SessionSupervisor, so it stops
  # AFTER every session: an app-wide shutdown releases into a LIVE manager, and
  # neither exit below is a shutdown race any more. Both are caught, and both
  # are LOGGED (CLAUDE.md "No silent-swallow at boundaries"):
  #
  #   - `:noproc` — the manager itself is down (crashed, its restart not yet
  #     registered). The alias stays bound until the next boot reconcile, the
  #     manager's documented backstop, so this is an error, naming the address.
  #   - `:timeout` — the call was DELIVERED to a slow manager, which still
  #     applies the release when it gets to it. Nothing leaks; a warning says so.
  #
  # Caught rather than propagated because this runs inside `terminate/2`: a
  # raise there replaces the exit reason, so a terminal `{:stop, :normal, _}`
  # would turn abnormal and be RESTARTED by the `:transient` supervisor, the
  # `:shutdown` clause would skip its upstream QUIT, and the abnormal clause
  # would skip `Backoff.record_failure/2` and report the manager instead of the
  # real crash. Any OTHER exit reason is unexpected and propagates LOUDLY (a
  # narrow allowlist, not a blanket `:exit, _`). `release/1` itself always
  # returns `:ok` (it logs adapter failures internally), so a real unbind
  # failure is already visible in the manager log.
  @spec release_alias_best_effort(String.t()) :: :ok
  defp release_alias_best_effort(addr) do
    SourceAliasManager.release(addr)
  catch
    :exit, {:noproc, _} ->
      Logger.error(
        "source-alias release of #{inspect(addr)} found no manager running: " <>
          "the alias stays bound until the next boot reconcile"
      )

    :exit, {:timeout, _} ->
      Logger.warning(
        "source-alias release of #{inspect(addr)} timed out: the request was " <>
          "delivered, and the manager applies it when it gets to it"
      )
  end

  # Clean shutdown — bouncer stopping (SIGTERM, `Application.stop`,
  # `scripts/deploy.sh` recreate). Send `QUIT :grappa shutting down`
  # upstream so peer IRC servers see a graceful disconnect ("vjt has
  # quit (grappa shutting down)") instead of a connection-drop
  # ("vjt has quit (Connection reset by peer)").
  #
  # Only fires for `:shutdown` / `{:shutdown, _}` reasons — that's the
  # supervisor-driven path. `:normal` is the operator-driven
  # `stop_session/2` path which already emits its own QUIT via the
  # `:send_quit` handle_call dance (see Networks.disconnect/2). Crash
  # reasons (any other term) skip the QUIT — the Client is in unknown
  # state, sending might block on a half-closed socket and stall the
  # supervisor's shutdown_timeout.
  #
  # `state.client` is `nil` in the brief window between init/1 and
  # handle_continue completing — silently skip in that case (no
  # connection exists yet to QUIT cleanly).
  #
  # try/catch wraps the GenServer.call: the linked Client may be dead
  # (test races), the socket may be already closed (`{:error, :closed}`
  # from transport_send raises a MatchError inside the Client's
  # handle_call), or the call may time out. Any of those is benign at
  # shutdown — peer just sees a connection drop instead of a graceful
  # QUIT, no worse than the pre-handler behavior. The shutdown still
  # completes in bounded time.
  #
  # HIGH-16 (no-silent-drops B6.8 2026-05-14): narrowed `catch :exit, _`
  # to the precise reasons the Client may legitimately exit during
  # graceful shutdown — `:noproc` (Client GenServer already dead),
  # `:timeout` (call exceeded the default 5s), `:normal | :shutdown |
  # {:shutdown, _}` (Client cleanly stopping concurrently). Any other
  # exit reason (e.g. `:killed`, an `{:exception, _}` shape) is a real
  # bug and must surface — pre-fix the wide `catch :exit, _` swallowed
  # crashes that would otherwise have been visible in supervisor logs.
  #
  # U-cluster cleanup (2026-05-17): the dead-socket SEND class
  # (`:gen_tcp.send(nil, _)` raising FunctionClauseError; `:ok =
  # transport_send` raising MatchError on `{:error, :closed}`) was
  # fixed at the IRC.Client boundary — `transport_send/2` now has a
  # nil-socket guard returning `{:error, :no_socket}`, and
  # `handle_call({:send, _}, _, _)` returns the tagged tuple instead
  # of `:ok =`-matching. `Client.send_quit/2` returns `{:error, _}`
  # cleanly on a dead socket; the `_ =` discard here absorbs it. The
  # pre-fix `:exit, {{%FunctionClauseError{}, _}, _}` catches were
  # dead code post-boundary-fix and removed per
  # `feedback_no_silent_drops_closed` (a safety net that catches an
  # impossible exception silently absorbs the next class of bug).
  # The state map carries upstream credentials in PLAINTEXT for as long as
  # the handshake needs them — that is the design (they are decrypted from
  # Cloak at boot and threaded to the wire), and every existing protection
  # stops one layer short of a crash report: the schema columns are
  # `redact: true`, `AuthFSM` derives `Inspect`, `filter_parameters` covers
  # HTTP params. None of them is consulted when OTP formats a dying
  # GenServer, which prints `State:` through `inspect/2`.
  #
  # `@derive {Inspect, except: …}` is the house pattern and is NOT
  # available here: this state is a bare map, not a struct. `format_status/1`
  # is the callback that owns the same question for a GenServer.
  #
  # Redaction is uniform — present ⇒ `:redacted`, absent stays `nil` — so
  # the operator keeps the one diagnostic that matters (was a secret held
  # at crash time) and the list below stays a list of KEYS, with no
  # per-key value shapes to keep in step.
  @redacted_state_keys [
    :pending_auth,
    :pending_password,
    :deferred_identify_secret,
    :pending_registration_secret,
    :perform_list,
    :oper_pass
  ]

  @impl GenServer
  def format_status(status), do: Map.update(status, :state, nil, &redact_secrets/1)

  @spec redact_secrets(term()) :: term()
  defp redact_secrets(state) when is_map(state) do
    Enum.reduce(@redacted_state_keys, state, &redact_key/2)
  end

  defp redact_secrets(other), do: other

  @spec redact_key(atom(), map()) :: map()
  defp redact_key(key, state) do
    case Map.get(state, key) do
      nil -> state
      _ -> Map.put(state, key, :redacted)
    end
  end

  @impl GenServer
  def terminate(reason, state)
      when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) do
    emit_lifecycle(:terminated, state)
    :ok = drop_e2e_pending(state)
    # #543 INC-6 — drop this session's ref on the derived source alias.
    maybe_release_source_alias(state)
    # #215 — clean shutdown (SIGTERM / Application.stop / deploy recreate).
    emit_disconnected(state, reason, true)

    case state.client do
      nil ->
        :ok

      client when is_pid(client) ->
        try do
          _ = Client.send_quit(client, "grappa shutting down")
          :ok
        catch
          :exit, :noproc -> :ok
          :exit, :timeout -> :ok
          :exit, :normal -> :ok
          :exit, :shutdown -> :ok
          :exit, {:shutdown, _} -> :ok
          :exit, {:noproc, _} -> :ok
          :exit, {:timeout, _} -> :ok
          # #88 — socket-already-gone race. The linked `IRC.Client` stops
          # with `:tcp_closed` / `:ssl_closed` (`Client.handle_info`
          # socket-close → `{:stop, _}`); if that stop lands while this
          # best-effort QUIT `GenServer.call` is in flight, the call exits
          # `{:tcp_closed | :ssl_closed, {GenServer, :call, _}}`. A QUIT
          # against a socket that has already closed is a no-op, not a
          # terminate/2 crash — the peer never sees the QUIT either way,
          # so log-spamming `terminating` on every deploy that races a
          # FIN is pure noise. Narrow allowlist of the two known reasons
          # only (bare + call-wrapped tuple), not a widened `:exit, _`.
          :exit, :tcp_closed -> :ok
          :exit, {:tcp_closed, _} -> :ok
          :exit, :ssl_closed -> :ok
          :exit, {:ssl_closed, _} -> :ok
        end
    end
  end

  def terminate(:normal, state) do
    emit_lifecycle(:terminated, state)
    :ok = drop_e2e_pending(state)
    # #543 INC-6 — drop this session's ref on the derived source alias.
    maybe_release_source_alias(state)
    # #215 — operator-driven stop_session/2 (clean QUIT already sent).
    emit_disconnected(state, :normal, true)
    :ok
  end

  # Abnormal teardown — every non-`:normal` / non-`:shutdown` reason
  # funnels here. Single source of truth for Backoff bookkeeping (H12,
  # REV-D): pre-fix `record_failure` was called from the linked-Client
  # EXIT clause + `do_start_client/2` only, so crash classes that
  # bypass those paths (callback raise inside `handle_info` /
  # `handle_call` / `handle_cast`, mailbox-overflow exit, an
  # `EXIT` from a non-Client linked process, …) skipped the bump.
  # The `:transient` supervisor respawned with no delay, defeating
  # the per-(subject, network_id) ladder exactly when it mattered
  # most (recurring server-internal bug → tight crash loop).
  #
  # `terminate/2` is best-effort per OTP — `:brutal_kill` and BEAM
  # shutdown skip it — but the supervisor's `:transient` policy here
  # uses the default `:shutdown` (5s graceful), so every crash class
  # we care about reaches this clause.
  def terminate(reason, state) do
    emit_lifecycle(:terminated, state)
    :ok = drop_e2e_pending(state)
    # #543 INC-6 — drop this session's ref on the derived source alias.
    maybe_release_source_alias(state)
    # #215 — abnormal drop (:tcp_closed, {:client_exit, {:connect_failed, _}},
    # ping timeout, callback crash, …). This is the disconnect class the
    # issue was filed on: reason + duration + clean=false, greppable by nick.
    emit_disconnected(state, reason, false)
    :ok = Backoff.record_failure(state.subject, state.network_id)
    :ok
  end

  # U-5: lifecycle telemetry → AdminEvents synthesizes :cap_counts_changed.
  # Fires on EVERY init/1 success and EVERY terminate/2 invocation
  # (graceful shutdown, link-death from Client crash, supervisor stop).
  # Metadata-only emit — no DB read here (Server's no-DB contract per
  # cluster 2 A2). The AdminEvents handle_cast consults Admission +
  # Networks in its own process.
  #
  # `state` may be the initial map built in init/1 or any later mutated
  # variant; we touch only `subject` + `network_id` which are immutable
  # for the lifetime of this GenServer.
  #
  # ## Known stall window (S1 of U-5 review)
  #
  # `:spawned` fires near the END of init/1 (just before the
  # `{:continue, _}` return) — so if init/1 raises BEFORE the emit
  # (e.g. inside the Phoenix.PubSub.subscribe at line ~535), no
  # telemetry fires and the counter stays accurate. If init/1 raises
  # AFTER the emit but BEFORE handle_continue completes,
  # `:spawned` was broadcast but `terminate/2` does NOT run (OTP
  # contract: terminate only fires after init/1 returns successfully).
  # Result: the live counter latches +1 until the next genuine
  # lifecycle event on that network rebases it. The Networks tab
  # `onMount` refetch of `GET /admin/networks` re-baselines from the
  # Registry-canonical projection, so the staleness heals on the
  # next admin pane open. Accepted trade-off: emitting from a
  # `handle_continue(:emit_spawned, ...)` instead would close the
  # window but add a mailbox round-trip per spawn for a narrow case.
  @spec emit_lifecycle(:spawned | :terminated, %{
          :subject => Grappa.Session.subject(),
          :network_id => integer(),
          optional(any()) => any()
        }) :: :ok
  defp emit_lifecycle(lifecycle, %{subject: {kind, _}, network_id: nid})
       when lifecycle in [:spawned, :terminated] and kind in [:user, :visitor] and is_integer(nid) do
    :telemetry.execute(
      [:grappa, :session, :lifecycle, lifecycle],
      %{},
      %{network_id: nid, subject_kind: kind}
    )
  end

  # #215 — the disconnect emit funnel shared by all three terminate/2
  # clauses. `reason` is the raw terminate reason (`:normal`, `:shutdown`,
  # `{:client_exit, {:connect_failed, _}}`, …); `clean` distinguishes a
  # graceful stop from an error drop. Duration is connection uptime when we
  # ever connected, process uptime otherwise (see `disconnect_duration_ms/1`).
  @spec emit_disconnected(t(), term(), boolean()) :: :ok
  defp emit_disconnected(state, reason, clean) do
    SessionLog.emit(:disconnected, state,
      reason: format_reason(reason),
      clean: clean,
      duration_ms: disconnect_duration_ms(state)
    )
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  # `Map.get` (not `state.connected_at`) so a plain hot-reload of a session
  # whose state predates the #215 fields degrades to `nil` duration rather
  # than KeyError-crashing terminate/2 (mirror of the umodes/isupport
  # hot-safety guards). A COLD deploy — #215's class — never hits the nil arm.
  @spec disconnect_duration_ms(map()) :: non_neg_integer() | nil
  defp disconnect_duration_ms(state) do
    case Map.get(state, :connected_at) || Map.get(state, :started_at) do
      %DateTime{} = anchor -> DateTime.diff(DateTime.utc_now(), anchor, :millisecond)
      _ -> nil
    end
  end

  # #215 — the `:irc_connected` `:session_phase` notify (Visitors.Login
  # connect/welcome discrimination) is only relevant when a notify slot is
  # bound; the emit above always fires regardless.
  defp maybe_notify_session_phase(%{notify_pid: pid, notify_ref: ref}, phase)
       when is_pid(pid) and is_reference(ref),
       do: send(pid, {:session_phase, ref, phase})

  defp maybe_notify_session_phase(_, _), do: :ok

  # Issue 2728 — the ONE question "has the network registered us?", asked the
  # same way everywhere. Not registered = no Client yet (the Backoff-deferred
  # respawn), or a Client whose 001 has not arrived (`registered_at` still
  # nil). It is derived, never stored: `client` and `registered_at` already
  # say it.
  #
  # issue 2703's absent-key rule is kept: a process with no `registered_at`
  # key at all predates issue 2097 and registered long ago, so it reads as
  # registered. That is now the one rule for every reader; the opposite
  # default some readers used (absent = unregistered) is gone with them.
  defguardp registered(state)
            when :erlang.map_get(:client, state) != nil and
                   not (is_map_key(state, :registered_at) and :erlang.map_get(:registered_at, state) == nil)

  # Issue 2744 — registered, and the join plan has not fired yet: the #347
  # +r defer is open. The timer ref IS that fact. `maybe_autojoin_or_defer/1`
  # arms it at 001 for every session that expects an identify, and
  # `fire_deferred_autojoin/2` clears it when the plan goes out.
  defguardp deferring(state) when is_reference(:erlang.map_get(:autojoin_defer_timer, state))

  # Issue 2744 — where the upstream link stands, for the verbs whose answer
  # depends on more than "registered or not" (the `:held` JOIN and the
  # `:local_first` PART). Derived from the guards above, never stored, so
  # the gate head and this function cannot disagree.
  #
  #   * `:no_client` — no Client yet (the Backoff-deferred spawn).
  #   * `:unregistered` — a socket, no 001 yet.
  #   * `:deferring` — registered, the join plan waits for the +r.
  #   * `:ready` — registered, the join plan has fired.
  @typep link_phase :: :no_client | :unregistered | :deferring | :ready

  @spec link_phase(t()) :: link_phase()
  defp link_phase(%{client: nil}), do: :no_client
  defp link_phase(state) when not registered(state), do: :unregistered
  defp link_phase(state) when deferring(state), do: :deferring
  defp link_phase(_), do: :ready

  # Issue 2728 — every request this module answers, by what it may do before
  # the link is `:ready` (`link_phase/1` above). `Grappa.Session.VerbPolicy`
  # names the policies, says which of them reach past 001 into `:deferring`,
  # and checks this table against the clauses at compile time, both ways. Only
  # `:needs_registered` is read by code: the gate head below.
  @verb_policy %{
    # Messages: a row persisted for a line the ircd drops with 451 is a line
    # the operator reads as sent that never left.
    send_privmsg: :needs_registered,
    send_ctcp: :needs_registered,
    send_notice: :needs_registered,
    send_statusmsg: :needs_registered,
    send_e2e: :needs_registered,
    e2e_ask: :needs_registered,
    e2e_answer: :needs_registered,
    # Channel and user operations, and queries whose accumulator would wait
    # for replies that are never coming.
    send_topic: :needs_registered,
    send_topic_clear: :needs_registered,
    send_mode: :needs_registered,
    send_umode: :needs_registered,
    send_op: :needs_registered,
    send_deop: :needs_registered,
    send_voice: :needs_registered,
    send_devoice: :needs_registered,
    send_ban: :needs_registered,
    send_unban: :needs_registered,
    send_kick: :needs_registered,
    send_invite: :needs_registered,
    send_whois: :needs_registered,
    send_whowas: :needs_registered,
    send_who: :needs_registered,
    send_names: :needs_registered,
    send_list_mode: :needs_registered,
    send_info: :needs_registered,
    send_version: :needs_registered,
    send_motd: :needs_registered,
    send_admin: :needs_registered,
    send_links: :needs_registered,
    send_lusers: :needs_registered,
    refresh_directory: :needs_registered,
    recover_identity: :needs_registered,
    send_raw: :needs_registered,
    send_oper: :needs_registered,
    # `Networks.disconnect/2` stops the session whatever this answers; the
    # socket closing is the same upstream outcome as a QUIT nobody read.
    send_quit: :needs_registered,
    # A NICK accepted before 001 changed `state.nick` and was then undone by
    # the 001 reclaim, which reads the configured nick (issue 2745).
    send_nick: :needs_registered,
    # Held until `:ready`, the +r defer included but there for
    # `@held_join_ceiling_ms` at most (issue 2744): a JOIN that beats the
    # identify reaches a +R channel unidentified.
    send_join: :held,
    # The local half always; the line in `:ready`, or in `:deferring` for a
    # channel the ircd already has us in (issue 2744).
    send_part: :local_first,
    set_explicit_away: :desired_state,
    unset_explicit_away: :desired_state,
    set_auto_away: :desired_state,
    unset_auto_away: :desired_state,
    notify_changed: :desired_state,
    copy_e2e: :local,
    # Its `:cancel` arm writes a line, and refuses on its own when not
    # registered (`dismiss_e2e_request/6`); the other arms are local.
    e2e_dismiss: :local,
    directory_refreshing?: :local,
    list_channels: :local,
    connection_info: :local,
    casemapping: :local,
    statusmsg: :local,
    presence_snapshot: :local,
    ignores_changed: :local,
    list_members: :local,
    list_member_counts: :local,
    get_topic: :local,
    get_channel_modes: :local,
    get_isupport: :local,
    get_linelen: :local,
    get_umodes: :local,
    get_flood_allowance: :local,
    get_supported_umodes: :local,
    get_window_state: :local,
    session_snapshot: :local,
    lookup_userhost: :local,
    decline_invite: :local,
    refuse_dcc_offer: :local,
    accept_dcc_offer: :local,
    list_dcc_offers: :local
  }
  @before_compile Grappa.Session.VerbPolicy

  @needs_registered for {tag, :needs_registered} <- @verb_policy, do: tag

  defguardp needs_registered(request)
            when (is_atom(request) and request in @needs_registered) or
                   (is_tuple(request) and tuple_size(request) > 0 and elem(request, 0) in @needs_registered)

  # Issue 2728 — the gate. A `:needs_registered` verb is refused here, before
  # its own clause runs, so nothing it would have done happens: no row
  # persisted, no accumulator primed, no credential staged, no state
  # mutated. An ircd answers it with 451 and drops it until 001, and nothing
  # here handles 451, so writing it anyway is a lie told to the caller.
  #
  # issue 2370 — past the gate, a write that fails AFTER the persist (socket
  # gone mid-send, or the Client not answering in time) leaves the row in
  # place and says so in a warning. On `:timeout` the frame may still reach
  # the wire — it waits in the Client's mailbox — so deleting the row would
  # be the wrong guess as often as keeping it.
  @impl GenServer
  def handle_call(request, _, state) when needs_registered(request) and not registered(state) do
    {:reply, {:error, :not_registered}, state}
  end

  def handle_call({:send_privmsg, target, body}, _, state)
      when is_binary(target) and is_binary(body) do
    answered =
      if service_target?(target),
        do: handle_service_target_send(target, body, state),
        else: handle_persisting_send(target, body, state)

    reply_capturing(answered, "PRIVMSG #{target} :#{body}")
  end

  # #640 — /ctcp + /ping outbound CTCP QUERY. Unlike a plain PRIVMSG, a CTCP
  # query to a nick is a control-surface probe, NOT a conversation: its
  # self-echo belongs in the SOURCE window the operator typed it in (irssi
  # behavior), and it must NEVER open a query window for the wire recipient.
  # `source` is the display/persist window (the URL `channel_id` cic POSTed to);
  # `ctcp_target` is the wire recipient. The wire line goes to `ctcp_target`;
  # the echo persists+broadcasts keyed to `source`, with `dm_with: nil` and the
  # recipient in `meta.ctcp_target` so the render reads the target OFF the
  # message, not the routing key. Crucially: NO `maybe_open_query_window` — that
  # server-side auto-open (`handle_persisting_send`) is exactly what spawned the
  # phantom target window #640 reports. Uniform for humans AND services (a
  # services CTCP query never opened a window either — it just gains the source
  # echo now, strictly better; the inbound reply routing is unchanged).
  # (No @impl here — a continuation clause of handle_call/3, whose @impl rides
  # the registration gate above, mirroring the sibling {:send_topic, …}.)
  def handle_call({:send_ctcp, source, ctcp_target, body}, _, state)
      when is_binary(source) and is_binary(ctcp_target) and is_binary(body) do
    reply_capturing(handle_ctcp_send(source, ctcp_target, body, state), "PRIVMSG #{ctcp_target} :#{body}")
  end

  # issue 2430 — the client's end-to-end encrypted message to a peer. Not a
  # PRIVMSG in any sense the rest of this module knows: nothing is persisted
  # (`Scrollback.Message` would refuse the body anyway), nothing is echoed,
  # no query window opens, and `LineSplit` never sees it — the frame is
  # `E2e.fragment/5`'s, sized against the same worst-case relay budget. The
  # lines go through `E2ePacer`, so the reply means ACCEPTED: some lines may
  # still be waiting in the pacer when it returns.
  # (No @impl here — a continuation clause of handle_call/3, whose @impl
  # rides the registration gate above.)
  def handle_call({:send_e2e, target, verb, lane, {from, to} = addresses, payload, expires_at}, _, state)
      when is_binary(target) and is_atom(verb) and is_atom(lane) and is_binary(from) and is_binary(to) and
             is_binary(payload) and (is_nil(expires_at) or is_integer(expires_at)) do
    # Channel E2E (protocol v63): the session enforces what the facade
    # gates — a channel target goes out only as `:msg` to `*`, and only to
    # a channel the subject is a member of. Membership is the only
    # authorisation channel E2E has.
    if e2e_channel_send_ok?(state, target, verb, to) do
      {reply, state} = queue_e2e_send(state, target, verb, lane, addresses, payload, expires_at)
      {:reply, reply, state}
    else
      {:reply, {:error, :bad_request}, state}
    end
  end

  # issue 2430 S1 — a copy of what one of the subject's devices sent, for
  # another of them (`Session.copy_e2e/6` checked both). It is queued and
  # pushed as a peer's message is (`put_e2e_entry/3`), flagged `own`, under
  # our nick and a msgid picked here, and it never goes on IRC — so it
  # needs no Client, and `@verb_policy` files it `:local`. What
  # differs is the refusal: the caller is answered, nothing is counted for
  # the undeliverable notice (a copy refused is simply missing on that
  # device), and no OS push goes out either way (it is our own text).
  # (No @impl here — a continuation clause of handle_call/3, whose @impl
  # rides the registration gate above.)
  def handle_call({:copy_e2e, from_did, %E2eKeys.Device{} = sibling, verb, payload}, _, state)
      when is_binary(from_did) and is_atom(verb) and is_binary(payload) do
    attrs = %{own: true, sender: state.nick, from_did: from_did, verb: verb, msgid: E2e.new_msgid(), payload: payload}
    {:reply, put_e2e_entry(state, sibling, attrs), state}
  end

  # issue 2486 — the user asks a peer for an encrypted chat
  # (`Session.ask_e2e/5`), or answers the peer's waiting request by asking
  # back. The line goes before the row (`send_consent/6`).
  # (No @impl here — a continuation clause of handle_call/3, whose @impl
  # rides the registration gate above, which refuses this request until 001.)
  def handle_call({:e2e_ask, target, from, payload}, _, state)
      when is_binary(target) and is_binary(from) and is_binary(payload) do
    now = DateTime.utc_now()
    {verb, plan} = state.subject |> E2eRequests.for_peer(state.network_id, target) |> E2eRequests.ask(target, now)

    case send_consent(state, target, verb, user_line({from, payload}), plan, now) do
      {:ok, _, {:put, request, _}, state} -> {:reply, {:ok, request}, state}
      {:error, _} = refused -> {:reply, refused, state}
    end
  end

  # issue 2486 — the user accepts or refuses the peer's waiting request
  # (`Session.answer_e2e/5`), a refusal with or without a device's line
  # (`answer_line/2`). Refused by the registration gate above until 001.
  def handle_call({:e2e_answer, id, answer, line}, _, state)
      when is_integer(id) and (answer == :refuse or (answer == :accept and is_tuple(line))) do
    now = DateTime.utc_now()

    with {:ok, row} <- fetch_e2e_request(state, id),
         {:ok, plan} <- E2eRequests.answer(row, now),
         {:ok, msgid, _, state} <- send_consent(state, row.peer, answer, answer_line(row, line), plan, now) do
      {:reply, {:ok, msgid}, state}
    else
      {:error, _} = refused -> {:reply, refused, state}
    end
  end

  # issue 2486 — the user dismisses a request (`Session.dismiss_e2e/4`). NOT
  # refused by the registration gate above: only a CANCEL writes a line, and
  # dismissing an answer or an expired request must work while upstream is
  # down.
  def handle_call({:e2e_dismiss, id, line}, _, state) when is_integer(id) do
    now = DateTime.utc_now()

    with {:ok, row} <- fetch_e2e_request(state, id),
         {kind, plan} when kind in [:cancel, :none] <- E2eRequests.dismiss(row, now),
         {:ok, state} <- dismiss_e2e_request(state, row, kind, plan, line, now) do
      {:reply, :ok, state}
    else
      {:error, _} = refused -> {:reply, refused, state}
    end
  end

  # #1225 — /notice outbound. Routing is #640's (echo keyed to the SOURCE
  # window, `dm_with: nil`, no `maybe_open_query_window`): a NOTICE opens no
  # window by convention, so the echo belongs where the operator typed it.
  # `source` is the display/persist window; `target` is the wire recipient
  # (nick OR channel). The service-target carve-out is `{:send_privmsg, …}`'s,
  # for the same W12 reason — a mistyped `/notice nickserv identify <pass>`
  # must reach the wire without leaving the secret in scrollback.
  #
  # The line still passes the `capture_outbound_ns_secret/3` choke point even
  # though `NSInterceptor`'s patterns are anchored on `PRIVMSG NickServ …` and
  # cannot match a NOTICE. That is the correct outcome, not an oversight:
  # services ignore notices, so an identify sent this way authenticates nothing
  # and staging a `pending_auth` for it would arm a rendezvous that can never
  # fire. Routing through the choke point anyway is what keeps this door
  # participating automatically if the interceptor ever learns a new shape.
  # (No @impl here — a continuation clause of handle_call/3, whose @impl rides
  # the registration gate above.)
  def handle_call({:send_notice, source, target, body}, _, state)
      when is_binary(source) and is_binary(target) and is_binary(body) do
    answered =
      if service_target?(target),
        do: handle_service_target_notice(target, body, state),
        else: handle_notice_send(source, target, body, state)

    reply_capturing(answered, "NOTICE #{target} :#{body}")
  end

  # issue 2179 — /msg to a channel at a membership level (`@#chan` ops-only,
  # `@+#chan` ops AND voiced). The wire verb and the row kind are a plain
  # PRIVMSG's; what differs is that the RECIPIENT decides the window. The peel
  # happens HERE, not at the web door, because this process holds the network's
  # 005 `STATUSMSG=` set — the same authority, and the same
  # `Identifier.peel_statusmsg/2` call, `EventRouter.strip_statusmsg_target/2`
  # uses to file every INBOUND copy of this line into `#chan`. One derivation,
  # both directions, so the operator's echo cannot land in a different window
  # from the one their channel-mates read it in.
  #
  # A target that peels NOTHING here is refused rather than sent. That is not
  # belt-and-braces over the controller's validator: the controller peels with
  # a snapshot taken through `Session.statusmsg/2`, and the only thing that can
  # be keyed on a target which is not a membership address is the raw target
  # itself — i.e. a scrollback row keyed `@#chan`, the outbound twin of the
  # phantom window #1303 removed on the inbound side. The refusal is what makes
  # "this arm cannot create a phantom window key" true of the arm and not only
  # of its caller. `:invalid_line` because it IS the target's shape that is
  # wrong, and it is the tag this facade's other shape guards already use.
  #
  # (No @impl here — a continuation clause of handle_call/3, whose @impl rides
  # the registration gate above.)
  def handle_call({:send_statusmsg, target, body}, _, state)
      when is_binary(target) and is_binary(body) do
    answered =
      case Identifier.peel_statusmsg(target, session_statusmsg(state)) do
        {channel, level} when is_binary(level) ->
          handle_statusmsg_send(target, channel, level, body, state)

        {_, nil} ->
          {:reply, {:error, :invalid_line}, state}
      end

    # Routed through the choke point for the same reason the NOTICE door is:
    # `NSInterceptor` cannot match a channel target today, and keeping the door
    # in the path is what makes it participate automatically if it ever learns
    # a new shape. No `service_target?/1` branch, though — a channel is never a
    # `*Serv`, so the W12 carve-out has nothing to carve here.
    reply_capturing(answered, "PRIVMSG #{target} :#{body}")
  end

  # Sends `TOPIC <channel> :<body>` upstream. NO optimistic persist +
  # broadcast here — issue #22: the upstream IRC server echoes the TOPIC
  # back, EventRouter's unsolicited-TOPIC handler builds the canonical
  # :topic persist effect + :topic_changed broadcast. Persisting here
  # too duplicated the scrollback row + emitted a second topic_changed
  # event. UX trade-off accepted: topic visibly updates after one RTT.
  def handle_call({:send_topic, channel, body}, _, state)
      when is_binary(channel) and is_binary(body) do
    case Client.send_topic(state.client, channel, body) do
      :ok -> {:reply, :ok, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # Sends `NICK <new>` upstream. No scrollback row written here — the
  # upstream replays the NICK back; EventRouter's NICK handler then
  # reconciles `state.nick` (state.nick == old_nick path) and emits the
  # per-channel `:nick_change` persist effects. Nick validation lives at
  # the facade boundary (`Session.send_nick/3` calls
  # `Identifier.safe_line_token?/1` before this handler fires); the
  # `Client.send_nick/2` byte-boundary gate is the second line of
  # defense for malformed values that bypass the facade.
  #
  # #1894 — a manual nick change DROPS any outstanding away-rename
  # restore, whether or not the line reaches the wire. The subject has
  # just named the nick they want; sending them somewhere else when the
  # away clears would overrule a choice they made more recently than ours,
  # and they would have no way to tell what did it.
  #
  # The DOOR is what distinguishes theirs from ours — this handler is only
  # ever reached from `Session.send_nick/3` — so nothing here has to guess
  # from the string, which would misread a subject who manually types the
  # very nick we were going to restore them to.
  # issue 2656 — the same door is what tells keepnick the operator chose a
  # nick (`keep_nick_on_user_nick/2`), for the reason #1894 gives above.
  def handle_call({:send_nick, new_nick}, _, state) when is_binary(new_nick) do
    state = state |> Map.put(:away_nick_restore, nil) |> keep_nick_on_user_nick(new_nick)

    case Client.send_nick(state.client, new_nick) do
      :ok -> {:reply, :ok, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # T32 (channel-client-polish S1.2): writes `QUIT :<reason>` upstream.
  # Synchronous so the caller (`Grappa.Networks.disconnect/2`) can follow
  # up with `Session.stop_session/2` knowing the QUIT line is on the
  # wire — otherwise the abrupt `:shutdown` would close the socket
  # before `Client.send_quit/2` got a chance to run.
  def handle_call({:send_quit, reason}, _, state) when is_binary(reason) do
    case Client.send_quit(state.client, reason) do
      :ok -> {:reply, :ok, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # Bundle C — /oper <name> <password> upstream. Password REDACTED from
  # any log line: this handler emits a STATIC message body (no string
  # interpolation of user input) and threads the operator name through
  # the already-allowlisted `:nick` Logger metadata key. Static message
  # body is load-bearing — if the operator inverts arg order and types
  # `/oper <password> <name>`, the password lands in the `name` slot;
  # an interpolated message would write that password to disk. The
  # Client.send_oper call wraps a private send_line which only logs
  # `reject_invalid_line/1` on the rejection path (which carries no
  # body), so the secret can't leak there either.
  def handle_call({:send_oper, name, password}, _, state)
      when is_binary(name) and is_binary(password) do
    Logger.info("OPER request submitted", verb: :oper, nick: name)

    case Client.send_oper(state.client, name, password) do
      :ok -> {:reply, :ok, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # Bundle C — /quote <raw IRC line> escape hatch. Whole line is
  # validated (no embedded CRLF/NUL) at the Client boundary then sent
  # verbatim. We log the byte size (not the body) to keep operator
  # observability without dumping arbitrary user input — operators
  # who need to debug the wire can use the existing IRC log stream.
  #
  # #540 B1 — a raw `/quote WHO ...` primes the WHO accumulator here, exactly
  # like `:send_who`, so its 352/315 reply surfaces the WhoModal instead of
  # being dropped as unsolicited (the "no error, no output" hole). This
  # mirrors the sibling `capture_outbound_ns_secret/3` outbound-line sniff:
  # both give a subsequent inbound reply the state it needs to be handled.
  def handle_call({:send_raw, line}, _, state) when is_binary(line) do
    Logger.debug("raw IRC line submitted via /quote (#{byte_size(line)} bytes)",
      verb: :raw
    )

    state = maybe_prime_raw_who(state, line)
    result = Client.send_raw(state.client, line)
    {:reply, result, capture_outbound_ns_secret(state, line, result)}
  end

  # ---------------------------------------------------------------------------
  # S5.2 — Channel-ops verb handlers
  # ---------------------------------------------------------------------------
  # All chunked verbs (/op /deop /voice /devoice /ban /unban) delegate to
  # ModeChunker.chunk/3 with `ISupport.modes/1` (the ISUPPORT MODES= value,
  # default 3). The chunker splits the param list into N-mode slices and
  # returns one {mode_str, params_slice} per chunk; we send each as a
  # separate MODE line. The mode letter is repeated once per param by the
  # chunker ("+ooo alice bob carol").
  #
  # The /mode raw verb is verbatim pass-through — NO chunking applies; the
  # caller is responsible for parameter count. This is the power-user
  # escape hatch and intentionally bypasses the MODES= limit guard.
  #
  # All verbs use handle_call (not handle_cast) so the caller can observe
  # the `:ok` reply and know the send path has been queued to the socket.

  def handle_call({:send_op, channel, nicks}, _, state)
      when is_binary(channel) and is_list(nicks) do
    send_chunked_mode(state, channel, "+o", nicks)
  end

  def handle_call({:send_deop, channel, nicks}, _, state)
      when is_binary(channel) and is_list(nicks) do
    send_chunked_mode(state, channel, "-o", nicks)
  end

  def handle_call({:send_voice, channel, nicks}, _, state)
      when is_binary(channel) and is_list(nicks) do
    send_chunked_mode(state, channel, "+v", nicks)
  end

  def handle_call({:send_devoice, channel, nicks}, _, state)
      when is_binary(channel) and is_list(nicks) do
    send_chunked_mode(state, channel, "-v", nicks)
  end

  def handle_call({:send_kick, channel, nick, reason}, _, state)
      when is_binary(channel) and is_binary(nick) and is_binary(reason) do
    {:reply, Client.send_kick(state.client, channel, nick, reason), state}
  end

  # :send_ban — derive ban mask from userhost_cache when the arg is a bare nick
  # (no `!` or `@`). Explicit mask passes through unchanged. Derivation:
  #   - Cache hit → `*!*@host` (host-ban, preferred over nick-ban for stickiness)
  #   - Cache miss → `nick!*@*` (nick-ban fallback; best-effort without WHOIS)
  def handle_call({:send_ban, channel, mask_or_nick}, _, state)
      when is_binary(channel) and is_binary(mask_or_nick) do
    mask = derive_ban_mask(mask_or_nick, state)
    send_chunked_mode(state, channel, "+b", [mask])
  end

  def handle_call({:send_unban, channel, mask}, _, state)
      when is_binary(channel) and is_binary(mask) do
    send_chunked_mode(state, channel, "-b", [mask])
  end

  # INVITE wire order: RFC 2812 §3.2.7 — `INVITE <nick> <channel>`.
  def handle_call({:send_invite, channel, nick}, _, state)
      when is_binary(channel) and is_binary(nick) do
    {:reply, Client.send_invite(state.client, channel, nick), state}
  end

  # P-0d/#571 — LUSERS [<mask> [<server>]] upstream. Reply numerics fold into
  # state.lusers_pending; 266 RPL_GLOBALUSERS flushes the bundle. No
  # accumulator priming needed — 251 RPL_LUSERCLIENT resets the accumulator on
  # arrival. #571 forwards the optional mask/server (was dropped): a non-`*`
  # mask forces bahamut's live recount past the 180s cache; a server routes
  # the query remotely. Client.send_lusers/3 gates each token at the byte
  # boundary (nil/nil = bare LUSERS).
  def handle_call({:send_lusers, mask, server}, _, state) do
    {:reply, Client.send_lusers(state.client, mask, server), state}
  end

  # #127 — /info, /version, /motd. Each primes its accumulator BEFORE putting
  # the command on the wire, so the reply burst folds into a modal instead of
  # $server (the pending flag IS the explicit-request signal — for MOTD it is
  # what separates an on-demand /motd from the connect-time auto-MOTD). Priming
  # before the send is safe: replies can only arrive after the send returns
  # (same mailbox-serialized ordering :send_who relies on).
  # #1088 — `reply_to` is stashed in the accumulator alongside the lines,
  # because the accumulator is the only structure that already survives from
  # the request to the reply burst that answers it. The drain lifts it back
  # out into the effect; `apply_effects` addresses the bundle with it.
  def handle_call({:send_info, reply_to}, _, state) do
    {:reply, Client.send_info(state.client), %{state | info_pending: %{lines: [], reply_to: reply_to}}}
  end

  def handle_call({:send_version, reply_to}, _, state) do
    {:reply, Client.send_version(state.client), %{state | version_pending: %{lines: [], reply_to: reply_to}}}
  end

  # #374 — /motd [<target>]. The optional target routes the query through a
  # named server (or 402 ERR_NOSUCHSERVER when unknown); nil keeps the bare
  # /motd. Priming motd_pending is target-independent — the reply burst (or
  # 402 terminator) drains the modal either way.
  def handle_call({:send_motd, target, reply_to}, _, state) do
    {:reply, Client.send_motd(state.client, target), %{state | motd_pending: %{lines: [], reply_to: reply_to}}}
  end

  # #992 — /admin [<target>]. Same optional-target shape as /motd (bahamut
  # routes both through the same `hunt_server`), and the same
  # target-independent priming: whichever of the four terminators comes back
  # — 259, 423, 402 or 447 — drains the modal and clears the flag.
  def handle_call({:send_admin, target, reply_to}, _, state) do
    {:reply, Client.send_admin(state.client, target), %{state | admin_pending: %{lines: [], reply_to: reply_to}}}
  end

  # #238/#513 — /links [<mask>]. Prime the accumulator BEFORE the send so the
  # 364/365 burst folds into a bundle instead of the generic $server
  # scan-route notice (the pending flag IS the explicit-request signal —
  # an unsolicited 364/365, which an ircd never emits, is a no-op). The
  # optional mask filters the reply to matching server names; nil is the
  # full mesh. Priming before the send is safe: replies only arrive after
  # the send returns (mailbox-serialized ordering, same as /motd).
  #
  # #513b — refuse (do NOT clobber) while a FRESH /links is in flight: two
  # requests within ~15ms would otherwise share one un-keyed accumulator and
  # the second bundle would be silently lost. `requested_at` is a monotonic
  # stamp; the clobber stays the recovery path but is gated on staleness so a
  # withheld 365 / 481-denied request (neither clears links_pending) can never
  # brick /links — past @links_stale_ms a fresh request clobbers + re-sends.
  # `is_integer(ts)` guard first: `now - nil` would raise, and `n < nil` is
  # `true` under Erlang term order — never compare against a possibly-nil ts.
  def handle_call({:send_links, mask, reply_to}, _, state) do
    now = System.monotonic_time(:millisecond)

    case state.links_pending do
      %{requested_at: ts} when is_integer(ts) and now - ts < @links_stale_ms ->
        {:reply, {:error, :links_in_flight}, state}

      _ ->
        {:reply, Client.send_links(state.client, mask),
         %{
           state
           | links_pending: %LinksAccum{mask: mask, requested_at: now, reply_to: reply_to}
         }}
    end
  end

  # Channel directory (#84) refresh trigger. Two clauses, ordered, behind
  # the registration gate (issue 2728: before 001 there is nothing to send
  # `LIST` to, and the gate refuses before any timer is armed):
  #
  #   1. `run: nil` — the happy path. Put
  #      `LIST` on the wire FIRST (so a transport error short-circuits with
  #      no DB churn), then arm the watchdog and record the in-flight
  #      tracker. It touches NO row: issue 2046 deferred the whole write to
  #      the 323, so the prior snapshot stays servable until the new one is
  #      complete. The streamed 321/322/323 capture is Task C3; the watchdog
  #      handler is `:directory_refresh_timeout` below.
  #   2. catch-all (`run` non-nil) — a refresh is already
  #      streaming. The run's presence IS the guard; reply
  #      `{:error, :already_refreshing}` and leave the in-flight run untouched.
  def handle_call(:refresh_directory, _, %{directory: %DirectoryIngest{run: nil} = ingest} = state) do
    case Client.send_line(state.client, "LIST\r\n") do
      :ok ->
        timer = Process.send_after(self(), :directory_refresh_timeout, ingest.timeout_ms)
        now = System.monotonic_time(:millisecond)

        {:reply, :ok, %{state | directory: DirectoryIngest.start(ingest, now, timer)}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call(:refresh_directory, _, state) do
    {:reply, {:error, :already_refreshing}, state}
  end

  # Issue 2046 — is a `LIST` capture streaming right now? The one fact
  # `ChannelDirectory.list/3` cannot read off the table: with persistence
  # deferred, a running capture leaves every row exactly as it found it, so
  # "no snapshot AND a capture under way" (`:loading`) and "no snapshot and
  # nobody looking" (`:unknown`) are the same rows and different answers.
  #
  # Answering it from the mailbox is what makes the 323 write invisible to a
  # reader: this call queues BEHIND the handler that performs it, so a web
  # request that asks first and reads second can never observe the partition
  # mid-replace. `DirectoryController.index/2` owns that ordering.
  def handle_call(:directory_refreshing?, _, state) do
    {:reply, DirectoryIngest.in_flight?(state.directory), state}
  end

  # #581 — start the visitor "recover my identity" sequence (A3: ack
  # immediately, steps ride async broadcasts). Clauses ordered: (1) a
  # recovery already in flight is refused (one FSM per session); (2) a
  # visitor subject is gated then started; (3) any other subject hits the
  # visitor-only guard. The `recover_identity: %RecoverIdentity{}` guard
  # also makes the numeric-feed `handle_info` clause below unambiguous.
  def handle_call(:recover_identity, _, %{recover_identity: %RecoverIdentity{}} = state) do
    {:reply, {:error, :in_progress}, state}
  end

  def handle_call(:recover_identity, _, %{subject: {:visitor, _}} = state) do
    if "r" in Map.get(state, :umodes, []) do
      # Already `+r` — identified, nothing to recover.
      {:reply, {:error, :already_identified}, state}
    else
      # #581 review-#1 — resolve the secret + registered nick from the
      # PERSISTENT credential (via the injected reader), NOT live state:
      # `state.pending_password` is one-shot cleared at 001, so a session
      # parked after connect would otherwise ALWAYS see `nothing_to_recover`
      # while the button (reading `password_encrypted`) stays offered. Both
      # now resolve `Credential.recover_secret/1`. A nil/absent secret =
      # anon visitor / no stored NickServ secret → never blind-`IDENTIFY`
      # (#561 pt3), the "nothing to recover" outcome `/recover` reports.
      case recover_source(state) do
        {:ok, {cred_nick, secret}} ->
          fsm = RecoverIdentity.init(cred_nick, secret)
          {_, next, lines} = RecoverIdentity.step(fsm, :start)

          state =
            state
            |> emit_reply_lines(lines, :recover_identity)
            |> broadcast_recover_events(:idle, next)

          timer = Process.send_after(self(), :recover_timeout, @recover_timeout_ms)

          # issue 2656 — a keepnick try sent just before this is no longer
          # keepnick's to read. From here the #581 clause owns 433/437, and a
          # 438/435 answering the sequence's OWN NICK must not be taken for a
          # refusal of keepnick's try (route + stop + a stop row blaming the
          # wrong NICK). The tick's identity guard sends no new try while the
          # sequence runs. GhostRecovery needs no twin of this: it arms only
          # on a REGISTRATION 433 (`pending_password` is cleared at 001,
          # before keepnick's chain arms), so no try of ours can be in flight.
          state = Map.put(state, :keep_nick_in_flight?, false)
          {:reply, :ok, %{state | recover_identity: next, recover_timer: timer}}

        {:error, :nothing_to_recover} ->
          {:reply, {:error, :nothing_to_recover}, state}
      end
    end
  end

  def handle_call(:recover_identity, _, state) do
    {:reply, {:error, :not_visitor}, state}
  end

  # #376/#1251 — /banlist <#chan> [mode]. Mirror of :send_whowas shape but
  # keyed by `{channel, mode}`, not nick. Two effects: (1) prime the
  # accumulator in state.list_mode_pending so EventRouter folds the list rows
  # into it (the end numeric drains it as :list_mode_bundle); (2) emit
  # `MODE #chan <mode>\r\n`. #537 — the facade passes `channel` RAW; the
  # accumulator KEY folds network-aware here (`fold_key/2`), and
  # `channel_display` is the FOLDED key (channels have no separate display
  # form — the card header shows the canonical spelling, per #364/option B;
  # unlike WHOWAS, which is nick-keyed and preserves display case). The
  # MODE line ships the RAW `channel` upstream (wire stays as-typed). On
  # send_line failure the accumulator stays primed — harmless until the
  # next query replaces the entry, and the S10 sweep evicts it anyway.
  #
  # #1251 — the mode is GATED on this network's own 005: only a letter the
  # ircd advertises as type A (`CHANMODES` class a) AND grappa knows the
  # numeric pair for is accepted. A letter outside that set is refused here
  # rather than put on the wire, because a query whose reply numerics we
  # cannot recognise would never terminate (vjt's ruling). The same set is
  # published to clients on `isupport_changed`, so a well-behaved client
  # never reaches this arm.
  def handle_call({:send_list_mode, channel, mode, reply_to}, _, state)
      when is_binary(channel) and is_binary(mode) do
    isupport = Map.get(state, :isupport, ISupport.default())

    if mode in ListModes.queryable(isupport) do
      chan_key = fold_key(state, channel)

      next_pending =
        prime_pending(state.list_mode_pending, {chan_key, mode}, %ListModeAccum{
          channel_display: chan_key,
          mode: mode,
          reply_to: reply_to
        })

      next_state = %{state | list_mode_pending: next_pending}
      {:reply, Client.send_list_mode(state.client, channel, mode), next_state}
    else
      {:reply, {:error, :unsupported_list_mode}, state}
    end
  end

  # C2 — /whois <nick>. Two effects: (1) prime the accumulator entry in
  # state.whois_pending so EventRouter folds 311/312/313/317/319 into it;
  # (2) emit `WHOIS nick\r\n`. The entry's `target_display` is the user-
  # typed nick (case preserved); EventRouter folds (ASCII, #121/#525) for
  # the lookup key. Replaces any prior accumulator for the same target
  # (running /whois twice without an 318 in between drops the first).
  # On send_line failure the accumulator stays primed — a transient send
  # error doesn't strand the whois flow because no numerics will arrive
  # to drain it; harmless until the next /whois replaces the entry.
  # #198 — `server` is the optional RFC 2812 §3.6.2 target-server the query
  # routes through (nil for the single-arg form). The accumulator still keys
  # on `target` (the nick) — routing only changes which server answers, not
  # the bundle's target — so priming is identical; only the emitted frame
  # differs (`WHOIS <server> <nick>` vs `WHOIS <nick>`).
  # #606 — `origin` (`:user | :rail`) rides in the accumulator as `:source`
  # so it re-emerges on the `whois_bundle` wire event. `whois_pending` keys
  # per target nick, so two concurrent requests for one nick share this
  # accumulator and the last write of `:source` wins — deliberately NOT
  # fixed by splitting the key (the ircd numerics carry no request identity):
  # the cic consumer rule (rail takes its own + the shown nick's user bundle)
  # turns that collapse into a harmless cache hit, not a race.
  # #1088 — `reply_to` shares that per-target key and therefore that collapse:
  # if two CLIENTS whois the same nick inside one 318 window, the bundle goes
  # to whoever asked last and the first sees nothing. Not fixed by splitting
  # the key, for the same reason #606 declined to: the ircd numerics carry no
  # request identity, so the second bundle could not be told from the first
  # even with two accumulators. Losing a duplicate answer to a duplicate
  # question beats the fan-out this issue is removing.
  # Issue 2597 — `requester_admin?` is primed and replaced together with
  # `reply_to`, so under that collapse it still describes the client the
  # bundle goes to: the last asker's admin-ness decides what the last asker
  # sees.
  def handle_call({:send_whois, target, server, origin, reply_to, requester_admin?}, _, state)
      when is_binary(target) and (is_binary(server) or is_nil(server)) and
             origin in [:user, :rail] and is_boolean(requester_admin?) do
    nick_key = fold_key(state, target)

    next_pending =
      prime_pending(state.whois_pending, nick_key, %WhoisAccum{
        target_display: target,
        source: origin,
        reply_to: reply_to,
        requester_admin: requester_admin?
      })

    next_state = %{state | whois_pending: next_pending}
    {:reply, Client.send_whois(state.client, target, server), next_state}
  end

  # P-0c — /whowas <nick>. Mirror of :send_whois shape. Two effects:
  # (1) prime the accumulator entry in state.whowas_pending so EventRouter
  # appends 314 RPL_WHOWASUSER entries + folds 312 logoff_time into the
  # last entry; (2) emit `WHOWAS nick\r\n`. The entry's `target_display`
  # is the user-typed nick (case preserved); EventRouter folds (ASCII,
  # #121/#525) for the lookup key. Replaces any prior accumulator for the
  # same target (running /whowas twice without a 369 in between drops
  # the first). On send_line failure the accumulator stays primed —
  # harmless until the next /whowas replaces the entry.
  def handle_call({:send_whowas, target, reply_to}, _, state) when is_binary(target) do
    nick_key = fold_key(state, target)

    next_pending =
      prime_pending(state.whowas_pending, nick_key, %WhowasAccum{
        target_display: target,
        reply_to: reply_to
      })

    next_state = %{state | whowas_pending: next_pending}
    {:reply, Client.send_whowas(state.client, target), next_state}
  end

  # CP22 cluster B (channel-client-polish #14) — /who. Two effects:
  # (1) prime the accumulator entry in state.who_pending so EventRouter folds
  # 352 RPL_WHOREPLY rows into it; (2) emit `WHO <target>\r\n`. The 315
  # RPL_ENDOFWHO drain emits ONE ephemeral `{:who_reply, target_display,
  # users}` (a user-topic WhoModal — #169; nothing is persisted to
  # scrollback). #540 A2: `target` arrives RAW (Session.send_who/3 no longer
  # folds it — it may be a channel, a mask, or extended-WHO flag args like
  # `+s <server>`), so `target_display` preserves case for the modal header.
  # The accumulator KEY is folded here via `canonical_target/1` so
  # `#Chan`/`#chan` share one key (concurrent channel-WHO separation) WITHOUT
  # corrupting the raw wire form. Replaces any prior accumulator for the same
  # key (running /who twice without a 315 in between drops the first).
  # On send_line failure the accumulator stays primed — a transient send
  # error doesn't strand the WHO flow because no numerics will arrive to
  # drain it; the @pending_ttl_ms sweep on the next prime reaps it.
  def handle_call({:send_who, target, reply_to}, _, state) when is_binary(target) do
    chan_key = fold_key(state, target)

    next_pending =
      prime_pending(state.who_pending, chan_key, %{
        target_display: target,
        replies: [],
        reply_to: reply_to
      })

    next_state = %{state | who_pending: next_pending}
    {:reply, Client.send_who(state.client, target), next_state}
  end

  # #140 — /names <#channel>. Two effects: (1) prime the accumulator
  # entry in state.names_pending so EventRouter folds 353 RPL_NAMREPLY
  # rows into it; (2) emit `NAMES #channel\r\n`. #537 — the facade now
  # passes `target` RAW; the accumulator KEY + `target_display` both fold
  # network-aware here (`fold_key/2`) so the names_reply channel is
  # canonical (channels have no separate display form — option B). The
  # NAMES line ships the RAW `target` upstream (wire stays as-typed).
  # Replaces any prior accumulator for the same key (running /names twice
  # without a 366 in between drops the first). On send_line failure the
  # accumulator stays primed — a transient send error doesn't strand the
  # NAMES flow because no numerics will arrive to drain it; harmless until
  # the next /names replaces the entry. The reply is the network-wide
  # ephemeral names_reply (Topic.user); the operator's focused window is
  # irrelevant, so no origin_window is threaded (modal renders
  # network-scoped, last-write-wins).
  def handle_call({:send_names, target, reply_to}, _, state) when is_binary(target) do
    chan_key = fold_key(state, target)

    next_pending =
      prime_pending(state.names_pending, chan_key, %{
        target_display: chan_key,
        names: [],
        reply_to: reply_to
      })

    next_state = %{state | names_pending: next_pending}
    {:reply, Client.send_names(state.client, target), next_state}
  end

  # User-mode change on own nick. Uses state.nick (reconciled at 001).
  def handle_call({:send_umode, modes}, _, state) when is_binary(modes) do
    {:reply, Client.send_umode(state.client, state.nick, modes), state}
  end

  # Raw verbatim MODE — no chunking. Target can be channel or nick.
  # The params list is joined with spaces.
  def handle_call({:send_mode, target, modes, params}, _, state)
      when is_binary(target) and is_binary(modes) and is_list(params) do
    line =
      case params do
        [] -> "MODE #{target} #{modes}\r\n"
        _ -> "MODE #{target} #{modes} #{Enum.join(params, " ")}\r\n"
      end

    {:reply, Client.send_line(state.client, line), state}
  end

  # S5.4: irssi-convention topic clear — sends `TOPIC #chan :` (empty trailing).
  # This clears the channel topic on servers that honour RFC 2812 §3.2.4:
  # an empty trailing parameter signals "no topic". The inbound TOPIC event
  # that the server echoes back will update the topic cache via EventRouter.
  def handle_call({:send_topic_clear, channel}, _, state) when is_binary(channel) do
    {:reply, Client.send_topic_clear(state.client, channel), state}
  end

  # Issues `AWAY :<reason>` upstream and records the timestamp + reason.
  # Safe_line_token guard lives on the facade (`Session.set_explicit_away/3`)
  # so injection-attempt vs no-session ordering is consistent.
  #
  # S4.3: the origin_window variant is the cicchetto-originated path where
  # GrappaChannel passes the window that issued the /away command. Updates
  # `last_command_window` so NumericRouter can correlate 305/306 replies.
  # S4.2: if labeled-response is active, generate + track a label for the
  # AWAY command so 305/306 echo it back.
  def handle_call({:set_explicit_away, reason, origin_window}, _, state)
      when is_binary(reason) do
    {label, next_state} = prepare_label(state, origin_window)
    final_state = set_explicit_away_internal(next_state, reason, label)
    {:reply, :ok, final_state}
  end

  def handle_call({:set_explicit_away, reason}, _, state) when is_binary(reason) do
    next_state = set_explicit_away_internal(state, reason, nil)
    {:reply, :ok, next_state}
  end

  # S3.2: explicit away unset — user issued bare `/away`. Only honours the
  # call when currently `:away_explicit`; any other state is a no-op that
  # returns `{:error, :not_explicit}` so callers can surface "you weren't
  # away explicitly" feedback to the user.
  #
  # S4.3: the origin_window variant updates last_command_window.
  def handle_call({:unset_explicit_away, origin_window}, _, %{away_state: %AwayState{state: :away_explicit}} = state) do
    {label, next_state} = prepare_label(state, origin_window)
    final_state = unset_away_internal(next_state, label)
    # GH #417 — `/back` clears the persisted away (only here + the bare arm
    # below, NOT in the shared unset_away_internal which also serves the
    # auto-unset path).
    persist_away_clear(final_state)
    {:reply, :ok, final_state}
  end

  def handle_call({:unset_explicit_away, origin_window}, _, state) do
    # Not currently away_explicit — no-op, but still update last_command_window.
    {_, next_state} = prepare_label(state, origin_window)
    {:reply, {:error, :not_explicit}, next_state}
  end

  def handle_call({:unset_explicit_away}, _, %{away_state: %AwayState{state: :away_explicit}} = state) do
    next_state = unset_away_internal(state, nil)
    # GH #417 — `/back` clears the persisted away (see origin_window arm).
    persist_away_clear(next_state)
    {:reply, :ok, next_state}
  end

  def handle_call({:unset_explicit_away}, _, state) do
    {:reply, {:error, :not_explicit}, state}
  end

  # S3.2: auto-away set — driven by the WSPresence debounce. No-op when
  # `:away_explicit` (explicit takes precedence). Otherwise issues `AWAY
  # :<AwayState.auto_away_reason()>` upstream and transitions to `:away_auto`.
  def handle_call({:set_auto_away}, _, %{away_state: %AwayState{state: :away_explicit}} = state) do
    # Explicit takes precedence — ignore the auto signal entirely.
    {:reply, :ok, state}
  end

  def handle_call({:set_auto_away}, _, state) do
    next_state = set_auto_away_internal(state)
    {:reply, :ok, next_state}
  end

  # S3.2: auto-away unset — driven by the WSPresence reconnect event. No-op
  # when `:away_explicit` (don't clear an explicit away on reconnect) or
  # `:present` (nothing to do). Only acts on `:away_auto`.
  def handle_call({:unset_auto_away}, _, %{away_state: %AwayState{state: :away_auto}} = state) do
    next_state = unset_away_internal(state, nil)
    {:reply, :ok, next_state}
  end

  def handle_call({:unset_auto_away}, _, state) do
    # :away_explicit or :present — no-op.
    {:reply, :ok, state}
  end

  # Returns a snapshot of currently-joined channels
  # (`Map.keys(state.members)`) sorted alphabetically. Public via
  # `Grappa.Session.list_channels/2`. The "currently-joined" invariant
  # is preserved by EventRouter's self-JOIN wipe + self-PART/KICK
  # delete (Q1 of P4-1 cluster).
  def handle_call({:list_channels}, _, state) do
    channels = state.members |> Map.keys() |> Enum.sort()
    {:reply, {:ok, channels}, state}
  end

  # #550 + #474 B — the live upstream connection facts, read in one state pass:
  # the cached peer (destination the socket dialled) for the admin Sessions
  # inventory (#550), plus the transport TLS posture + whether the nick is
  # identified to services (the +r umode) for the server-window rail card
  # (#474 B). `{:error, :no_peer}` in every not-connected window (pre-connect,
  # mid-reconnect, socket just closed) is the honest degraded signal — no
  # fabricated address. ONE accessor: `Grappa.Session.connection_info/3`
  # returns the full map; `Grappa.Session.peer_address/3` is the {server, port}
  # projection over this same call (no second overlapping handler). `tls` +
  # `umodes` via `Map.get` for the #216 hot-reload-safety contract (a session
  # started before #474 has neither key in state).
  #
  # #897 — `connected_at` rides along: it is the instant THIS link came up
  # (stamped at `:irc_connected`, so it resets with the socket), the only
  # honest anchor for "how long has the connection been up". The credential's
  # `connection_state_changed_at` cannot answer that — `Networks.connect/1`
  # no-ops without a DB write on an already-`:connected` row and a bouncer
  # restart leaves the row `:connected`, so the column outlives the link. It
  # belongs HERE, inside the live-only facts, precisely so it disappears with
  # them when there is no live socket. `Map.get` for the same #216 contract.
  def handle_call({:connection_info}, _, %{peer_address: nil} = state) do
    {:reply, {:error, :no_peer}, state}
  end

  def handle_call({:connection_info}, _, state) do
    info = %{
      server: state.peer_address,
      port: state.peer_port,
      tls: Map.get(state, :tls, false),
      # #388 — the normalized verdict, not a hand-spelled `"r" in umodes`:
      # this field is what cic's registration + recover launchers gate on,
      # so on a solanum/OFTC network the bahamut-only spelling reported a
      # permanent "not identified".
      registered: IdentityState.identified?(state),
      connected_at: Map.get(state, :connected_at)
    }

    {:reply, {:ok, info}, state}
  end

  # #537 INC-2.3 — the network's CASEMAPPING for the stateless web-edge
  # (controllers, GrappaChannel topic join) to fold a user-typed KEY the same
  # way this Server did at write time. `session_casemapping/1` reads
  # `state.isupport` (Map.get hot-safe). Public via `Grappa.Session.casemapping/2`,
  # which degrades to `:ascii` when there is no live pid.
  def handle_call(:casemapping, _, state) do
    {:reply, session_casemapping(state), state}
  end

  # #1301 — the network's advertised STATUSMSG sigil set, for the stateless
  # POST boundary to tell `@#chan` (a channel at ops level) from a malformed
  # target. Same `Map.get` hot-reload safety as `:casemapping`. Public via
  # `Grappa.Session.statusmsg/2`, which degrades to the bahamut default when
  # there is no live pid.
  def handle_call(:statusmsg, _, state) do
    {:reply, session_statusmsg(state), state}
  end

  # #247 — the authoritative /notify presence map for this session.
  # Public via `Grappa.Session.presence_snapshot/2`; consumed by the
  # channel after-join snapshot and the REST notify listing (DB list +
  # live map = both sources of truth, per the CLAUDE.md admin-listing
  # rule). `Map.get` for the hot-reload window.
  def handle_call(:presence_snapshot, _, state) do
    {:reply, Map.get(state, :presence, %{}), state}
  end

  # #247 — live watch-list sync after a `/notify add|del|clear`
  # mutation while connected. `added`/`removed` are display-form nick
  # lists (the controller computed the diff against Grappa.Notify);
  # translation to MONITOR/WATCH lines + map bookkeeping live in
  # `sync_presence/3`. A pre-arm session only updates the map — the
  # end-of-MOTD arm reads the DB list, which already carries the change.
  def handle_call({:notify_changed, added, removed}, _, state)
      when is_list(added) and is_list(removed) do
    {:reply, :ok, sync_presence(state, added, removed)}
  end

  # #162 — the stored ignore list changed (REST add/remove), so read it again,
  # as `init/1` does. The caller does not hand its list over: two requests at
  # once can reach this mailbox in the opposite order of their commits, and
  # the older list would stay in the filter (issue 2755). Whichever call runs
  # last here reads after both commits.
  def handle_call(:ignores_changed, _, state) do
    {:reply, :ok, Map.put(state, :ignores, ignores_for(state.subject, state.network_slug))}
  end

  @doc """
  Returns a snapshot of `state.members[channel]` in mIRC sort order
  (`@` ops alphabetical → `+` voiced alphabetical → plain alphabetical).
  Each entry: `%{nick: String.t(), modes: [String.t()]}`. Public via
  `Grappa.Session.list_members/3`.

  CP24 bucket E web/S8: returns `{:ok, :uninitialized}` if the
  channel has not yet observed a 366 RPL_ENDOFNAMES (joined but
  pre-NAMES, OR not joined at all). Returns `{:ok, [member()]}` —
  possibly empty — once NAMES has completed at least once. The
  REST `/members` controller maps `:uninitialized` to HTTP 204
  (cic shows "loading…") and the empty list to HTTP 200 + `{members:
  []}` (cic shows "no members"). Channel cold-snapshot
  (`push_members_if_seeded/4`) skips on `:uninitialized` so cic's
  WS surface stays consistent with REST.
  """
  def handle_call({:list_members, channel}, _, state) when is_binary(channel) do
    # #537 — the facade passes `channel` RAW; fold the members-map KEY
    # network-aware here (the members map + seeded_channels are keyed by
    # the folded channel via EventRouter's ingress dispatcher).
    channel = fold_key(state, channel)

    if MapSet.member?(state.seeded_channels, channel) do
      # M2 — same gender merge as the `members_seeded` broadcast
      # (apply_effects), so `GET /members` and the WS event never
      # disagree on the badge.
      sigils = session_member_sigils(state)

      members =
        state.members
        |> Map.get(channel, %{})
        |> Enum.map(fn {nick, modes} ->
          gender = Map.get(state.peer_profile_cache, fold_key(state, nick), %{})[:gender]
          %{nick: nick, modes: modes, gender: gender}
        end)
        |> Enum.sort_by(&{member_sort_tier(&1.modes, sigils), &1.nick})

      {:reply, {:ok, members}, state}
    else
      {:reply, {:ok, :uninitialized}, state}
    end
  end

  # Returns `%{channel => member_count}` for every SEEDED channel. Public via
  # `Grappa.Session.list_member_counts/2`.
  #
  # #505 — the bulk twin of `{:list_members, channel}`, for the `/me`
  # cold-load's per-window presence-hiding decision. Filters on
  # `seeded_channels` for the same reason `list_members/3` returns
  # `:uninitialized`: a pre-NAMES channel's count is unknowable, and
  # reporting it as `0` would read as "small channel" to the caller. A
  # channel the operator has PARTed is gone from `state.members` and so is
  # absent here too — it has no live count either.
  def handle_call(:list_member_counts, _, state) do
    counts =
      for {channel, members} <- state.members,
          MapSet.member?(state.seeded_channels, channel),
          into: %{},
          do: {channel, map_size(members)}

    {:reply, {:ok, counts}, state}
  end

  # Returns a snapshot of the topic cache for `channel`. Serves from cache —
  # no upstream query. Public via `Grappa.Session.get_topic/3`.
  def handle_call({:get_topic, channel}, _, state) when is_binary(channel) do
    # #364/#525/#537: the topic cache is WRITTEN with the network-folded key
    # (event_router ingress), so the read MUST fold the same way. `fold_key/2`
    # normalises the rfc1459 national chars for this network then ASCII-folds
    # (the facade now passes `channel` RAW) — a bare `String.downcase` missed
    # the cache for any non-ASCII channel (`#CAFÉ` → downcase `#café`).
    chan_key = fold_key(state, channel)

    case Map.get(state.topics, chan_key) do
      nil -> {:reply, {:error, :no_topic}, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  # Returns a snapshot of the channel_modes cache for `channel`. Serves from
  # cache — no upstream query. Public via `Grappa.Session.get_channel_modes/3`.
  def handle_call({:get_channel_modes, channel}, _, state) when is_binary(channel) do
    # #364/#525/#537: read the modes cache with the SAME network-folded key
    # the write side uses (see get_topic) — the facade passes `channel` RAW.
    chan_key = fold_key(state, channel)

    case Map.get(state.channel_modes, chan_key) do
      nil -> {:reply, {:error, :no_modes}, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  # #216: returns the per-network ISUPPORT capability table. Always
  # succeeds with at least the bahamut default. `Map.get` (not `state.isupport`)
  # so a live proc whose state predates the :isupport field — a plain hot
  # module reload does NOT run code_change/2 nor rewrite process state —
  # returns the default instead of KeyError-crashing the :transient proc on
  # the next per-channel WS after-join snapshot (which reaches here). See
  # ISupport hot-reload safety test + CLAUDE.md hot-load-reads-absent-field.
  def handle_call(:get_isupport, _, state) do
    {:reply, {:ok, Map.get(state, :isupport, ISupport.default())}, state}
  end

  # #1108: the live LINELEN, for the cold WS after-join snapshot — whose
  # sibling `:get_isupport` covers the rest of the same payload. Raw, not a
  # budget: the wire builder owns that projection, so there is exactly one.
  # Since #1390 the value comes out of the same table `:get_isupport`
  # returns; the two replies cannot drift because there is one field.
  def handle_call(:get_linelen, _, state) do
    {:reply, {:ok, ISupport.linelen(Map.get(state, :isupport, ISupport.default()))}, state}
  end

  # #229: returns the per-session umode set. Always succeeds ([] before the
  # 221 arrives). `Map.get` default (not `state.umodes`) so a live proc
  # whose state predates the :umodes field — a plain hot module reload does
  # NOT rewrite process state — returns [] instead of KeyError-crashing the
  # :transient proc on the next user-topic after-join snapshot (which
  # reaches here). See #229 umode hot-reload safety test.
  def handle_call(:get_umodes, _, state) do
    {:reply, {:ok, Map.get(state, :umodes, [])}, state}
  end

  # #480: returns the UPSTREAM flood allowance this connection has — the
  # class the inbound send throttle mirrors, derived from the umode set the
  # session already tracks plus the network's services flavour. Always
  # succeeds (`:ordinary` before the 221 arrives). `FloodAllowance.classify/1`
  # reads both facts with `Map.get` defaults, so a live proc whose state
  # predates either field answers `:ordinary` instead of KeyError-crashing —
  # and this one is reached on EVERY send, not just an after-join snapshot.
  def handle_call(:get_flood_allowance, _, state) do
    {:reply, {:ok, FloodAllowance.classify(state)}, state}
  end

  # #249: returns the per-session SUPPORTED umode set (004 RPL_MYINFO). Always
  # succeeds ([] before the 004 arrives). `Map.get` default (not
  # `state.supported_umodes`) so a live proc whose state predates the field —
  # a plain hot module reload does NOT rewrite process state — returns []
  # instead of KeyError-crashing the :transient proc on the next user-topic
  # after-join snapshot (which reaches here). See #249 hot-reload safety test.
  def handle_call(:get_supported_umodes, _, state) do
    {:reply, {:ok, Map.get(state, :supported_umodes, [])}, state}
  end

  # CP15 B3 + cluster #6: returns the snapshot-ready window-state
  # payload for `channel`. Single source of truth for the snapshot
  # projection lives on `WindowState.to_wire/3` — same Wire verbs the
  # apply_effects arms use at event-time, so snapshot + event are
  # LITERALLY the same expression.
  #
  # Returns `{:error, :not_tracked}` for absent / `:pending` / `:parked`
  # channels (cic learned `:pending` via the user-topic dispatch; cic
  # doesn't yet render `:parked`). Returns `{:ok, payload}` for the
  # three terminal states cic mirrors on the per-channel topic.
  def handle_call({:get_window_state, channel}, _, state) when is_binary(channel) do
    # #537 — the facade passes `channel` RAW; fold the window-state KEY
    # network-aware (window_state is keyed by the folded channel).
    channel = fold_key(state, channel)
    {:reply, WindowState.to_wire(state.window_state, state.network_slug, channel), state}
  end

  # #229/#249/#482: the per-session cold-WS-subscribe bundle pushed on the
  # user-topic after-join snapshot — the umode set (221), the server-advertised
  # supported umodes (004), and the `:invited` windows (#482). Folded into ONE
  # GenServer.call so `GrappaChannel.push_user_snapshot` makes a SINGLE
  # per-network round-trip on that hot path instead of three serial blocking
  # calls: #482's first cut added a THIRD call (alongside get_umodes /
  # get_supported_umodes), deepening the shared-session mailbox under
  # concurrent WS load and regressing user-topic broadcast latency (two
  # broadcast-timing e2e specs went red). One call, more data — reuse the verb.
  # Always succeeds — every field defaults empty.
  #
  # `Map.get` defaults (not `state.umodes` / `state.supported_umodes`) so a live
  # proc whose state predates a field — a plain hot module reload does NOT
  # rewrite process state — returns [] instead of KeyError-crashing the
  # :transient proc on the next after-join snapshot (see the #229 / #249
  # hot-reload safety tests, which still exercise the same defaults via the
  # untouched get_umodes / get_supported_umodes point accessors). Invited
  # windows funnel through the SAME `SessionWire.window_invited/3` verb the
  # event-time `{:invited, _, _}` broadcast uses, so snapshot + event payloads
  # stay byte-identical — including #902's `inviter`, which is why the nick
  # had to become window state rather than stay a scrollback-row field.
  #
  # No `Map.get` shim for `window_state`'s own #902 field: `WindowState` is
  # listed in `HotReload.LongLivedModules` `@state_helpers`, so
  # `Deploy.Preflight` reads the changed `defstruct` and refuses a hot
  # deploy. The COLD restart is what guarantees no pre-#902 struct is left
  # in a live proc for `invited_windows/2` to pattern-match against.
  def handle_call(:session_snapshot, _, state) do
    isupport = Map.get(state, :isupport, ISupport.default())

    {:reply,
     {:ok,
      %{
        umodes: Map.get(state, :umodes, []),
        supported_umodes: Map.get(state, :supported_umodes, []),
        # #388 — the normalized identity verdict rides the SAME snapshot, so
        # a client that reloads mid-session re-learns it without a second
        # round-trip. Without it cic's registration + recover launchers would
        # reappear on every reload of an already-identified session: the live
        # `session_identity_changed` edge fired long before the browser
        # subscribed, and nothing else on the user topic carries the verdict.
        identified: IdentityState.identified?(state),
        account: Map.get(state, :account),
        invited_windows: WindowState.invited_windows(state.window_state, state.network_slug),
        # issue 2323 — `:kicked` / `:failed`, for the same reason: the
        # greyed row survives a reload only if the snapshot says it exists.
        rejected_windows: WindowState.rejected_windows(state.window_state, state.network_slug),
        # issue 2089 — the DCC twin of `invited_windows`, riding the SAME
        # call for the SAME measured reason: #482 established what a second
        # serial blocking round-trip per network costs the login hot path.
        #
        # It is the whole reason a cold subscribe can be trusted. The
        # `dcc_offer` banner is broadcast once and PubSub does not replay,
        # so without this a reload leaves a file being held for the operator
        # that nothing on screen mentions — and it lapses unanswered. #482's
        # symptom exactly, on a store with a clock attached.
        held_dcc_offers: DccOffers.held_offers(state.dcc_offers, state.network_slug),
        # #1255 — the ISUPPORT table + LINELEN ride this snapshot because the
        # fact is per (subject, network), like everything else here. The cold
        # replay used to hang off the PER-CHANNEL snapshot, which sent the
        # same payload once per joined channel — and reached a client in NO
        # channel only through the `$server` pseudo-window's topic join, an
        # accident rather than a contract (measured; see the note in
        # `GrappaChannel.push_session_snapshot/2`). Folded into the existing
        # call rather than added as a sibling `get_isupport` / `get_linelen`
        # pair: this is the login hot path, and #482 already measured what a
        # third serial blocking call per network does to user-topic
        # broadcast latency.
        #
        # #1390 — `linelen` keeps its own snapshot key even though it now
        # lives inside the table beside it: the key is the client contract
        # `GrappaChannel` and `Session.Wire` read, and collapsing it would
        # be a wire change for zero behavioural gain.
        isupport: isupport,
        linelen: ISupport.linelen(isupport)
      }}, state}
  end

  # Returns the userhost cache entry for `nick`. Nick lookup is case-insensitive
  # (ASCII, #121/#525) — fold via Identifier.canonical_target at read time, mirroring
  # write-time folding in EventRouter. Returns {:ok, entry} or {:error, :not_cached}.
  # Public via `Grappa.Session.lookup_userhost/3`.
  #
  # This cache is NOT broadcast over PubSub — it is consumed internally by
  # S5's /ban mask derivation (Session.lookup_userhost/3 is the single
  # access path). A future reader should not add a broadcast "for consistency"
  # — the data goes stale fast (users change hosts) and the cache is an
  # optimistic performance hint, not a source of truth. Only the IRC upstream
  # is authoritative; WHOIS is the fallback when the cache misses.
  def handle_call({:lookup_userhost, nick}, _, state) when is_binary(nick) do
    nick_key = fold_key(state, nick)

    case Map.get(state.userhost_cache, nick_key) do
      nil -> {:reply, {:error, :not_cached}, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  @impl GenServer
  def handle_call({:send_join, channels, key}, _, state)
      when is_list(channels) and (is_nil(key) or is_binary(key)) do
    # PHASE-1 (post-cr-review cluster): converted from cast to call so
    # the `window_pending` broadcast inside `record_in_flight_join/2`
    # fires BEFORE the REST controller returns 202. Pre-conversion the
    # cast sat in the Session.Server mailbox under CI load, delaying
    # the broadcast by >5s and making cp15-b6-kicked time out at the
    # sidebar-row assertion. See `Session.send_join/4` doc for the full
    # rationale. Reply `:ok` AFTER `record_in_flight_join` so the
    # caller's wall clock includes the broadcast.
    #
    # #382: `channels` is the canonical-folded list from
    # `Session.send_join/4` (a single channel is a list-of-one).
    {reply, state} = join_channels(state, channels, key)
    {:reply, reply, state}
  end

  # #976 — the operator DECLINED an inbound invite. Purely local: IRC has no
  # DECLINE verb, so nothing is framed upstream and `state.client` is never
  # touched. The whole transaction is "drop the `:invited` window, then tell
  # every device".
  #
  # A `call`, not a cast, for two reasons that both matter at the REST door:
  # `{:error, :not_invited}` has to reach the controller (a decline of a
  # window that is not an invite is a caller bug, not something to swallow),
  # and the fan-out must have happened before the HTTP response returns, so
  # the acting device's own banner cannot be raced by its own optimism.
  #
  # ORDER: mutate, THEN broadcast — the #373 rename lesson. The broadcast is a
  # truthful "the decline is fully applied" barrier, so a device that reacts to
  # it by re-reading the session (or reconnecting into `invited_windows/2`)
  # cannot observe the invite still standing.
  #
  # #537 — the facade passes `channel` RAW; the window-state map is keyed by
  # the network-folded channel (EventRouter folds at ingress before
  # `{:invited, …}` is ever emitted), so fold here or a `#Chan` decline of a
  # `#chan` invite silently 404s.
  @impl GenServer
  def handle_call({:decline_invite, channel}, _, state) when is_binary(channel) do
    chan_key = fold_key(state, channel)

    case WindowState.decline_invite(state.window_state, chan_key) do
      {:ok, window_state} ->
        state = %{state | window_state: window_state}

        broadcast_window_state(
          state,
          SessionWire.window_invite_declined(state.network_slug, chan_key)
        )

        {:reply, :ok, state}

      {:error, :not_invited} = err ->
        {:reply, err, state}
    end
  end

  # issue 2089 — the operator DECLINED a held DCC offer. Purely local for
  # the same reason `{:decline_invite, _}` above is, plus one this door
  # has that the invite door does not: IRC HAS a `DCC REJECT` verb, and we
  # still send nothing.
  #
  # A REJECT would tell an unsolicited stranger two things at once — that
  # this nick is online, and that a human read their offer within the hold
  # window. That turns an ignored CTCP into a free presence-and-attention
  # probe. Sending nothing is indistinguishable from being away, offline,
  # or running a client that does no DCC, and the sender's own listening
  # socket times out on its own: that cost is bounded and theirs, the
  # oracle would not be.
  #
  # A `call` for the invite door's two reasons: `{:error, :not_held}` must
  # reach the controller as a 404, and the fan-out must precede the HTTP
  # response so the acting device cannot race its own banner.
  @impl GenServer
  def handle_call({:refuse_dcc_offer, offer_id}, _, state) when is_binary(offer_id) do
    case DccOffers.drop(state.dcc_offers, offer_id) do
      {:ok, %{channel: channel}, offers} ->
        state = %{state | dcc_offers: offers}
        broadcast_dcc_resolved(state, channel, offer_id, :refused)
        {:reply, :ok, state}

      {:error, :not_held} = err ->
        {:reply, err, state}
    end
  end

  # issue 2089 — the operator CONSENTED. Drop first, then spend the quota,
  # then dispatch: the offer leaves the held set on every path out of this
  # clause, including the refusals, because a device still showing the
  # banner would re-offer a file nothing will ever deliver.
  #
  # `Policy.admit_accept/1` is called ONCE PER ACCEPT, and this clause is
  # one of exactly two places that call it — issue 2143's auto-accept in
  # `take_dcc_offer/4` is the other, and the two are mutually exclusive
  # per offer (an auto-accepted offer is never held, so no handle ever
  # reaches this door). It is check-and-record in one atomic call, so
  # asking speculatively — at the REST door, say, to render a nicer
  # error — would spend the answer.
  @impl GenServer
  def handle_call({:accept_dcc_offer, offer_id}, _, state) when is_binary(offer_id) do
    case DccOffers.drop(state.dcc_offers, offer_id) do
      {:ok, held, offers} ->
        admit_dcc_accept(%{state | dcc_offers: offers}, offer_id, held)

      {:error, :not_held} = err ->
        {:reply, err, state}
    end
  end

  # issue 2089 — every held offer, in the wire shape the live event used.
  # Serves BOTH doors that need it: the cold-subscribe backfill and
  # `GET /dcc_offers`. One projection, so a banner rebuilt after a reload
  # cannot disagree with the one the event drew.
  @impl GenServer
  def handle_call({:list_dcc_offers}, _, state) do
    {:reply, {:ok, DccOffers.held_offers(state.dcc_offers, state.network_slug)}, state}
  end

  @impl GenServer
  def handle_cast({:send_part, channel, reason}, state)
      when is_binary(channel) and (is_nil(reason) or is_binary(reason)) do
    # UX-4 bucket H — eager local-state cleanup regardless of upstream
    # PART outcome. Pre-fix the operator's window stayed in the sidebar
    # forever if upstream rejected PART (442 ERR_NOTONCHANNEL on PART
    # against a chan we never joined; 403 ERR_NOSUCHCHANNEL on a
    # never-existed chan). No PART echo → EventRouter never runs its
    # cleanup → state.members keeps the (possibly absent) key → no
    # channels_changed broadcast → cic's channelsBySlug refetch never
    # fires → sidebar entry persists.
    #
    # Per the plan ("server best-effort sends PART but doesn't gate
    # window close") we now drop the per-channel local state right at
    # the cast handler. `PartCleanup.cleanup_local/2` is the single
    # source — same helper EventRouter's PART-echo self-arm calls when
    # upstream DOES echo PART successfully. Idempotent in both
    # directions: eager wipe of an unknown channel is a no-op except
    # for the channels_changed broadcast we always fire (it forces cic
    # to refetch GET /channels, which already won't include the
    # channel since the controller removed it from autojoin); upstream
    # PART echo arriving after our eager wipe sees the channel already
    # absent and runs the same cleanup harmlessly.
    #
    # Race trade: if upstream really keeps us in the channel (unusual —
    # PART is best-effort wire-level, the RFC doesn't permit servers
    # to refuse a member's PART), future PRIVMSGs on the channel would
    # land at scrollback channel=#ch with no state.members entry. cic
    # would render them on the (now-absent) window and the operator
    # would see a "ghost" channel resurface. Plan accepts this trade —
    # the race is theoretical (PART is wire-fast, ms-scale) and the
    # alternative is the persistent-ghost bug this bucket closes.
    # #537 — the facade passes `channel` RAW; the local-cleanup KEY folds
    # network-aware (members/window_state/caches are keyed folded). The
    # upstream PART line ships the RAW `channel` (wire stays as-typed).
    key = fold_key(state, channel)
    prev = state

    # issue 2703 — and a JOIN still held for 001 (or for the #347 +r defer)
    # is an intent this PART supersedes. Post-001 the two would reach the
    # ircd in order and leave the subject out of the channel; a held JOIN
    # left in the queue would go out AFTER the PART and reverse that.
    # Issue 2721 — the same holds for the boot set's copy of the channel,
    # which the plan sends at the same seam (`drop_from_autojoin/2`).
    state =
      state
      |> PartCleanup.cleanup_local(key)
      |> dequeue_join(key)
      |> drop_from_autojoin(key)

    broadcast_channels_changed(state)

    # #459 — emit archive_changed from the SESSION, here, once cleanup_local
    # has dropped the channel from the active set (state.members →
    # `Session.list_channels`). cic's archive_changed → GET /archive refetch
    # then reads the POST-PART keyset, so the just-closed channel is
    # archive-eligible (`list_archive/3` excludes only still-active targets).
    #
    # Pre-#459 the ONLY archive_changed came from the CONTROLLER
    # (`ChannelsController.delete/2`) and fired BEFORE this cast applied —
    # `Session.send_part` is a cast, so the controller's broadcast raced ahead
    # of the eager cleanup. The refetch it triggered saw the channel STILL in
    # `Session.list_channels`, excluded it from the archive, and (with no
    # ordering guard in cic's `loadArchive`) that stale response could win —
    # the closed channel silently missing from the archive section. Root of
    # the issue71-inc2 guardrail-1 flake AND a real user-visible defect
    # (archive-already-open never self-heals). Unconditional, like
    # `broadcast_channels_changed` above: covers a live-joined PART AND a PART
    # of a not-live-joined stale-autojoin channel (no self-PART echo → the
    # `{:parted}` effect never fires for those, so it cannot own this).
    broadcast_archive_changed(state)

    # #87 — persist the post-PART rejoin snapshot too. `broadcast_channels_changed/1`
    # above is UNCONDITIONAL (it forces cic's `GET /channels` refetch even on a
    # no-op eager wipe), but the `last_joined_channels` snapshot must only follow
    # a real keyset change — `maybe_persist_last_joined/2` gates on that. Pre-fix
    # this cast bypassed the persister entirely (the only call site was
    # `maybe_broadcast_channels_changed/2`, which this path does not use), so the
    # snapshot went stale: a visitor's parted channel kept surfacing in
    # `GET /channels` (its autojoin source IS this snapshot) and both subjects
    # rejoined the parted channel on the next reconnect.
    #
    # #1385 — the operator's own `/part` IS the departure event for this path
    # (there is no upstream echo to wait for, and `cleanup_local` above may
    # not even have moved the keyset), so the channel travels as `departed`.
    maybe_persist_last_joined(prev, state, [key])

    # Issue 2721 — before 001 we are in no upstream channel, so there is
    # nothing for a PART to leave: the local cleanup above IS the whole PART,
    # and the line would only earn a 451 from an ircd that has not registered
    # us yet. Issue 2744 — the same holds inside the +r defer for every
    # channel whose JOIN is still held, and there the line earns a 442. See
    # `part_on_wire?/3`.
    phase = link_phase(state)

    if part_on_wire?(phase, prev, key) do
      case Client.send_part(state.client, channel, reason) do
        :ok ->
          {:noreply, state}

        {:error, :invalid_line} ->
          Logger.warning("send_part cast rejected: invalid channel name", channel: inspect(channel))
          {:noreply, state}

        # Transport-level failure (no socket, closed, etc.). Local
        # cleanup already ran above (PartCleanup.cleanup_local +
        # broadcast_channels_changed); the upstream PART wire frame is
        # the best-effort echo that doesn't gate the operator's intent.
        # Log + swallow so a mid-reconnect /part doesn't crash the
        # Session.Server (it would respawn cleanly but the cast caller
        # has no way to surface a tagged error anyway).
        {:error, reason} ->
          Logger.warning("send_part cast rejected: transport unavailable",
            channel: inspect(channel),
            reason: inspect(reason)
          )

          {:noreply, state}
      end
    else
      Logger.info("PART not sent upstream: not in the channel, #{why_plan_unfired(phase)}",
        channel: inspect(channel)
      )

      {:noreply, state}
    end
  end

  # Issue 2744 — does the PART of `chan_key` owe the ircd a line? Only when
  # the ircd can have us in that channel.
  #
  #   * `:ready` — always. A JOIN may still be in flight, and the ircd takes
  #     the two in order, so the PART that follows it leaves the channel.
  #   * `:deferring` — for a channel we are in (a forced join, or a JOIN the
  #     door released at its ceiling), and for one whose released JOIN has no
  #     answer yet, by the rule `:ready` follows. A JOIN still held and a boot
  #     channel the plan has not JOINed are neither. `prev` is the state
  #     before this PART's local cleanup, which has already dropped the
  #     channel from `members` and from the queue.
  #   * before 001 — never: we are in no channel.
  @spec part_on_wire?(link_phase(), t(), String.t()) :: boolean()
  defp part_on_wire?(:ready, _, _), do: true

  defp part_on_wire?(:deferring, prev, chan_key),
    do: Map.has_key?(prev.members, chan_key) or join_unanswered?(prev, chan_key)

  defp part_on_wire?(_, _, _), do: false

  # Issue 2744 — a JOIN of `chan_key` is on the wire and nothing answered it.
  # The hold records its JOIN in flight too (`hold_for_plan/4`), so an entry
  # still in the queue is the one that has NOT been written.
  @spec join_unanswered?(t(), String.t()) :: boolean()
  defp join_unanswered?(state, chan_key) do
    Map.has_key?(state.in_flight_joins, chan_key) and
      not Enum.any?(queued_joins(state), fn {c, _} -> fold_key(state, c) == chan_key end)
  end

  # Deferred Client.start_link/1 from `handle_continue({:start_client, _}, _)`'s
  # backoff branch. Pairs with the Backoff lookup at start: when the
  # delay timer fires, do the actual start. Same `do_start_client/2`
  # path so the `:client_start_failed` shape is identical.
  @impl GenServer
  def handle_info({:start_client_after_backoff, client_opts}, state) do
    do_start_client(client_opts, state)
  end

  # U-2 (UD7): IRC.Client signals `:irc_connected` when TCP/TLS handshake
  # succeeded and NICK/USER were sent — the "connect phase" boundary.
  # Re-fire it as `{:session_phase, ref, :connected}` toward `notify_pid`
  # so `Visitors.Login.wait_for_ready/5` can distinguish a TCP-blackhole
  # `:connect_timeout` from a rDNS-blocked `:welcome_timeout`. Does NOT
  # clear the notify slot — that happens at 001 via `maybe_fire_notify/1`
  # (the `:welcomed` phase + outer `:session_ready` contract).
  #
  # #215 — stamp `connected_at` (duration anchor) + emit the `:connected`
  # session-lifecycle event. The two former clauses (notify vs bare)
  # collapsed into one path + `maybe_notify_session_phase/2` so the emit is
  # not duplicated / missed on either.
  # #1946 — one ISON sweep. Only ever armed when the mechanism resolved to
  # `:ison` and the watch list is non-empty (`schedule_presence_poll/1`), so a
  # tick here always has work.
  @impl GenServer
  def handle_info(:presence_poll, state) do
    {:noreply, run_presence_sweep(state)}
  end

  def handle_info(:irc_connected, state) do
    state = %{state | connected_at: DateTime.utc_now()}
    SessionLog.emit(:connected, state, [])
    maybe_notify_session_phase(state, :connected)
    {:noreply, state}
  end

  # #1130 — the sibling of `:irc_connected`: the Client could not reach the
  # upstream at all. Re-fire it as a phase so `Visitors.Login`'s connect wait
  # learns the REASON immediately, instead of inferring `:connect_timeout`
  # from the silence while the Client sits out its restart throttle (30s in
  # prod, ten times the login budget). Notify only: the Client still dies on
  # its own schedule and every existing exit path — the `{:client_exit, _}`
  # propagation, the lifecycle event, the `:transient` restart pacing — is
  # untouched by this.
  def handle_info({:irc_connect_failed, reason}, state) do
    maybe_notify_session_phase(state, {:connect_failed, reason})

    # #1675 — the same fact, for the two surfaces that outlive this
    # process. The notify above reaches ONE waiting login and only while
    # it waits; nothing carried the diagnosis to the operator, so a
    # network that could never register kept reading `connected`.
    #
    # This arm is the trigger and not `terminate/2` on purpose: every
    # abnormal teardown lands there, including the mid-session netsplit
    # that reconnects on the first retry, and marking THAT `:failing`
    # would churn the row on every blip. A failed connect ATTEMPT is the
    # honest evidence that the link is not coming up right now.
    described = Client.describe_connect_failure(reason)
    :ok = report_link_state(state, {:failing, described})

    {:noreply, persist_link_failure(state, described)}
  end

  # #550 — the Client captured the upstream peer at connect. Cache it
  # (address as a string) so the admin Sessions inventory can read the
  # destination this session landed on without round-tripping the socket.
  # Invalidated on client EXIT + the next connect attempt (do_start_client).
  def handle_info({:irc_peer, {:ok, {ip, port}}}, state) do
    {:noreply, %{state | peer_address: List.to_string(:inet.ntoa(ip)), peer_port: port}}
  end

  # A socket that never came up / just closed (bounded pre-connect window,
  # peer RST in flight): keep the peer nil — the honest "unknown" the
  # inventory renders as a degraded row, never a fabricated address.
  def handle_info({:irc_peer, {:error, _}}, state) do
    {:noreply, %{state | peer_address: nil, peer_port: nil}}
  end

  # S3.2 / #182 — a device became VISIBLE (foreground) when none was
  # before. Cancel any pending auto-away debounce timer and (if currently
  # :away_auto) unset auto-away. Explicit away is left untouched —
  # foregrounding a tab should not silently clear a `/away` the user
  # issued deliberately. Driven by WSPresence's `any_visible?` false→true
  # transition (a connected-but-backgrounded device does NOT trigger this
  # — iOS holds the socket while backgrounded, so a live socket is not
  # proof of foreground).
  def handle_info({:ws_visible, _}, state) do
    :ok = cancel_and_drain(state.auto_away_timer, :auto_away_debounce_fire)
    state1 = %{state | auto_away_timer: nil}

    state2 =
      if AwayState.state_of(state1.away_state) == :away_auto do
        unset_away_internal(state1, nil)
      else
        state1
      end

    {:noreply, state2}
  end

  # S3.2 / #182 — the last VISIBLE device for this user backgrounded or
  # closed (sockets may still be connected but hidden). Schedule the
  # `state.auto_away_debounce_ms` debounce before issuing auto-away.
  # If already `:away_explicit`, skip entirely — the user intentionally
  # went away.
  def handle_info({:ws_all_hidden, _}, %{away_state: %AwayState{state: :away_explicit}} = state) do
    {:noreply, state}
  end

  def handle_info({:ws_all_hidden, _}, state) do
    # Cancel any existing debounce timer + drain a possibly-already-fired
    # :auto_away_debounce_fire from the mailbox. Two hide transitions
    # within one debounce window used to leave the OLD timer's fire queued
    # ahead of the second handler, which then ran set_auto_away_internal a
    # full window early — and the second timer would later fire again,
    # producing a duplicate upstream AWAY + an away_started_at jump that
    # broke maybe_broadcast_mentions_bundle's window-boundary aggregation
    # (lifecycle review HIGH S3).
    :ok = cancel_and_drain(state.auto_away_timer, :auto_away_debounce_fire)

    {:noreply, arm_auto_away_debounce(%{state | auto_away_timer: nil})}
  end

  # S3.2 — Auto-away debounce fired. If still `:away_explicit`, skip (user
  # may have issued `/away` in the window between disconnect and fire).
  # Otherwise issue the upstream AWAY and transition to `:away_auto`.
  def handle_info(:auto_away_debounce_fire, %{away_state: %AwayState{state: :away_explicit}} = state) do
    {:noreply, %{state | auto_away_timer: nil}}
  end

  def handle_info(:auto_away_debounce_fire, state) do
    next_state = set_auto_away_internal(%{state | auto_away_timer: nil})
    {:noreply, next_state}
  end

  # #348 — the subject retuned the auto-away debounce, or switched it
  # off, from any of their devices. `Grappa.UserSettings` announces the
  # new preference on the settings bridge topic and every live session
  # of that subject hears it, on every network — the point being that a
  # knob turned now applies now, not at the session's next restart.
  def handle_info({:auto_away_debounce_changed, preference}, state) do
    {:noreply, apply_auto_away_debounce(state, resolve_auto_away_debounce(preference))}
  end

  # issue 2359 (ruling: LIVE) — the admin moved the SITE default. Re-resolve
  # the subject's window and adopt it only when it moved: a session holding
  # its own preference resolves to the value it already has, and applying
  # even an unchanged window would re-arm an in-flight timer (#348's retune
  # ruling) and restart that user's wait for nothing.
  def handle_info(:auto_away_site_default_changed, state) do
    case auto_away_debounce_for(state.subject) do
      same when same == state.auto_away_debounce_ms -> {:noreply, state}
      debounce -> {:noreply, apply_auto_away_debounce(state, debounce)}
    end
  end

  # issue 2150 — the subject rewrote the auto-away reason, from any of
  # their devices. Same bridge topic and same "applies now, not at the
  # next restart" contract as the debounce above.
  #
  # The re-emit is the half that is easy to leave out. If this session is
  # ALREADY `:away_auto`, the network is holding the OLD text and nothing
  # else will ever correct it — the next `AWAY` fires only on the next
  # present -> away transition, which for a parked-and-idle session may be
  # days. That is precisely the "saved but not applied" gap this issue
  # refuses for the QUIT/PART default, so it gets refused here too.
  #
  # `:away_explicit` and `:present` are NOT touched, and the two exclusions
  # are different arguments rather than one. Explicit away always wins
  # (`handle_info(:auto_away_debounce_fire, _)` already encodes that
  # precedence) so overwriting the user's own `/away` text with an
  # auto-away string would be a regression of #417. `:present` has no AWAY
  # on the wire at all, and sending one would mark a live subject away for
  # editing a text field.
  def handle_info({:auto_away_reason_changed, preference}, state) do
    {:noreply, apply_auto_away_reason(state, resolve_auto_away_reason(preference))}
  end

  # #1894 — the subject switched the auto-away nick rename on, off, or
  # onto a different suffix, from any of their devices. Same bridge topic
  # and same "applies now" contract as the two above.
  #
  # Unlike the reason, this does NOT re-issue anything for a session that
  # is already `:away_auto`, and the asymmetry is the point. Re-sending
  # `AWAY` with new text costs bystanders nothing; re-sending `NICK` costs
  # them a line in every channel they share with an idle person, which is
  # the traffic argument that made this feature opt-in to begin with. The
  # new suffix applies from the next idle cycle.
  #
  # The outstanding restore is deliberately left alone: it names the nick
  # we took the subject AWAY from, a fact the suffix cannot change, so a
  # subject who retunes mid-away still lands back on their own nick.
  def handle_info({:away_nick_suffix_changed, suffix}, state) do
    {:noreply, Map.put(state, :away_nick_suffix, suffix)}
  end

  # KVIrc-style CTCP USERINFO profile — a live edit via
  # `PATCH /networks/:id/profile` broadcasts on the same subject-scoped
  # `user_settings` bridge topic the auto-away debounce uses above. That
  # topic is per-SUBJECT (not per-network), so every live session of this
  # subject — on every network — receives it; the `network_id` guard here
  # is what keeps a profile edit on network A from touching network B's
  # session. No reconnect: `state.profile` just updates in place, and the
  # next inbound CTCP USERINFO reply reflects it.
  def handle_info({:credential_profile_changed, network_id, _}, %{network_id: other} = state)
      when network_id != other do
    {:noreply, state}
  end

  def handle_info({:credential_profile_changed, network_id, fields}, %{network_id: network_id} = state) do
    {:noreply, %{state | profile: fields}}
  end

  # issue 2656 — the keepnick switch, same bridge and same `network_id`
  # filter as the profile above. No reconnect: the switch drives a timer in
  # this process (`apply_keep_nick_toggle/2`).
  def handle_info({:credential_keep_nick_changed, network_id, _}, %{network_id: other} = state)
      when network_id != other do
    {:noreply, state}
  end

  def handle_info({:credential_keep_nick_changed, network_id, enabled}, %{network_id: network_id} = state)
      when is_boolean(enabled) do
    {:noreply, apply_keep_nick_toggle(state, enabled)}
  end

  # M3a — same shape as `:credential_profile_changed` above: a live edit
  # via `PUT`/`DELETE /networks/:id/avatar` broadcasts on the same
  # subject-scoped `user_settings` bridge topic, and `state.avatar_url`
  # updates in place for the next inbound CTCP AVATAR reply — no
  # reconnect (the avatar never rides the IRC handshake).
  def handle_info({:credential_avatar_changed, network_id, _}, %{network_id: other} = state)
      when network_id != other do
    {:noreply, state}
  end

  def handle_info({:credential_avatar_changed, network_id, avatar_url}, %{network_id: network_id} = state) do
    {:noreply, %{state | avatar_url: avatar_url}}
  end

  # Issue 2657 — same shape as `:credential_profile_changed` above: a live
  # edit via `Credentials.update_kick_rejoin/2` broadcasts on the
  # subject-scoped `user_settings` bridge, the `network_id` guard keeps
  # network A's setting off network B's session, and `state.kick_rejoin`
  # updates in place for the next kick — and for a rejoin whose delay is
  # still running, which re-reads it when it ends.
  def handle_info({:credential_kick_rejoin_changed, network_id, _}, %{network_id: other} = state)
      when network_id != other do
    {:noreply, state}
  end

  def handle_info({:credential_kick_rejoin_changed, network_id, config}, %{network_id: network_id} = state) do
    {:noreply, %{state | kick_rejoin: config}}
  end

  # Issue 2657 — a kick rejoin's delay is over. The JOIN goes through the
  # same `join_channels/3` as a `/join`, so it opens the window `:pending`,
  # broadcasts `window_pending`, and lands `:joined` or `:failed` through the
  # arms every JOIN uses. One JOIN per kick, never retried: a refused JOIN
  # is reported by `:join_failed` and cannot cause another kick.
  def handle_info({:kick_rejoin, channel, key, kicked_at_ms}, state) do
    if kick_rejoin_due?(state, channel, kicked_at_ms) do
      {_, state} = join_channels(state, [channel], key)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  # M3b — a peer avatar fetch (`Grappa.Avatars.fetch_and_cache/3`) landed
  # off this GenServer's mailbox, in a detached `Grappa.TaskSupervisor`
  # task. Fold the resulting slug into `peer_profile_cache` and push an
  # incremental wire event on the user topic — the fetch routinely
  # completes AFTER a `/whois` already closed its bundle (318 fires
  # immediately; the HTTP round-trip does not), so a currently-open
  # WHOIS card would otherwise never learn the avatar arrived without
  # the operator re-running `/whois`. cic patches the event into an
  # already-open card by nick match and ignores it otherwise — no
  # server-side "is a card open" tracking needed.
  def handle_info({:peer_avatar_ready, network_id, _, _}, %{network_id: other} = state)
      when network_id != other do
    {:noreply, state}
  end

  def handle_info({:peer_avatar_ready, network_id, nick_key, slug}, %{network_id: network_id} = state) do
    cache = Map.get(state, :peer_profile_cache, %{})
    existing = Map.get(cache, nick_key, %{})
    new_cache = Map.put(cache, nick_key, Map.put(existing, :avatar_slug, slug))

    :ok =
      Grappa.PubSub.broadcast_event(
        Topic.user(state.subject_label),
        SessionWire.whois_avatar_ready(state.network_slug, nick_key, peer_avatar_route(state, slug))
      )

    {:noreply, %{state | peer_profile_cache: new_cache}}
  end

  # Linked Client crashed abnormally. Record a backoff failure (so the
  # next respawn waits longer) then propagate the stop. The Backoff call
  # is synchronous (HIGH-15 cast→call flip): the dying Server's
  # handle_info returns `{:stop, ...}` only after Backoff has flushed
  # the bumped count to ETS. SessionSupervisor's restart waits on the
  # previous child fully exiting, so by the time the new `init/1`
  # reads `wait_ms/2` the bumped count is visible. Pre-flip the cast
  # raced the supervisor's restart and the new init read the OLD count.
  #
  # Reason guard excludes :normal / :shutdown — those are clean teardown
  # paths (operator-initiated park via T32 disconnect, supervisor-driven
  # shutdown, future Client.stop/1 for planned teardown). A clean exit
  # bumping the backoff counter would gate the next /connect for the
  # full backoff window — false-failure backoff (lifecycle review HIGH
  # S2). Clean exits fall through to the next clause for plain
  # propagation without Backoff bookkeeping.
  def handle_info({:EXIT, client_pid, reason}, %{client: client_pid} = state)
      when client_pid != nil and reason != :normal and reason != :shutdown do
    # Backoff bookkeeping runs in terminate/2's abnormal-reason clause
    # (H12, REV-D) so every crash class — not just linked-Client EXIT —
    # advances the failure counter. The `:client_exit` reason wrapper
    # is preserved for supervisor-log fidelity (distinguishes upstream
    # disconnect from a Session-internal crash).
    {:stop, {:client_exit, reason}, %{state | client: nil, peer_address: nil, peer_port: nil}}
  end

  # Clean linked-Client exit (operator stop / planned teardown / supervisor
  # shutdown) — propagate as `:normal` so the `:transient` supervisor does
  # NOT auto-restart this Session. Bucket H lifecycle/S3 fix: pre-fix this
  # wrapped `:normal/:shutdown` into `{:client_exit, _}` which the
  # supervisor classifies as ABNORMAL (anything other than
  # `:normal | :shutdown | {:shutdown, _}`), so the Session would have
  # been silently re-spawned by the supervisor — directly contradicting
  # CLAUDE.md "Restart strategy: :transient … don't restart on :normal
  # shutdown" and the "Bootstrap won't respawn unless asked via T32
  # unpark" intent of the comment itself. Today the clause is unreachable
  # in production (Client has no self-stop path; supervisor :shutdown of
  # the parent bypasses via terminate/2), but the structural bug needed
  # closing before a future caller introducing `Client.stop/1` trips
  # the silent restart.
  def handle_info({:EXIT, client_pid, reason}, %{client: client_pid} = state)
      when client_pid != nil and (reason == :normal or reason == :shutdown) do
    {:stop, :normal, %{state | client: nil}}
  end

  # OTP convention: a trap_exit GenServer that receives a clean
  # `:shutdown` / `:normal` signal stops with the same reason. Two
  # real callers reach this clause:
  #   * external `Process.exit(pid, :shutdown)` — e.g. the test-helper
  #     orphan sweep in `Grappa.Test.AdmissionStateHelpers` (and any
  #     future supervisor-style external teardown).
  #   * a future linked sibling process (Task / async probe) exiting
  #     cleanly — Client is the only `Process.link/1` site in `init/1`
  #     today, so the only production sender today is `Process.exit/2`
  #     from outside.
  #
  # REV-J M7 added a raise here to surface design violations where a
  # caller introduced `Process.link/1` outside of `init/1` and the
  # linked process exited cleanly. The intent — "Client is the only
  # linked process" — is right; the implementation conflated two
  # distinct OTP signal classes. `{:EXIT, sender, reason}` carries no
  # marker for `Process.exit/2` vs. an actual linked-process exit:
  # both arrive as the same mailbox tuple. The raise made every
  # external `Process.exit(pid, :shutdown)` a false-positive crash
  # (test-helper teardown → orphan crash → supervisor respawn race
  # → `reset_session_supervisor` 15s timeout — the failure mode that
  # tripped CI run 26371004010).
  #
  # The OTP-convention stop honours the external-signal case AND, for
  # the future linked-sibling case, propagates the linked process's
  # clean exit reason cleanly through the supervisor: `:shutdown` and
  # `:normal` are non-restart reasons for `:transient` children, so
  # the Session is NOT respawned spuriously. New `Process.link/1`
  # sites within this module MUST add an explicit
  # `{:EXIT, linked_pid, ...}` clause BEFORE this catch-all if they
  # need bespoke handling (the earlier client-bound clauses at the
  # top of this block are the template).
  def handle_info({:EXIT, _, reason}, state)
      when reason == :shutdown or reason == :normal do
    {:stop, reason, %{state | client: nil}}
  end

  def handle_info({:irc, %Message{command: :ping, params: [token | _]}}, state) do
    # send_pong/2 returns {:error, :invalid_line} on empty/unsafe token
    # (S9). The parser strips CRLF/NUL at the byte boundary so a normal
    # PING produces a safe token here; a malformed `PING :` (empty
    # trailing) is the only realistic miss and we drop it on the floor
    # rather than emit `PONG :\r\n` — pinging clients re-issue PINGs on
    # liveness loss, so a single dropped reply is not load-bearing.
    case Client.send_pong(state.client, token) do
      :ok ->
        :ok

      {:error, :invalid_line} ->
        Logger.warning("upstream PING token rejected by send_pong guard",
          reason: :invalid_line,
          raw: inspect(token)
        )

      # issue 2370 — a PONG the transport could not write (peer RST, socket
      # already gone) is the link dying, which the Client reports on its own
      # path; it is not a reason to take the session down from here.
      {:error, _} = err ->
        maybe_log_send_failure("pong", err)
    end

    {:noreply, state}
  end

  # 001 RPL_WELCOME: autojoin BEFORE delegating to EventRouter. Autojoin
  # reads `state.autojoin` and writes via `state.client` — both are
  # transport-side concerns the pure router doesn't carry. Nick
  # reconciliation (state.nick = welcomed_nick) lives in EventRouter.
  #
  # Task 8 — `maybe_fire_notify/1` is the single source of truth for
  # "we just got 001." When `notify_pid` + `notify_ref` were threaded
  # through `start_opts` (the synchronous `Visitors.Login` probe-connect
  # path, W5), send `{:session_ready, ref}` to the waiter and clear
  # the notify fields. One-shot — a future reconnect-001 will not
  # re-fire to a long-dead login probe.
  def handle_info(
        {:irc, %Message{command: {:numeric, 1}, params: [welcomed_nick | _]} = msg},
        state
      )
      when is_binary(welcomed_nick) do
    # issue 2728 — stamp FIRST: everything below writes to a registered link,
    # and reads `registered/1` while doing it. Stamped at the end, the perform
    # list, the away re-assert and the join plan all ran on a state that
    # still said "not registered". `Map.put`, never `%{state | registered_at:
    # ...}`: a live pre-2097 process hot-reloaded mid-session has no such key
    # and the map-update form would KeyError on its next 001 (the #216
    # contract).
    state =
      state
      |> Map.put(:registered_at, DateTime.utc_now())
      |> run_perform_and_identify(welcomed_nick)
      # GH #417 — re-assert any active away to the fresh (away-blind) upstream
      # connection before autojoin. No-op when :present.
      |> maybe_resend_away()
      |> maybe_autojoin_or_defer()
      |> maybe_fire_notify()
      # issue 2253 — the "nick reconciled" log line below used to be the
      # WHOLE response to a registration that landed on the wrong nick: it
      # recorded the drift and the session then wore `<nick>_` until the next
      # reconnect. Nine prod sessions did exactly that for hours. Arm the
      # bounded reclaim here, against `configured_nick/1` and NOT
      # `state.nick`: the log compares a display-honest "did the server rename
      # us", while the reclaim asks the different question "are we wearing the
      # nick we were configured with", which is still wrong after a rename the
      # session itself performed.
      #
      # issue 2656 — with keepnick on, the same arm starts the re-arming
      # chain instead, and every 001 resets keepnick's per-registration facts.
      |> maybe_arm_nick_reclaim(welcomed_nick)

    if welcomed_nick != state.nick do
      Logger.info("nick reconciled at registration",
        from: state.nick,
        to: welcomed_nick
      )
    end

    # #100 sustained-reconnect reset gate: 001 RPL_WELCOME proves upstream
    # accepted us, but a welcome-then-drop flap that reset the Backoff
    # ladder here would re-hammer at the 5s base delay every cycle. Instead
    # arm a `:connection_stable` timer; `Backoff.record_success/2` fires
    # only if the Session survives `connection_stable_ms` (a sub-threshold
    # drop crashes the Session, killing the timer with it, so the ladder
    # keeps climbing). Cancel + drain any prior timer for the defensive
    # re-welcome case (a second 001 without an intervening crash) so we
    # never leak a stale fire or double-count.
    :ok = cancel_and_drain(state.connection_stable_timer, :connection_stable)

    stable_timer =
      Process.send_after(self(), :connection_stable, state.connection_stable_ms)

    # #100 — clear the presentational "connecting…" badge: 001 means the
    # upstream accepted us and we're live. Distinct from the stable-gate
    # timer above (which paces the Backoff-ladder RESET, 60s) — the badge
    # flips the instant we're connected, not after the stability window.
    broadcast_connection_progress(state, :connected)

    # #1675 — the DURABLE half of the same fact, and the return edge of
    # the `:failing` transition below. The badge above is an ephemeral
    # overlay a page load cannot see; this walks the credential row back
    # to `:connected` with the failure cause cleared, so a client that
    # arrives after the recovery reads a row that is true. A no-op on a
    # row that is already `:connected`, which is the overwhelming
    # majority of 001s — the idempotency lives in
    # `Networks.mark_registered/1`, not here.
    report_link_state(state, :registered)

    # #229: query the operator's OWN umode set at registration. ircds don't
    # report umodes unsolicited (only mode CHANGES echo back), so without
    # this the /mode <nick> modal stays blank until a mid-session change.
    # The bare `MODE <own_nick>` query elicits 221 RPL_UMODEIS, which
    # EventRouter folds into `umodes` → broadcast → cic renders from connect.
    # Umodes are per-session (emitted ONCE at registration), so this rides
    # the numeric-1 arm — NOT the per-channel :joined arm the #216 channel-
    # mode query uses. Use `welcomed_nick` (the server-authoritative
    # registered nick), not the pre-reconciliation `state.nick`.
    # `maybe_log_send_failure/2` keeps a dead-socket send non-fatal — a
    # cosmetic umode query must never crash the session (mirror of the
    # #216 channel_modes_query handling).
    maybe_log_send_failure(
      "umode_query",
      Client.send_umode_query(state.client, welcomed_nick)
    )

    # #215 — registration complete (001 RPL_WELCOME). Emit with the
    # server-authoritative `welcomed_nick` so the session log records the
    # nick we actually registered as (may differ from the configured one).
    SessionLog.emit(:registered, %{state | nick: welcomed_nick}, [])

    next_state = %{state | connection_stable_timer: stable_timer}

    {:noreply, registered} = delegate(msg, next_state)

    # issue 2597 — from here the session HOLDS its nick upstream, so the
    # registry copy may say so. Read off the delegated state, whose nick is
    # the reconciled one.
    :ok =
      publish_live_nick(registered.subject, registered.network_id, registered.nick, registered.subject_label, true)

    {:noreply, registered}
  end

  # #100 — the connection survived `connection_stable_ms` past 001 without
  # crashing. NOW clear the Backoff ladder: this welcome was durable, prior
  # failure history is genuinely stale. A flap that dropped before this
  # fired never reached here (the Session crashed, the timer died with it),
  # so the ladder correctly kept climbing for unstable upstreams.
  def handle_info(:connection_stable, state) do
    Backoff.record_success(state.subject, state.network_id)
    {:noreply, %{state | connection_stable_timer: nil}}
  end

  # #347 / issue 2380 — the ceiling elapsed with no identity observed (a
  # wrong password, a network that signals identity neither by umode nor by
  # account-notify). Fire the deferred `:nickserv_identify` autojoin
  # best-effort: non-+R channels join fine; a +R channel may 477 (473/475 route
  # through the ChanServ-INVITE retry path). No-op if another signal already
  # fired the JOINs (latch nil).
  def handle_info(:autojoin_defer, state) do
    {:noreply, fire_deferred_autojoin(state, :ceiling)}
  end

  # Issue 2744 — the door held these JOINs for `held_join_ceiling_ms` and no
  # identity came. The boot set stays deferred.
  def handle_info({:held_join_ceiling, held}, state) do
    {:noreply, release_held_joins(state, held)}
  end

  # #247 — end-of-MOTD (376 RPL_ENDOFMOTD / 422 ERR_NOMOTD): arm the
  # /notify presence watch. This is the earliest reliable point PAST the
  # full 005 burst — the MONITOR-vs-WATCH pick needs the ISUPPORT
  # tokens, so the 001 autojoin slot is too early. Arm-then-delegate:
  # 376/422 are in NumericRouter's delegated set, so the generic numeric
  # clause below would route them straight to `delegate/2` anyway
  # (EventRouter's MOTD clause owns the persist-vs-modal branching);
  # this clause just front-runs it with the arm. The `presence_armed`
  # latch keeps an explicit mid-session /motd (which re-fires 376) from
  # re-sending the arm burst.
  def handle_info({:irc, %Message{command: {:numeric, numeric}} = msg}, state)
      when numeric in [376, 422] do
    delegate(msg, arm_presence(state))
  end

  # Cleared at the ceiling after the last NSInterceptor capture if no identity
  # confirmation arrived (the release is `:session_identity_changed,
  # :acquired`, which commits the secret and cancels this timer). Wrong
  # passwords never reach the visitor DB by virtue of this clear.
  #
  # issue 2388 — the discard says so: the old silent `debug` line is why a
  # 29s `+r` took a prod log read to find (same lesson as #2380's deferred
  # autojoin). The password NEVER appears here or anywhere else in the log.
  #
  # No `elapsed_ms`: the timer has fired, so the only value available is the
  # ceiling itself — a CONSTANT, not a measurement, and #1960's rule
  # (config/config.exs) is that a bare `elapsed_ms` must carry `:attribution`.
  #
  # The release is the `:acquired` TRANSITION, so a session that is ALREADY
  # identified gets none when it sends another IDENTIFY: its slot waits the
  # ceiling out too. "No identity" would be false there, so the line reads
  # the verdict at the discard and says which of the two it observed.
  def handle_info(:pending_auth_timeout, state) do
    Logger.warning("pending IDENTIFY discarded: " <> pending_auth_discard_reason(state),
      subject_kind: elem(state.subject, 0)
    )

    {:noreply, %{state | pending_auth: nil, pending_auth_timer: nil}}
  end

  # #581 — a 433/437 while a recover-identity is IN FLIGHT is the FSM's
  # `{:nick_error, code}` signal (the credential nick is in use / held).
  # MUST precede the ghost-recovery 433 clause below: a visitor with a
  # cached password also has `pending_password` set, which would
  # otherwise divert this 433 into GHOST recovery — an armed recover owns
  # the numeric. The frame is CONSUMED here (not re-routed to a $server
  # notice), keeping the managed sequence quiet, exactly like the ghost
  # path consumes its 433.
  def handle_info(
        {:irc, %Message{command: {:numeric, code}}},
        %{recover_identity: %RecoverIdentity{}} = state
      )
      when code in [433, 437] do
    {:noreply, advance_recover(state, {:nick_error, code})}
  end

  # Task 18 — visitor 433 with cached NickServ password starts ghost
  # recovery. AuthFSM's `:nickserv_identify`-specific 432/433 :cont
  # clause keeps the connection alive long enough for this handler to
  # drive the underscore-NICK + GHOST + WHOIS + NICK-back flow. The
  # `pending_password` discriminator is stricter than the subject —
  # mode-1 sessions and anon visitors both have nil here so they fall
  # through to the catch-all and AuthFSM's :nick_rejected stop (mode-1)
  # OR a benign no-op delegate (anon visitor — AuthFSM stops Client and
  # the supervisor restarts).
  def handle_info(
        {:irc, %Message{command: {:numeric, 433}} = msg},
        %{pending_password: pwd, ghost_recovery: nil} = state
      )
      when is_binary(pwd) do
    # #618 — a hard match, not a `case`. `:idle` + 433 + a binary password has
    # exactly one edge (underscore NICK + GHOST → `:awaiting_ghost_notice`);
    # the `:stop` arm that used to sit here served the passwordless clause,
    # which was reachable only from the FSM's own test file and is gone. If a
    # future terminal lands on this transition, crashing loudly beats silently
    # arming no timer and stranding the FSM.
    {:cont, next, lines} = GhostRecovery.step(GhostRecovery.init(state.nick, pwd), msg)

    state = emit_reply_lines(state, lines, :ghost_recovery)
    timer = Process.send_after(self(), :ghost_timeout, @ghost_recovery_timeout_ms)
    {:noreply, %{state | ghost_recovery: next, ghost_timer: timer}}
  end

  # issue 2656 — a NICK-family refusal while one of keepnick's OWN tries is in
  # flight. After the two clauses above on purpose: an armed RecoverIdentity
  # owns 433/437 outright (#581). Nothing of ours is in flight while one is
  # armed: arming it lowers the flag (`handle_call(:recover_identity, …)`), so
  # the answer to a try sent just before reaches the FSM, and the tick sends
  # no new one. With no try in flight this clause does not match and the
  # numeric routes as it always did — the operator's own `/nick` refusal
  # included. See `keep_nick_refusal/2`.
  def handle_info(
        {:irc, %Message{command: {:numeric, code}} = msg},
        %{keep_nick_in_flight?: true} = state
      )
      when code in @keep_nick_refusals do
    handle_keep_nick_refusal(msg, state)
  end

  # NickServ NOTICE while ghost recovery is armed — feed into the FSM.
  # GhostRecovery's own clauses guard against non-NickServ sources and
  # off-phase notices, so any benign NOTICE that doesn't belong to the
  # ghost flow is a no-op there.
  def handle_info(
        {:irc, %Message{command: :notice} = msg},
        %{ghost_recovery: %GhostRecovery{}} = state
      ) do
    advance_ghost(state, msg)
  end

  # 401 / 311 while ghost recovery is armed — feed into the FSM.
  def handle_info(
        {:irc, %Message{command: {:numeric, code}} = msg},
        %{ghost_recovery: %GhostRecovery{}} = state
      )
      when code in [401, 311] do
    advance_ghost(state, msg)
  end

  # The SECOND failure terminal — `GhostRecovery.step(gr, :timeout)` is
  # `:failed` by definition, so the parked advisory is released here too.
  def handle_info(:ghost_timeout, %{ghost_recovery: %GhostRecovery{} = gr} = state) do
    {_, _, lines} = GhostRecovery.step(gr, :timeout)
    state = state |> emit_reply_lines(lines, :ghost_recovery) |> release_nick_fallback()
    {:noreply, clear_ghost(state)}
  end

  def handle_info(:ghost_timeout, state), do: {:noreply, state}

  # issue 2253 — the return leg the ghost machinery never had. Armed at 001 by
  # `maybe_arm_nick_reclaim/2`; a single tick, no armed-guard clause and no
  # sibling `nil` clause, because the decision lives entirely in the LIVE nick
  # the handler reads rather than in a field this could be out of step with.
  #
  # issue 2656 — the one-shot is superseded while keepnick is on. It can only
  # be pending then if the switch was turned on AFTER the 001 that armed it,
  # and the toggle armed keepnick's own chain: firing both would ask twice,
  # and the one-shot's refusal would not be attributed to keepnick.
  def handle_info(:nick_reclaim, state) do
    if keep_nick?(state),
      do: {:noreply, state},
      else: {:noreply, reclaim_configured_nick(state)}
  end

  # issue 2656 — keepnick's re-arming tick. The ref is cleared first because
  # it has fired; `keep_nick_tick/1` decides whether to arm the next one.
  def handle_info(:keep_nick_tick, state) do
    {:noreply, state |> Map.put(:keep_nick_timer, nil) |> keep_nick_tick()}
  end

  # issue 2089 — one of these is armed per held DCC offer and nothing
  # cancels it, so a message naming an offer that has already been
  # accepted or refused is EXPECTED and is a no-op inside
  # `expire_dcc_offer/2`. There is no armed-guard clause here for that
  # reason: the guard would be on the map this function is about to look
  # in anyway.
  def handle_info({:dcc_offer_expired, offer_id}, state) do
    {:noreply, expire_dcc_offer(state, offer_id)}
  end

  # issue 2430 — a FLUD slot or room in the fake-lag bank may have opened
  # for the next outbound E2E line. A tick that
  # outlived a `Process.cancel_timer/1` (already in the mailbox) releases
  # nothing that is not due, and the stored timer is left for
  # `arm_e2e_pacer/2` to cancel, so a stale tick never orphans the live one.
  def handle_info(:e2e_pacer_tick, state) do
    {releases, lost, pacer, wait} =
      E2ePacer.release(state.e2e_pacer, System.monotonic_time(:millisecond), e2e_bank_ms(state))

    {:noreply, commit_paced(state, releases, lost, pacer, wait)}
  end

  # issue 2430 — the offline queue's sweep (`sweep_e2e_inbox/1`), and since
  # issue 2486 the lapsed incoming requests' (`sweep_e2e_requests/1`): first
  # at init, then hourly. A tick sent from outside (the dev/test expiry
  # door) re-arms the timer like the timer's own.
  def handle_info(:e2e_inbox_sweep, state) do
    _ = if state.e2e_inbox_timer, do: Process.cancel_timer(state.e2e_inbox_timer)
    timer = Process.send_after(self(), :e2e_inbox_sweep, @e2e_inbox_sweep_ms)

    {:noreply, %{state | e2e_inbox_timer: timer} |> sweep_e2e_inbox() |> sweep_e2e_requests()}
  end

  # issue 2430 — frees the memory of E2E messages that will never complete.
  # Issue 2577: and tells the client each of them will not arrive.
  def handle_info(:e2e_reassembly_sweep, state) do
    {buffer, expired} = E2eReassembly.expire(state.e2e_reassembly, System.monotonic_time(:millisecond))
    :ok = Enum.each(expired, &lose_e2e_incoming(state, &1, &1.to))
    {:noreply, arm_e2e_reassembly_sweep(%{state | e2e_reassembly: buffer, e2e_reassembly_timer: nil})}
  end

  # issue 2089 — the detached transfer task reporting back. The ONLY thing
  # it is contracted to do, and the reason the session and not the task
  # writes the row: the report is scrollback, and scrollback goes through
  # `apply_effects/2`, which is session state.
  def handle_info({:dcc_transfer_done, slug, from, filename, {:ok, bytes}}, state) do
    {:noreply, store_dcc_delivery(state, slug, from, filename, bytes)}
  end

  # issue 2127 — filed in the query with the peer, like the delivered row
  # and for the same reason: the operator accepted THIS transfer, so how
  # it ended is a conversation with that nick rather than home-window
  # noise. `persist_dcc_report/3` opens the window if it is not already.
  def handle_info({:dcc_transfer_done, _, from, filename, {:error, failure}}, state) do
    {:noreply, persist_dcc_report(state, from, Report.render({:failed, filename, failure}, from))}
  end

  # #581 — recover overall deadline: fail the sequence (never hang the
  # modal). Armed-guard clause; a late/duplicate tick after the FSM
  # already cleared its fields is the benign no-op catch-all below.
  def handle_info(:recover_timeout, %{recover_identity: %RecoverIdentity{}} = state) do
    {:noreply, advance_recover(state, :timeout)}
  end

  def handle_info(:recover_timeout, state), do: {:noreply, state}

  # #581 — the post-verb settle tick fires the ONE final NICK. Same
  # armed-guard + benign-late-tick pair as the overall deadline.
  def handle_info(:recover_settle, %{recover_identity: %RecoverIdentity{}} = state) do
    {:noreply, advance_recover(state, :settle)}
  end

  def handle_info(:recover_settle, state), do: {:noreply, state}

  # Channel directory (#84) refresh watchdog (merged C4). Armed by
  # `handle_call(:refresh_directory, ...)`; fires if 323 RPL_LISTEND never
  # arrives within the ingest's `timeout_ms`. Two clauses:
  #
  #   * `run: nil` — the refresh already finalised (323
  #     cleared the tracker in C3) and `cancel_and_drain/2` either didn't
  #     run or this is a stale duplicate. No-op; never crash on a benign
  #     late timer. Mirrors the `:ghost_timeout` fallback above.
  #   * in-flight — the refresh genuinely stalled. Clear the tracker and
  #     broadcast a `directory_failed` ping so cic drops its loading
  #     affordance. The prior DB snapshot (if any) stays intact — only the
  #     in-flight state is wiped. That sentence was written here before it
  #     was true: until issue 2046 the arm nuked the partition, so a stalled
  #     refresh left the user with NO directory. Deferring the write is what
  #     made the comment honest. `network` is on the Logger allowlist and
  #     already threaded by `Log.set_session_context/2`.
  def handle_info(:directory_refresh_timeout, %{directory: %DirectoryIngest{run: nil}} = state),
    do: {:noreply, state}

  def handle_info(:directory_refresh_timeout, %{directory: %DirectoryIngest{} = ingest} = state) do
    Logger.warning("directory refresh timed out before RPL_LISTEND", network: state.network_slug)
    broadcast_window_state(state, SessionWire.directory_failed(state.network_slug, "timeout"))
    # `abort/1`, not `finish/1`: the buffered rows are DROPPED and no
    # finalisation runs. Preserved deliberately — see `DirectoryIngest`.
    {:noreply, %{state | directory: DirectoryIngest.abort(ingest)}}
  end

  # 465 ERR_YOUREBANNEDCREEP — k-line / g-line. Hard, terminal,
  # non-recoverable: the upstream network operator has explicitly banned
  # this host/mask. No amount of reconnect will help — the ban must be
  # lifted by a network admin. Transition credential to :failed so
  # Bootstrap skips this session on the next deploy and cicchetto can
  # surface a visible reason badge.
  #
  # The trailing param (upstream's human-readable ban reason) is captured
  # verbatim so operators can diagnose which rule matched (e.g. "You are
  # k-lined" vs a DNSBL reason). The "k-line: " prefix is added for
  # disambiguation in the DB reason column.
  def handle_info(
        {:irc, %Message{command: {:numeric, 465}, params: params}},
        state
      ) do
    trailing = List.last(params) || "k-line"
    reason = "k-line: #{trailing}"

    Logger.error(
      "k-line received — session marked :failed (network_id=#{state.network_id})",
      reason: reason
    )

    handle_terminal_failure(reason, state)
  end

  # 904 ERR_SASLFAIL — SASL authentication numeric. The trailing text
  # discriminates permanent failures (wrong credentials → mark :failed)
  # from transient ones (timeout / abort / network hiccup → continue
  # backoff). Decision C (locked): transient 904 stays in continuous
  # reconnect; only permanent failures escalate to :failed.
  #
  # Classifier: see `sasl_terminal?/1` for the exact matching rules.
  def handle_info(
        {:irc, %Message{command: {:numeric, 904}, params: params}},
        state
      ) do
    trailing = List.last(params) || ""

    if sasl_terminal?(trailing) do
      reason = "sasl: #{trailing}"

      Logger.error(
        "permanent SASL failure — session marked :failed " <>
          "(network_id=#{state.network_id} trailing=#{inspect(trailing)})"
      )

      handle_terminal_failure(reason, state)
    else
      Logger.warning(
        "transient SASL failure — staying in backoff " <>
          "(network_id=#{state.network_id} trailing=#{inspect(trailing)})"
      )

      {:noreply, state}
    end
  end

  # Operator KILL / services AKILL — terminal, non-recoverable (GH #554).
  # The upstream delivers a KILL to the victim with the victim's own nick
  # as the target (`:killer KILL <victim> :<comment>`, hybrid/ratbox
  # m_kill), then FINs the socket. Without this clause the KILL falls to
  # the generic delegate (persists a $server_event) and the follow-on
  # tcp_closed hands the drop to Backoff, which reconnects straight into
  # the just-applied ban — the exact shape 465 already treats as terminal.
  #
  # We match on TARGET only (sender-agnostic): an AKILL arrives from a
  # server or service prefix, not an oper nick, so keying on
  # `target == own_nick` is the general rule. The self-match folds via
  # `fold_key/2` (network-aware canonical_target, #537/#121) so a cased
  # target still matches; never a bare `==` / downcase.
  #
  # `handle_terminal_failure/2` marks the credential :failed (Bootstrap
  # then skips it next deploy) with a DISTINCT "killed: " reason (≠
  # "k-line: " / "sasl: ") so cic can render "killed by an operator", and
  # returns {:stop, :normal} — terminate/2 excludes :normal from Backoff,
  # so no respawn. A KILL on ANY other nick is ordinary traffic and
  # delegates unchanged (still persists its $server_event, socket stays).
  #
  # Ordering: IRC.Client (packet: :line, active: :once) forwards each
  # parsed line to us BEFORE re-arming the socket (client.ex:1483→:1500),
  # so {:irc, kill} is enqueued strictly before the tcp_closed-driven
  # {:EXIT}; FIFO guarantees we stop here before the Backoff clause runs.
  def handle_info(
        {:irc, %Message{command: :kill, params: [target | rest]} = msg},
        state
      )
      when is_binary(target) do
    if fold_key(state, target) == fold_key(state, state.nick) do
      comment = List.last(rest) || "killed"
      reason = "killed: #{comment}"

      Logger.error(
        "operator KILL received — session marked :failed (network_id=#{state.network_id})",
        reason: reason
      )

      handle_terminal_failure(reason, state)
    else
      delegate(msg, state)
    end
  end

  # The caps whose ACK changes how this process behaves, and therefore the
  # ones worth remembering. Recording the ACKed subset of THIS set — rather
  # than one `if` per cap — is deliberate: the pre-#388 shape kept only
  # `labeled-response` and silently dropped every other ACK on the floor,
  # so `account-notify` was negotiated, granted, and then forgotten.
  #
  #   * `labeled-response` (S4.2) — gates whether we tag outbound commands.
  #   * `account-notify` (#388) — gates whether the services ACCOUNT counts
  #     as proof of identity. See `Grappa.Session.IdentityState`.
  @tracked_caps MapSet.new(["labeled-response", "account-notify"])

  # S4.2 / #388 — CAP ACK: record which of the caps we act on were granted.
  # IRC.Client dispatches ALL parsed messages to Session.Server (including
  # CAP messages that AuthFSM also processes). Not phase-guarded — a stray
  # post-registration CAP ACK from a CAP NEW or similar extension is benign,
  # because a cap can only be ADDED here and adding one we already hold is a
  # no-op. Caps outside `@tracked_caps` are ignored rather than stored: this
  # set is "what changes our behaviour", not an inventory of the session.
  def handle_info(
        {:irc, %Message{command: :cap, params: [_, "ACK", caps_blob | _]}},
        state
      )
      when is_binary(caps_blob) do
    caps_active =
      caps_blob
      |> AuthFSM.parse_cap_list()
      |> MapSet.new()
      |> MapSet.intersection(@tracked_caps)
      |> MapSet.union(state.caps_active)

    {:noreply, %{state | caps_active: caps_active}}
  end

  # 2097 — CAP DEL: the upstream retiring a capability mid-session. Seen in
  # the field on Solanum/Libera, an oper module being reloaded:
  #
  #   :osmium.libera.chat CAP * DEL ?oper_realhost solanum.chat/realhost
  #
  # Note the target: `*`, not our nick. Like the ACK clause above this one
  # matches the target as `_`, so BOTH advertised forms are claimed by
  # construction rather than by a second handler — a clause keyed on the
  # session nick would have missed the very line that filed this.
  #
  # `MapSet.difference` needs no intersection with `@tracked_caps`: removing
  # a name we never tracked is already a no-op, and a cap we never negotiated
  # being DELed must change nothing AND say nothing.
  #
  # Retiring the name IS the whole teardown, for both tracked caps, because
  # both readers derive at call time:
  #   * `labeled-response` — `prepare_label/2` stops minting labels the ircd
  #     no longer honours. `labels_pending` is deliberately NOT cleared: the
  #     commands already on the wire were labelled while the cap was live and
  #     the ircd still answers THOSE labelled, so dropping the map would
  #     misroute precisely the replies we can still correlate. It cannot grow
  #     after this point (its only writer is gated on the cap), so the
  #     residue is bounded by what was in flight — at the cost, stated
  #     plainly, that the S10 lazy TTL sweep only runs on the next prime,
  #     which never comes once the cap is gone.
  #   * `account-notify` — `IdentityState.account_identified?/1` counts an
  #     account only "where the ircd promised to retract it", and this line
  #     IS that promise being withdrawn, so the identity verdict falls back
  #     to the umode axis on the very next read. `state.account` stays: it is
  #     an observed fact, not a claim of identity.
  #
  # Claiming the line also stops it reaching the persisting catch-all in
  # `EventRouter` via `delegate/2`, which is how it was rendering verbatim in
  # the cic status window. Malformed shape note: like the ACK clause, this
  # one requires the cap list; a `CAP * DEL` naming nothing is not a thing an
  # ircd sends and is left to the same fate as a malformed ACK.
  def handle_info(
        {:irc, %Message{command: :cap, params: [_, "DEL", caps_blob | _]}},
        state
      )
      when is_binary(caps_blob) do
    retired = MapSet.new(AuthFSM.parse_cap_list(caps_blob))

    {:noreply, %{state | caps_active: MapSet.difference(state.caps_active, retired)}}
  end

  # 2097 — CAP NEW: the other half of the cycle observed in the field (the
  # same cap came back ten minutes after the DEL).
  #
  # It adds NOTHING to `caps_active`, and that is the correct handling rather
  # than an omission: per IRCv3 cap-notify, NEW advertises that a capability
  # has become AVAILABLE — enabling it still takes a `CAP REQ` and its ACK.
  # Unioning the NEW blob into the set "for symmetry" would declare active a
  # cap the server never granted us, which is this issue's bug wearing the
  # other face. The cap re-enters the set only through the ACK clause above.
  #
  # What we DO is ask again (vjt's ruling, issue 2097): without a re-REQ a
  # cycled cap stays retired for the rest of the session, so the DEL/NEW
  # round trip would land honest-but-degraded instead of whole.
  #
  # The request is intersected with `@tracked_caps` and NOT with AuthFSM's
  # `@opportunistic_caps`. #2097 recorded that the two held the same two
  # names and were kept apart anyway, "two readings that may legitimately
  # diverge"; issue 2140 is that divergence arriving — `multi-prefix` is
  # opportunistic (we ask for it) and NOT tracked (no branch here reads its
  # ACK). The intersection is the semantically load-bearing choice:
  # `@tracked_caps` is exactly "caps whose ACK this process records", so it
  # makes it impossible to request something whose grant we would then drop
  # on the floor. Caps already active are subtracted — a re-advertisement of
  # something we hold is not news.
  #
  # Consequence of the divergence, named rather than discovered: a DEL/NEW
  # cycle of `multi-prefix` is NOT re-requested, so the seed goes back to
  # reporting the top sigil only. That is issue 2140's accepted residual, not
  # a wrong roster — `EventRouter`'s fold reads a run of any length and a
  # seed never denies a grade below the lowest one it names.
  #
  # 🔴 GATED ON `registered/1`, and the gate is load-bearing, not hygiene.
  # `AuthFSM` matches a CAP ACK in all three `:awaiting_cap_ack*` phases and
  # reads it as the answer to ITS request: an ACK elicited by us mid-
  # negotiation carries no "sasl", so the FSM would call `cap_unavailable/1`
  # — which CRASHES the session on `auth_method: :sasl` and silently loses
  # SASL on `:auto`. A server that sends CAP NEW during negotiation is
  # unusual and entirely permitted, so the unguarded version trades a rare
  # upstream behaviour for a failed login. Before 001 we consume the line and
  # ask nothing.
  def handle_info(
        {:irc, %Message{command: :cap, params: [_, "NEW", caps_blob | _]}},
        state
      )
      when is_binary(caps_blob) do
    wanted =
      caps_blob
      |> AuthFSM.parse_cap_list()
      |> MapSet.new()
      |> MapSet.intersection(@tracked_caps)
      |> MapSet.difference(state.caps_active)

    maybe_re_req_caps(state, Enum.sort(wanted))

    {:noreply, state}
  end

  # A NEW naming no caps advertises nothing; claim the line and stop.
  def handle_info({:irc, %Message{command: :cap, params: [_, "NEW" | _]}}, state) do
    {:noreply, state}
  end

  # S5.1 / #216 — 005 RPL_ISUPPORT: fold the advertised tokens into the
  # per-network `isupport` capability table. Params are space-separated
  # ISUPPORT tokens (e.g. ["grappa-test", "MODES=4", "LINELEN=512",
  # "CHANTYPES=#", "are supported ..."]).
  #
  # #1390 — there is now ONE parse. `MODES=` and `LINELEN=` used to be
  # scanned here into two loose integer state fields by a pair of
  # `reduce_while` scanners that `:halt`ed on the first parseable hit,
  # while `ISupport.merge_isupport/2` folded every other token
  # last-wins — two merge rules over one line, held apart by nothing but
  # a comment (and the same two tokens were ALSO being archived verbatim
  # in `ISupport.raw/1`, so they were parsed twice). They are typed
  # fields of the table now, and the three behaviour differences that
  # unification forced are recorded in DESIGN_NOTES 2026-08-17.
  #
  # When the table changes, broadcast the typed `isupport_changed`
  # payload on `Topic.user/1` so the cic `/mode` modal can drive its
  # available toggles from the network's real capability set (and the
  # EventRouter MODE walkers read the same table off state). A 005
  # arrives in several lines during registration; broadcasting only on an
  # actual change keeps the fan-out minimal.
  def handle_info(
        {:irc, %Message{command: {:numeric, 5}} = msg},
        state
      ) do
    # `Map.get` default (not `state.isupport`) + `Map.put` write (not a
    # `%{state | isupport: ...}` update, which KeyErrors when the key is
    # absent) so a live proc whose state predates the :isupport field —
    # a plain hot reload does NOT rewrite process state — folds the new
    # capabilities in and self-heals instead of crashing. See #216
    # hot-reload safety test.
    prev_isupport = Map.get(state, :isupport, ISupport.default())
    isupport = ISupport.merge_isupport(msg.params, prev_isupport)

    # #1108 — a 005 line that advertises ONLY LINELEN (no CHANMODES/PREFIX)
    # must still reach the client, or every connected cic sizes its "this
    # will split" warning against the previous frame all session. That case
    # needed its own disjunct while LINELEN lived outside the table; it does
    # not now, and not merely because the field moved: `archive_token/2`
    # writes EVERY advertised token into `ISupport.raw/1`, so any 005 that
    # changes a LINELEN or a MODES has already moved the table it is
    # compared against.
    if isupport != prev_isupport do
      broadcast_window_state(
        state,
        SessionWire.isupport_changed(state.network_id, isupport, ISupport.linelen(isupport))
      )
    end

    {:noreply, Map.put(state, :isupport, isupport)}
  end

  # Channel directory (#84) C3 — capture the streamed LIST reply while a
  # refresh is in-flight. 321 RPL_LISTSTART (header, ignored), 322 RPL_LIST
  # (one channel row → batched ingest + throttled progress ping), 323
  # RPL_LISTEND (finalise the snapshot, cancel the watchdog, emit
  # `directory_complete`). The `%DirectoryIngest{run: %Run{}}` head is
  # load-bearing: it matches ONLY when a refresh is in flight. A `nil` run
  # fails the struct pattern, so the numerics fall
  # through to the generic handler below — same shape-match discrimination
  # the C4 watchdog uses (`run: nil` vs catch-all),
  # sidestepping a `not is_nil/1` guard. While in-flight the dedicated
  # handler CONSUMES them — they are NOT persisted (the snapshot is the
  # durable record, the pings are the live signal).
  #
  # #910 — this note used to finish that sentence with "and route to
  # `$server` scrollback as before (manual /LIST)", the same false claim
  # `NumericRouter`'s moduledoc made about the same three numbers. They did
  # NOT all reach `$server`: 322 param-scanned to the LISTED channel and
  # persisted a row into channels the user had never joined. This clause is
  # precisely what made that reachable — the `:directory_refresh_timeout`
  # watchdog below NILS the tracker, so every LATE frame of a stalled
  # refresh falls out of here and into the scan. 321/322/323 are now in
  # `NumericRouter`'s deny list, which is what makes the `$server` claim
  # true; do not re-derive it from this clause's fall-through.
  def handle_info(
        {:irc, %Message{command: {:numeric, code}} = msg},
        %{directory: %DirectoryIngest{run: %DirectoryIngest.Run{}}} = state
      )
      when code in [321, 322, 323] do
    {:noreply, handle_directory_numeric(code, msg, state)}
  end

  # CP13 server-window cluster: numeric routing produces a persisted
  # `:notice` row carrying the human-readable trailing text + meta
  # `%{numeric: code, severity: :ok | :error}`. Pre-CP13 this path
  # broadcast a `numeric_routed` event over the user topic + an
  # ephemeral cicchetto-side store; the new shape uses the same
  # `:persist` effect every other scrollback writer uses, so numerics
  # appear inline in the routed window's scrollback (queryable via
  # REST, replayable on reconnect, indexed by (network, channel,
  # server_time) like everything else).
  #
  # Routing decisions from NumericRouter map to the `channel` field
  # of the persisted row:
  #   `{:server, nil}` → `"$server"` (synthetic window)
  #   `{:channel, c}`  → `c`
  #   `{:query, n}`    → `n` (query window for nick `n`)
  #   `:delegated`     → bypass; existing handlers own the numeric.
  #
  # The `labels_pending` entry for the matched label (if any) is
  # consumed here (removed from state) so the map stays bounded.
  # `last_command_window` is NOT updated here — it's a command-send-
  # time snapshot, not a numeric-arrival-time one.
  def handle_info({:irc, %Message{command: {:numeric, _}} = msg}, state), do: route_numeric(msg, state)

  def handle_info({:irc, %Message{} = msg}, state), do: delegate(msg, state)

  # #1338 M-S2 — the EXIT class stays FATAL, ahead of the catch-all below.
  # `init/1` traps exits, so a linked process dying abnormally arrives as a
  # mailbox message; the clean `:normal` / `:shutdown` reasons have their own
  # clause above. Answering a dead dependency with a log line is exactly the
  # "safety net that silently absorbs the next class of bug" CLAUDE.md names,
  # so an abnormal reason is propagated: `terminate/2` records the Backoff
  # failure and the `:transient` supervisor rebuilds the session with fresh
  # state, which is what happened pre-#1338 via the FunctionClauseError.
  def handle_info({:EXIT, _, reason}, state), do: {:stop, reason, state}

  # #1338 M-S2 — unknown-is-never-fatal, verbatim from `IRC.Client`. This
  # process subscribes to `Topic.ws_presence/1` and `Topic.user_settings/1`,
  # and a publisher can add an event type on either at any time with no
  # compile error. This used to cite the #447 additive-only contract as the
  # licence, which was a mis-citation in both directions: those are INTERNAL
  # PubSub topics (`grappa:ws_presence:…`, `grappa:user_settings:…`), not the
  # client-facing wire cic joins (`grappa:user:…`), so neither #447 nor the
  # #1393d bump obligation that replaced its no-bump half on 2026-08-21
  # reaches them. No version numbers this axis at all — which is precisely
  # why the catch-all has to carry it. Without this clause
  # the first such addition takes down EVERY session of that subject with a
  # FunctionClauseError — dropping a live IRC connection over a change made
  # in an unrelated context. Loud, logged, and narrower than it looks: the
  # EXIT class is handled above.
  def handle_info(msg, state) do
    Logger.warning("unexpected mailbox message", unexpected: inspect(msg))
    {:noreply, state}
  end

  # Terminal failure handling — k-line or permanent SASL (Decision C,
  # locked). Fires the `credential_failer` callback (if present) in a
  # detached, SUPERVISED Task so the DB transition + PubSub broadcast happen
  # AFTER this GenServer has exited. Calling mark_failed synchronously would
  # deadlock: mark_failed calls Session.stop_session → DynamicSupervisor
  # .terminate_child → the server can't exit while blocked in the call.
  # The Task's async execution is safe: by the time it calls
  # mark_failed_by_ids → stop_session → whereis, the process is already
  # gone (whereis returns nil → stop_session is a no-op → DB transition
  # and broadcast proceed normally).
  #
  # S37: routed through `Grappa.TaskSupervisor` rather than a bare
  # `Task.start/1`. The detach is still required (see the deadlock reason
  # above — we can't link, or the task dies with our :normal exit before
  # the DB write lands), but the task must not be UNSUPERVISED: if the
  # failer raises, the `:failed` transition silently never happens and
  # Bootstrap re-spawns the k-lined session next deploy. Under the
  # supervisor the crash surfaces as a SASL report instead of vanishing.
  #
  # CP24 bucket E lifecycle/S1: visitor sessions ALSO carry a
  # `credential_failer` now — `Visitors.SessionPlan` injects a closure
  # that calls `Visitors.mark_failed/2` to expire the visitor row
  # immediately. Pre-bucket-E visitors had no failer and Bootstrap
  # would respawn k-lined visitors forever with no operator signal.
  # The is_function/1 guard already accepted both shapes; only the
  # injection site was missing for visitors.
  #
  # `{:stop, :normal, state}` causes the `:transient` restart strategy
  # to NOT respawn: `:transient` only restarts on ABNORMAL exits.
  @spec handle_terminal_failure(String.t(), t()) :: {:stop, :normal, t()}
  defp handle_terminal_failure(reason, state) when is_binary(reason) do
    _ =
      if is_function(state.deps.credential_failer, 1) do
        failer = state.deps.credential_failer
        Task.Supervisor.start_child(Grappa.TaskSupervisor, fn -> failer.(reason) end)
      end

    {:stop, :normal, state}
  end

  # SASL terminal-failure classifier (Decision C, locked).
  #
  # Permanent (credentials misconfigured — operator must fix):
  #   "SASL authentication failed" — upstream rejected our credentials
  #     definitively. The exact wording varies slightly across IRCds but
  #     always contains "authentication failed".
  #   "Invalid username/password" — some IRCds use this phrasing for
  #     PLAIN auth failures.
  #   "Password incorrect" — alternate wording for credential rejection.
  #
  # Transient (network hiccup — bouncer should keep trying):
  #   "SASL authentication aborted" — client or server aborted mid-exchange.
  #   "SASL authentication timed out" — timeout, not a credential error.
  #   Everything else — unknown reasons default to TRANSIENT to avoid
  #     falsely parking a session on an unrecognized error message from
  #     a non-standard IRCd. Permanent-fail must be an affirmative match.
  #
  # Case-insensitive substring matching: IRCd phrasing varies; targeting
  # the distinctive substring is more robust than exact string equality.
  @spec sasl_terminal?(String.t()) :: boolean()
  defp sasl_terminal?(trailing) when is_binary(trailing) do
    lower = String.downcase(trailing)

    String.contains?(lower, "authentication failed") or
      String.contains?(lower, "invalid username") or
      String.contains?(lower, "password incorrect")
  end

  # IRC services suite — delegates to `Grappa.IRC.Identifier.services_sender?/1`
  # (UX-4 bucket G unified the closed allowlist there so EventRouter
  # inbound NOTICE/PRIVMSG routing and this outbound path read from a
  # single source). PRIVMSG to one is a credential or control command
  # (NickServ IDENTIFY, ChanServ REGISTER, OperServ ROOMS, etc.) —
  # never persist body to scrollback (cleartext password leak, W12) and
  # never broadcast over PubSub (other tabs of the same user shouldn't
  # see the password). Generic rule, not NSInterceptor-specific:
  # NSInterceptor's regex matches NickServ only; this scrollback skip
  # is broader.
  #
  # Bucket H — lifecycle/S4 history: pre-fix this used
  # `String.ends_with?(target, "serv")` which silently misclassified
  # ANY target ending in those bytes — channels like `#dataserv` /
  # `#aiserv`, nicks like `Conserv` / `Dataserv` / `Reserv` (real ops
  # nicks on some networks) — and silently dropped them from
  # scrollback. The closed allowlist (now in Identifier) is the
  # privacy contract.
  defp service_target?(target), do: Identifier.services_sender?(target)

  # #537 axis 2 — the SINGLE network-aware identifier KEY fold every
  # Session.Server send/read handler routes a user-typed target through
  # before using it as a map/cache/accumulator/window/PubSub-topic key.
  # WIRE and DISPLAY forms stay RAW (the target ships upstream as-typed;
  # dm_with / target_display keep their case). Only the Server + EventRouter
  # know the network's CASEMAPPING (from 005 → `state.isupport`), so the
  # facade now passes the target RAW and the fold happens HERE.
  #
  # `Identifier.canonical_target/2` normalises the rfc1459 national chars
  # (`[ ] \ ~` → `{ } | ^` on a solanum/Libera network) then ASCII-folds;
  # on `:ascii` (bahamut/Azzurra, pre-005, hot-reload-absent isupport) the
  # normalise step is a no-op, so this is byte-identical to the pre-#537
  # `canonical_channel`/`canonical_nick` fold on every ASCII network (all
  # of prod). `Map.get` default (not `state.isupport`) mirrors the module's
  # hot-reload safety — a live proc whose state predates the `:isupport`
  # field folds `:ascii` instead of KeyError-crashing the :transient proc.
  @spec fold_key(t(), String.t()) :: String.t()
  defp fold_key(state, target) when is_binary(target),
    do: Identifier.canonical_target(target, session_casemapping(state))

  @spec session_casemapping(t()) :: Identifier.casemapping()
  defp session_casemapping(state),
    do: ISupport.casemapping(Map.get(state, :isupport, ISupport.default()))

  # The network's membership sigils, highest rank first (issue 1999) — the
  # ONE source both the grade snapshot and the roster sort read. Same
  # `Map.get` hot-reload shape as `session_casemapping/1`, and the twin of
  # `EventRouter.member_sigils/1` on the inbound side.
  @spec session_member_sigils(t()) :: [String.t()]
  defp session_member_sigils(state),
    do: ISupport.sigils(Map.get(state, :isupport, ISupport.default()))

  # The network's advertised STATUSMSG sigil set. Same `Map.get` hot-reload
  # shape as its two siblings above. issue 2179 gave it a second reader (the
  # egress peel in `{:send_statusmsg, …}`) beside the `:statusmsg` call the
  # web edge asks — and the two MUST be one expression: a send door peeling
  # with a different set from the one it published to the caller would refuse
  # what it just advertised, or accept what it did not.
  @spec session_statusmsg(t()) :: [String.t()]
  defp session_statusmsg(state),
    do: ISupport.statusmsg(Map.get(state, :isupport, ISupport.default()))

  # M3b — the authenticated, same-origin serving path a browser fetches
  # a cached peer avatar from — NEVER the raw third-party URL the peer's
  # CTCP AVATAR reply carried. Relative (no `base_url()` needed, unlike
  # `Grappa.Uploads.public_url/2`'s CTCP-reply use case): this only ever
  # reaches the browser over the already-authenticated wire, never IRC.
  @spec peer_avatar_route(t(), String.t()) :: String.t()
  defp peer_avatar_route(state, slug) do
    "/networks/#{state.network_id}/peer_avatar/#{slug}"
  end

  # M3b — resolves a WHOIS target's cached avatar URL, if any. Checks
  # THIS session's in-memory `peer_profile_cache` first (cheap, no DB
  # hit, populated by M2/M3b's own lazy query); falls back to
  # `Grappa.Avatars.get/2` (a DIFFERENT session on this network, or a
  # prior restart of this one, may have already cached this peer). `nil`
  # when neither has it — the common case for a target never seen in a
  # shared channel, or a fetch still in flight.
  @spec whois_target_avatar_url(t(), String.t()) :: String.t() | nil
  defp whois_target_avatar_url(state, target) do
    nick_key = fold_key(state, target)
    cache = Map.get(state, :peer_profile_cache, %{})

    case Map.get(Map.get(cache, nick_key, %{}), :avatar_slug) do
      slug when is_binary(slug) ->
        peer_avatar_route(state, slug)

      _ ->
        case Grappa.Avatars.get(state.network_id, nick_key) do
          nil -> nil
          row -> peer_avatar_route(state, row.slug)
        end
    end
  end

  # Issue 2597 — where the grappa user holding `target` on this network
  # connects from, for a requester entitled to know: this session holds
  # umode `o` or `O` (an IRC operator, who sees real hosts upstream anyway),
  # or the asking client speaks for a grappa admin (`accum.requester_admin`,
  # `GrappaWeb.AdminChannel.admin_socket?/1`). Anyone else gets `{nil, nil}`.
  #
  # Only once the ircd has confirmed somebody holds the nick (311 filled
  # `accum.user`), and only through `Session.registered_holders/3`, which
  # counts a session that has seen 001 — never the configured nick of one
  # in backoff, which a stranger may hold upstream. The answer pairs:
  # live socket addresses and no last-known one; or `[]` and the address
  # of that user's newest login, since a user with no socket open is still
  # somebody's client. More than one holder is a transient on one ircd and
  # is not resolved by picking: the bundle says nothing and the log says
  # who collided — never with an address.
  #
  # `Map.get` for `:umodes`, as every other reader here does (#216).
  @spec whois_grappa_client(t(), String.t(), WhoisAccum.t()) :: {[String.t()] | nil, String.t() | nil}
  defp whois_grappa_client(state, target, %WhoisAccum{user: user} = accum) when is_binary(user) do
    umodes = Map.get(state, :umodes, [])

    if accum.requester_admin or "o" in umodes or "O" in umodes do
      state.network_id
      |> Session.registered_holders(fold_key(state, target), session_casemapping(state))
      |> grappa_client_of(target)
    else
      {nil, nil}
    end
  end

  defp whois_grappa_client(_, _, _), do: {nil, nil}

  @spec grappa_client_of([{Session.subject(), String.t()}], String.t()) :: {[String.t()] | nil, String.t() | nil}
  defp grappa_client_of([{subject, label}], _) do
    case WSPresence.client_ips(label) do
      [] -> {[], Accounts.last_known_ip(subject)}
      ips -> {ips, nil}
    end
  end

  defp grappa_client_of([], _), do: {nil, nil}

  defp grappa_client_of(holders, target) do
    Logger.warning(
      "whois: #{length(holders)} sessions hold the nick " <>
        "(#{Enum.map_join(holders, ", ", fn {_, label} -> label end)}) — no client address shown",
      target: target
    )

    {nil, nil}
  end

  # Existing behavior — persist scrollback row, broadcast on per-channel
  # PubSub topic, send the wire line. Reply carries the persisted row.
  # Persist-then-send: if the persist fails (validation), the changeset
  # error reaches the caller without the wire ever being touched — clean
  # rollback. Reversing the order would be worse: a line the channel saw
  # but the sender's own scrollback lacks after a refresh.
  # BUGHUNT-1 A: a body larger than the wire-frame budget (LINELEN -
  # relayed-frame overhead, incl. the worst-case `:nick!user@host `
  # source prefix the server prepends — #246) is auto-split into N
  # fragments via
  # `Grappa.IRC.LineSplit.split_privmsg_body/3`; each fragment becomes
  # its OWN persist_event + broadcast + Client.send_privmsg, matching
  # what every other IRC client renders (and what other channel members
  # see — upstream relays each PRIVMSG as a separate row). The HTTP
  # reply returns the LAST fragment's persisted message so cic's
  # scrollback view aligns with the final row id. Default linelen=512
  # makes the fast-path `[body]` for typical-length messages — no
  # behavior change vs the pre-BUGHUNT-1 single-fragment loop.
  defp handle_persisting_send(target, body, state) do
    # #537 axis 2 — the persist/broadcast/window KEY folds network-aware
    # HERE (the facade now passes `target` RAW); the wire + `dm_with`
    # display keep the raw casing. Fold once and thread both forms.
    key = fold_key(state, target)

    fragments =
      LineSplit.split_privmsg_body(
        body,
        target,
        ISupport.linelen(Map.get(state, :isupport, ISupport.default()))
      )

    case persist_and_send_fragments(target, key, nil, fragments, state, nil) do
      {:ok, last_message} ->
        # #422: the operator's own outbound DM opens its server-side query
        # window too — a self-msg or a DM sent from another device must
        # surface the window in EVERY session without a reload (cic no
        # longer originates the open). ONE open per send (not per fragment),
        # ordered after the persist+broadcast so `query_windows_list` trails
        # the row. Same `dm_eligible?` discriminant as the inbound arm: an
        # outbound message to a channel is a no-op (window_key = folded key).
        maybe_open_query_window(state, %{channel: key})
        {:reply, {:ok, last_message}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  # issue 2179 — the ops-only channel message. Everything an ordinary channel
  # PRIVMSG does, with two facts changed and one added, all three coming from
  # the same peel:
  #
  #   * the KEY is the channel BEHIND the sigil (`@#chan` → `#chan`), not the
  #     wire target — which is also why this cannot reuse the plain arm
  #     unchanged: `Scrollback.target_kind/1` reads a leading `@` as
  #     nick-shaped, so `dm_peer/4` handed the raw target would thread an
  #     outbound DM to a peer called `@#chan`;
  #   * `dm_with` is therefore nil, and stays nil by construction rather than
  #     by a literal — see `outbound_dm_peer/4`;
  #   * `meta.statusmsg` carries the peeled RUN, byte-for-byte what
  #     `EventRouter.tag_statusmsg/2` records on the inbound copy, so the
  #     operator's own line renders with the #1247 badge the others' carry.
  #
  # The FRAGMENT budget is sized against the WIRE target, sigils included (as
  # `handle_notice_send/4` sizes against its recipient): the ircd counts the
  # bytes it is handed, and budgeting against the shorter `#chan` would put the
  # sigil's bytes over the line and lose the tail to truncation.
  @spec handle_statusmsg_send(String.t(), String.t(), String.t(), String.t(), t()) ::
          {:reply, {:ok, Scrollback.Message.t()} | {:error, term()}, t()}
  defp handle_statusmsg_send(target, channel, level, body, state) do
    key = fold_key(state, channel)

    fragments =
      LineSplit.split_privmsg_body(
        body,
        target,
        ISupport.linelen(Map.get(state, :isupport, ISupport.default()))
      )

    # No `maybe_open_query_window/2` afterwards, unlike `handle_persisting_send/3`:
    # a channel at a membership level is a channel, and the window it belongs to
    # already exists (or does not, and a send is not what opens one).
    case persist_and_send_fragments(target, key, level, fragments, state, nil) do
      {:ok, last_message} -> {:reply, {:ok, last_message}, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # #640 — persist the CTCP-query self-echo to the SOURCE window + relay the
  # wire frame to the recipient, WITHOUT opening a query window. A CTCP query is
  # single-frame (never line-split — splitting a `\x01`-framed body mid-frame
  # would corrupt it), so this is a deliberately non-fragmenting sibling of
  # `persist_and_send_fragments`: the wire target (`ctcp_target`) and the
  # persist key (`fold_key(source)`) are distinct, `dm_with` is nil (control
  # surface, not a DM), and the meta carries the typed CTCP verb/args PLUS
  # `ctcp_target` so the render shows "→ CTCP VERB args to <recipient>" off the
  # message. Reuses the shared `ctcp_self_echo_meta/1` (SSOT
  # `Grappa.IRC.CTCP.verb_args/1`), `Persistor` (push: false — own outbound
  # never self-notifies), and `send_privmsg_or_log/3`.
  @spec handle_ctcp_send(String.t(), String.t(), String.t(), t()) ::
          {:reply, {:ok, Scrollback.Message.t()} | {:error, term()}, t()}
  defp handle_ctcp_send(source, ctcp_target, body, state) do
    key = fold_key(state, source)

    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          # #640 — persist/broadcast KEY is the SOURCE window, network-folded
          # (NOT the wire recipient); the wire recipient rides `meta.ctcp_target`.
          channel: key,
          server_time: System.system_time(:millisecond),
          kind: :privmsg,
          sender: state.nick,
          body: body,
          meta: Map.merge(ctcp_self_echo_meta(body), %{ctcp_target: ctcp_target}),
          # #640 — a CTCP query is a control-surface probe, NOT a DM: no dm_with
          # (so no DM thread), and no `maybe_open_query_window` below (so no
          # phantom query window for the recipient).
          dm_with: nil
        },
        state.subject
      )

    with {:ok, message} <- Persistor.persist_and_broadcast(attrs, state, push: false),
         :ok <- send_privmsg_or_log(state.client, ctcp_target, body) do
      {:reply, {:ok, message}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  # #1225 — persist the NOTICE self-echo to the SOURCE window + relay the wire
  # frame to the recipient, WITHOUT opening a query window. Borrows #640's
  # routing (source-keyed echo, `dm_with: nil`, no auto-open) and the PRIVMSG
  # door's FRAGMENTING (a notice body is plain text, so an over-long one must
  # split rather than lose its tail to the ircd's truncation).
  #
  # Deliberately a sibling of `persist_and_send_fragments/6` rather than a
  # parameterisation of it: the two agree only on the recurse-persist-send
  # skeleton and differ on every attribute that matters — row kind, meta, the
  # `dm_with` rule (a notice threads nothing), the persist key's provenance
  # (source window vs wire target) and the wire verb. A flag threading four
  # forks through one function would read worse than the twenty lines below.
  @spec handle_notice_send(String.t(), String.t(), String.t(), t()) ::
          {:reply, {:ok, Scrollback.Message.t()} | {:error, term()}, t()}
  defp handle_notice_send(source, target, body, state) do
    key = fold_key(state, source)

    # `NOTICE` is one byte SHORTER on the wire than `PRIVMSG`, so the privmsg
    # budget is conservative by exactly that byte for a notice: fragments can
    # come out one byte smaller than strictly necessary, never one byte too
    # long. Reusing the sized-for-PRIVMSG splitter keeps ONE copy of the #246
    # worst-case relay ceilings (and of the fragment-count table `cic`'s
    # preview is pinned to) rather than forking it for a byte.
    fragments =
      LineSplit.split_privmsg_body(
        body,
        target,
        ISupport.linelen(Map.get(state, :isupport, ISupport.default()))
      )

    case persist_and_send_notice_fragments(key, target, fragments, state, nil) do
      {:ok, last_message} -> {:reply, {:ok, last_message}, state}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  @spec persist_and_send_notice_fragments(
          String.t(),
          String.t(),
          [String.t()],
          t(),
          Scrollback.Message.t() | nil
        ) :: {:ok, Scrollback.Message.t()} | {:error, term()}
  defp persist_and_send_notice_fragments(_, _, [], _, last_message), do: {:ok, last_message}

  defp persist_and_send_notice_fragments(key, target, [fragment | rest], state, _) do
    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          # The persist/broadcast KEY is the SOURCE window, network-folded (NOT
          # the wire recipient) — the recipient rides `meta.notice_target`.
          channel: key,
          server_time: System.system_time(:millisecond),
          kind: :notice,
          sender: state.nick,
          body: fragment,
          # No `sender_prefix` snapshot: the echo renders as "→ notice to
          # <recipient>", which never shows the operator's channel grade, so
          # storing it would be state nobody reads.
          meta: %{notice_target: target},
          # A notice threads no conversation — no DM, and (upstream in the
          # caller) no query window for the recipient.
          dm_with: nil
        },
        state.subject
      )

    with {:ok, message} <- Persistor.persist_and_broadcast(attrs, state, push: false),
         :ok <- send_notice_or_log(state.client, target, fragment) do
      persist_and_send_notice_fragments(key, target, rest, state, message)
    else
      {:error, _} = err -> err
    end
  end

  # `statusmsg` (issue 2179) is the peeled membership run for an ops-only
  # channel message (`"@"`, `"@+"`), or nil for an ordinary send. ONE parameter
  # rather than a second copy of this loop, because the two agree on every
  # attribute that matters — kind classification, key, sender, the grade
  # snapshot, the CTCP echo meta, the wire verb, the fragment recursion — and
  # disagree on exactly the two things the run itself decides (`meta.statusmsg`
  # and whether the peer question arises at all). That is the inverse of
  # `handle_notice_send/4`'s case, which forked on four attributes and is
  # rightly its own loop.
  @spec persist_and_send_fragments(
          String.t(),
          String.t(),
          String.t() | nil,
          [String.t()],
          t(),
          Scrollback.Message.t() | nil
        ) ::
          {:ok, Scrollback.Message.t()} | {:error, term()}
  defp persist_and_send_fragments(_, _, _, [], _, last_message),
    do: {:ok, last_message}

  defp persist_and_send_fragments(target, key, statusmsg, [fragment | rest], state, _) do
    # Issue #14: the operator's own `/me` (cic sends `\x01ACTION text\x01`
    # as a PRIVMSG body) must self-echo-persist as :action, NOT :privmsg —
    # otherwise cic renders it on the privmsg branch (`<nick> ACTION text`)
    # instead of the action branch (`* nick text`). Classify per fragment
    # through the SAME `Grappa.IRC.CTCP.action?/1` the inbound EventRouter
    # path uses, so both halves of every ACTION agree. The envelope is
    # preserved on every fragment by `LineSplit.split_ctcp_action/2`, so
    # each fragment still opens with `\x01ACTION ` and classifies correctly.
    kind = if CTCP.action?(fragment), do: :action, else: :privmsg

    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          # #537 axis 2 — the persist/broadcast KEY is the network-folded
          # `key` (the DM/channel window key), NOT the raw wire target.
          channel: key,
          server_time: System.system_time(:millisecond),
          kind: kind,
          sender: state.nick,
          body: fragment,
          # #25: snapshot the operator's own channel-grade glyph
          # so a later MODE change can't retroactively re-prefix their
          # own outbound lines. Mirror of EventRouter.put_sender_prefix
          # for the inbound side; nil → %{} for DM targets / plain grade.
          # Members-map lookup uses the folded `key` (EventRouter keys the
          # members map by the folded channel too).
          #
          # #591 — merge the typed `meta.ctcp` for the operator's OWN outbound
          # CTCP self-echo (`/ctcp`, `/ping`), so cic renders "→ CTCP VERB"
          # instead of the raw \x01 body of the query it just sent. Same SSOT
          # (`Grappa.IRC.CTCP.verb_args/1`) and same call-site that already
          # classifies ACTION at line ~3302 — inbound (EventRouter NOTICE arm)
          # + outbound classified identically, per the #14 lesson. ACTION keeps
          # its `:action` kind; cic ignores meta.ctcp on :action rows.
          #
          # issue 2179 — plus `meta.statusmsg` when this send addressed a
          # membership level. Same key, same value shape and the same whole-run
          # rule as `EventRouter.tag_statusmsg/2` writes on the inbound copy:
          # cic's #1247 badge reads one field, so both halves of an ops-only
          # exchange must fill it or the operator's own line is the only one in
          # the window that looks like a plain channel message.
          meta:
            state
            |> own_sender_prefix_meta(key)
            |> Map.merge(ctcp_self_echo_meta(fragment))
            |> Map.merge(statusmsg_meta(statusmsg)),
          # CP14 B3 — outbound DM detection. `Scrollback.dm_peer/4` is
          # the single source for the rule (channel msg vs DM): for
          # outbound, target is the peer iff target is nick-shaped (no
          # #/&/!/+ sigil and not "$server"). The EventRouter inbound
          # path uses the same fn, so both halves of every DM thread
          # land with matching `dm_with` values. `:action` is a
          # dm-eligible kind alongside `:privmsg` (Scrollback.dm_peer/4).
          # `dm_with` is DISPLAY → the RAW peer nick (the MATCH folds); pass
          # the raw `target`, not the folded key.
          dm_with: outbound_dm_peer(statusmsg, kind, target, state.nick)
        },
        state.subject
      )

    # Persist + broadcast via the shared Persistor (`push: false` — an
    # operator's own outbound row must not self-notify or fire the #267
    # window-counts push; that obligation is the inbound arm's alone),
    # then relay upstream RAW (wire stays as-typed — #537). A failed write
    # stops the fragment run and travels back to the caller as
    # `{:error, reason}` (issue 2370); `send_privmsg_or_log/3` logs which
    # kind of failure it was.
    with {:ok, message} <- Persistor.persist_and_broadcast(attrs, state, push: false),
         :ok <- send_privmsg_or_log(state.client, target, fragment) do
      persist_and_send_fragments(target, key, statusmsg, rest, state, message)
    else
      {:error, _} = err -> err
    end
  end

  # issue 2179 — the peeled membership run as a meta FRAGMENT, or nothing.
  # `nil` is ABSENCE, not a value: `Grappa.Scrollback.Meta`'s per-kind contract
  # says presence IS the test for an ops-only row, so writing `statusmsg: nil`
  # on every ordinary channel message would badge the entire scrollback.
  #
  # Shaped as a fragment to MERGE rather than as a map to thread through,
  # because that is exactly what its neighbour `ctcp_self_echo_meta/1` is: same
  # problem (an optional typed key on the outbound meta), same solution, same
  # `optional(…)` contract. Threading the whole map through instead made the
  # spec a supertype of what the one call site can hand it — dialyzer named the
  # inconsistency before a reader did.
  @spec statusmsg_meta(String.t() | nil) :: %{optional(:statusmsg) => String.t()}
  defp statusmsg_meta(nil), do: %{}
  defp statusmsg_meta(level) when is_binary(level), do: %{statusmsg: level}

  # issue 2179 — who this outbound row threads a DM with, if anyone.
  #
  # A peeled run answers the question by existing: a STATUSMSG target is a
  # CHANNEL at a membership level, so there is no peer, and asking
  # `Scrollback.dm_peer/4` anyway would get the WRONG answer rather than none —
  # `target_kind/1` classifies by the FIRST byte, and `@#chan` opens with no
  # channel sigil, so the raw wire target reads as nick-shaped and comes back
  # as the DM peer. That row is the outbound phantom this arm exists to
  # prevent, one `dm_with` instead of one window.
  # `kind` is the pair this loop classifies a fragment into (`:action` when the
  # body is a CTCP ACTION, `:privmsg` otherwise) — spelled as the literal union
  # rather than `Scrollback.Message.kind()`, which also carries `:notice`: a
  # notice never reaches this loop, and a spec wider than what the call site
  # can produce is the one dialyzer refuses to let stand.
  @spec outbound_dm_peer(String.t() | nil, :action | :privmsg, String.t(), String.t()) ::
          String.t() | nil
  defp outbound_dm_peer(nil, kind, target, own_nick),
    do: Scrollback.dm_peer(kind, target, own_nick, own_nick)

  defp outbound_dm_peer(level, _, _, _) when is_binary(level), do: nil

  # #25: the operator's own channel grade for an outbound content row, as
  # `%{sender_prefix: <sigil>}` or `%{}` (DM target / plain / untracked).
  # `key` is ALREADY the network-folded channel window key (`fold_key/2`,
  # #537) — the same key EventRouter's members map is keyed under — so the
  # lookup hits directly, no re-fold.
  #
  # issue 1999 — the precedence run is the network's, matching the inbound
  # twin `EventRouter.put_sender_prefix/5`. An operator who is founder on a
  # PREFIX-rich network used to see their OWN lines rendered plain.
  @spec own_sender_prefix_meta(t(), String.t()) :: map()
  defp own_sender_prefix_meta(state, key) do
    sigils = get_in(state.members, [key, state.nick]) || []

    case Identifier.member_prefix(sigils, session_member_sigils(state)) do
      nil -> %{}
      prefix -> %{sender_prefix: prefix}
    end
  end

  # #591 — the typed CTCP meta for the operator's OWN outbound CTCP self-echo,
  # or `%{}` for a plain body. FLAT keys (`ctcp_verb`/`ctcp_args`) — mirrors
  # `EventRouter.ctcp_meta/1` (the inbound half): both wrap the shared
  # `Grappa.IRC.CTCP.verb_args/1` SSOT, kept per-site because each persist path
  # assembles its own meta map. cic reads `meta.ctcp_verb`/`meta.ctcp_args`
  # (typed) — never \x01. ACTION rides its dedicated `:action` kind; cic ignores
  # meta.ctcp_* on :action rows.
  @spec ctcp_self_echo_meta(binary()) ::
          %{optional(:ctcp_verb) => String.t(), optional(:ctcp_args) => String.t()}
  defp ctcp_self_echo_meta(fragment) do
    case CTCP.verb_args(fragment) do
      # /me ACTION rides its own :action kind (set at line ~3302) — never
      # double-tag it into meta.
      {"ACTION", _} -> %{}
      {verb, args} -> %{ctcp_verb: verb, ctcp_args: args}
      :none -> %{}
    end
  end

  @spec send_privmsg_or_log(pid(), String.t(), String.t()) :: Client.send_result()
  defp send_privmsg_or_log(client, target, body) do
    case Client.send_privmsg(client, target, body) do
      :ok ->
        :ok

      {:error, :invalid_line} = err ->
        Logger.error("client rejected privmsg AFTER persist — facade bypass?",
          channel: target
        )

        err

      {:error, reason} = err ->
        log_write_failed_after_persist("privmsg", target, reason)
        err
    end
  end

  # #1225 — the NOTICE twin of `send_privmsg_or_log/3`. A reject AFTER the
  # persist means the facade's guard was bypassed; say so rather than losing
  # the frame in silence.
  @spec send_notice_or_log(pid(), String.t(), String.t()) :: Client.send_result()
  defp send_notice_or_log(client, target, body) do
    case Client.send_notice(client, target, body) do
      :ok ->
        :ok

      {:error, :invalid_line} = err ->
        Logger.error("client rejected notice AFTER persist — facade bypass?",
          channel: target
        )

        err

      {:error, reason} = err ->
        log_write_failed_after_persist("notice", target, reason)
        err
    end
  end

  # issue 2370 — the row is in scrollback and the write behind it did not
  # complete. The line names which of the two that means: a transport error
  # means the frame never left, a `:timeout` means nobody knows yet (the
  # frame waits in the Client's mailbox and may still go out).
  @spec log_write_failed_after_persist(String.t(), String.t(), atom()) :: :ok
  defp log_write_failed_after_persist(verb, target, :timeout) do
    Logger.warning("#{verb} row persisted; upstream write timed out — delivery unknown",
      channel: target,
      reason: inspect(:timeout)
    )
  end

  defp log_write_failed_after_persist(verb, target, reason) do
    Logger.warning("#{verb} row persisted; upstream write failed — not sent",
      channel: target,
      reason: inspect(reason)
    )
  end

  # #1225 — the NOTICE twin of `handle_service_target_send/3`: wire-only, no
  # row, no broadcast. Same W12 reason as the PRIVMSG door — a `/notice
  # nickserv identify <pass>` is a fat-fingered credential, and persisting it
  # would archive the secret the PRIVMSG carve-out exists to keep out.
  @spec handle_service_target_notice(String.t(), String.t(), t()) ::
          {:reply, {:ok, :no_persist} | {:error, :invalid_line | Session.send_transport_error()}, t()}
  defp handle_service_target_notice(target, body, state) do
    case Client.send_notice(state.client, target, body) do
      :ok ->
        {:reply, {:ok, :no_persist}, state}

      {:error, :invalid_line} = err ->
        Logger.error("client rejected service-target notice", target: target)

        {:reply, err, state}

      {:error, _} = err ->
        maybe_log_send_failure("service_target_notice", err)
        {:reply, err, state}
    end
  end

  # Service-target path — wire-only, no Scrollback row, no PubSub
  # broadcast. Reply tag `{:ok, :no_persist}` keeps callers' `{:ok, _}`
  # match-shape working (e.g. a user's manual `PRIVMSG NickServ
  # :IDENTIFY` from cicchetto).
  @spec handle_service_target_send(String.t(), String.t(), t()) ::
          {:reply, {:ok, :no_persist} | {:error, :invalid_line | Session.send_transport_error()}, t()}
  defp handle_service_target_send(target, body, state) do
    case Client.send_privmsg(state.client, target, body) do
      :ok ->
        {:reply, {:ok, :no_persist}, state}

      {:error, :invalid_line} = err ->
        Logger.error("client rejected service-target privmsg",
          target: target
        )

        {:reply, err, state}

      {:error, _} = err ->
        maybe_log_send_failure("service_target_privmsg", err)
        {:reply, err, state}
    end
  end

  # GH #189 — run the on-connect perform list at 001, then (unless the list
  # already identified) grappa's built-in NickServ IDENTIFY, BEFORE autojoin.
  # Every line goes through the SAME outbound choke point as `/quote`
  # (`Client.send_raw/2`, then `capture_outbound_ns_secret/3` on the written
  # line), so `NSInterceptor` stages the `+r` rendezvous for any identify. This REPLACES the old
  # `maybe_stage_pending_password/1`: the built-in identify used to be emitted
  # by AuthFSM inside `Grappa.IRC.Client`, bypassing the choke point, so the
  # host had to stage `pending_auth` by hand. Now the identify leaves through
  # the choke point like any other line and self-stages. Running perform +
  # identify + autojoin in this ONE handler (not split across Client + Server)
  # makes their order deterministic rather than a cross-process race.
  #
  # `$nickserv_pass` + the built-in identify both resolve to
  # `nickserv_secret/1` — since #124 the ONE `:nickserv_identify`
  # `pending_password`, which is cleared after this pass. One-shot, mirroring
  # the old staging: a defensive re-welcome (a second 001 without an
  # intervening crash) must not re-run against a stale secret.
  #
  # #124 narrowed the re-welcome behaviour, deliberately. The retired #509
  # `nickserv_pass` field was persistent config, so it DID re-identify on a
  # re-welcome while `pending_password` does not. Now that the secret has one
  # home, the perform list + `$oper_pass` still re-run but the identify does
  # not — and that is the safer half of the old split, not a loss: the +r the
  # first identify won is still held, so a second one buys nothing.
  @spec run_perform_and_identify(t(), String.t()) :: t()
  defp run_perform_and_identify(state, welcomed_nick) do
    # GH #509 — one effective secret drives BOTH the `$nickserv_pass` expansion
    # and the built-in identify, so the `consumed?` suppression signal stays
    # honest whatever the source.
    effective_ns = nickserv_secret(state)

    %{lines: lines, consumed_nickserv_pass?: consumed?} =
      PerformList.expand(state.perform_list, %{
        nickserv_pass: effective_ns,
        oper_pass: state.oper_pass,
        nick: configured_nick(state)
      })

    # Redaction only — line COUNT + total bytes, never the text. A user may
    # paste a literal password instead of a variable, so no line is safe to
    # log (mirror of the `/quote` byte-size-only log line).
    if lines != [] do
      bytes = lines |> Enum.map(&byte_size/1) |> Enum.sum()
      Logger.info("perform: ran #{length(lines)} on-connect line(s) (#{bytes} bytes)", verb: :perform)
    end

    lines
    |> Enum.reduce(state, &send_perform_line(&2, &1))
    |> maybe_builtin_identify(effective_ns, consumed?, welcomed_nick)
    |> Map.put(:pending_password, nil)
  end

  # GH #509 / #124 — the effective NickServ secret for `$nickserv_pass`
  # expansion + the built-in identify. ONE source since #124: the credential
  # password, staged as `pending_password`. The #509 second source (a dedicated
  # `nickserv_pass` field that WON ahead of it, decoupled from `auth_method`)
  # is gone — two editable homes for one secret is the split brain #124 cures.
  #
  # Documented twin of `Grappa.Networks.Credential.recover_secret/1`, and the
  # two really are identical now: `recover_secret/1` gates on
  # `auth_method == :nickserv_identify` + non-empty, and `pending_password`
  # carries exactly that gate applied earlier — `pending_password_from_opts/1`
  # only binds a non-empty password on `:nickserv_identify`. Kept as a named
  # function, not inlined, because that equivalence is the contract: a future
  # change to either MUST move both.
  @spec nickserv_secret(t()) :: String.t() | nil
  defp nickserv_secret(%{pending_password: pw}), do: pw

  # GH #885 — the value bound to `$nick`. The CONFIGURED nick, never
  # `state.nick`: the feature exists for the case where the live nick is the
  # wrong one (`vjt_` after a 433 fallback), so binding the live nick would
  # expand to exactly the value that fails to identify. Today `state.nick` and
  # `state.configured_nick` happen to be equal on the ordinary connect path —
  # `run_perform_and_identify/2` runs before EventRouter reconciles 001, and a
  # dropped socket respawns the process with fresh opts — but that equality is
  # an ORDERING accident, not the contract. It already breaks on the defensive
  # re-welcome (a second 001 with no intervening crash, the case
  # `cancel_and_drain` above exists for) after a rename.
  #
  # #229 hot-reload safety — `Map.get`, never dot-access: a process predating
  # this field would KeyError here on its next 001. The fallback is the live
  # nick, which is wrong in exactly the alt-nick case this feature exists for
  # — but it is bounded to processes that predate the upgrade AND to a second
  # 001 within them, and a degraded expansion beats crashing a live session on
  # a hot deploy.
  @spec configured_nick(t()) :: String.t()
  defp configured_nick(state), do: Map.get(state, :configured_nick, state.nick)

  # Sends one expanded perform line through the outbound choke point:
  # `Client.send_raw` (which frames + CR/LF/NUL-guards the line), then, once
  # it was written, capture any NickServ secret (stages the `+r` rendezvous).
  # Non-fatal on a dead socket or a line the guard rejects — a failed
  # on-connect line must never crash the freshly-registered session.
  @spec send_perform_line(t(), String.t()) :: t()
  defp send_perform_line(state, line) do
    result = Client.send_raw(state.client, line)
    _ = maybe_log_send_failure("perform_line", result)
    capture_outbound_ns_secret(state, line, result)
  end

  # #189 / #509 / #124 — grappa's built-in NickServ IDENTIFY, sent AFTER the
  # perform list. Fires whenever an EFFECTIVE NickServ secret exists
  # (`nickserv_secret/1` — since #124 the `:nickserv_identify` credential
  # password, the single source). Suppressed when the perform list already
  # consumed `$nickserv_pass` (the STRUCTURAL signal from the expander — never a
  # scan of the line text). Routed through `send_perform_line/2` so it
  # self-stages `pending_auth` via the choke point exactly like a user-typed
  # identify.
  #
  # issue 2380 — only ever for the CONFIGURED nick. The verb names no nick, so
  # services check it against the nick in use, and a registration that landed
  # on a fallback (`vjt_`) used to send the secret for THAT nick — the wrong
  # account, possibly someone else's — and then never identify the real one
  # once the #2253 reclaim brought it back. So a drifted welcome HOLDS the
  # identify in `deferred_identify_secret` instead; the reclaim's NICK echo
  # sends it, once, to the right nick (`maybe_identify_on_reclaimed_nick/2`),
  # and the `+r` that follows releases the deferred autojoin. Same rule #2371
  # applies to REGISTER: the secret only counts on the configured nick.
  # issue 2392 — a GhostRecovery in flight is the same rule, not an exception.
  # A drifted welcome HOLDS the secret whether or not a sequence is armed: at
  # the 001 for `<nick>_` the built-in would name the fallback nick, the very
  # account this rule keeps the secret away from. GhostRecovery sends no
  # IDENTIFY of its own: on `:succeeded` its `NICK` back is a reclaim like any
  # other, and the echo releases the slot. On `:failed` / `:ghost_timeout` the
  # slot stays, so a later reclaim onto the configured nick still identifies.
  @spec maybe_builtin_identify(t(), String.t() | nil, boolean(), String.t()) :: t()
  defp maybe_builtin_identify(state, secret, false, welcomed_nick)
       when is_binary(secret) and secret != "" do
    drifted? = fold_key(state, welcomed_nick) != fold_key(state, configured_nick(state))

    if drifted?,
      do: Map.put(state, :deferred_identify_secret, secret),
      else: send_perform_line(state, "PRIVMSG NickServ :IDENTIFY #{secret}")
  end

  defp maybe_builtin_identify(state, _, _, _), do: state

  # issue 2380 — extends #2253: the reclaim brought the configured nick back,
  # so send the identify the drifted welcome held (see `maybe_builtin_identify/4`).
  # Fires on the NICK ECHO, never on the reclaim send: until the server has
  # confirmed the rename the nick in use is still the fallback, and an identify
  # sent then would go to exactly the account it was held back from.
  #
  # One-shot: the slot is emptied whichever way this resolves, so the secret
  # leaves at most once. If RecoverIdentity is mid-sequence it sends its own
  # IDENTIFY, so the slot is dropped unsent rather than doubling it. An armed
  # GhostRecovery is not that case: it sends no IDENTIFY (issue 2392), so an
  # echo that lands while it still waits on its WHOIS — the operator's `/nick`,
  # read by the server first — sends the held one, or nothing ever would. Any
  # rename onto the configured nick consumes it — the reclaim, or the operator's
  # own `/nick` after a refused reclaim — because the nick in use is the right
  # one either way. `Map.get` for #229 hot-reload safety.
  @spec maybe_identify_on_reclaimed_nick(t(), t()) :: t()
  defp maybe_identify_on_reclaimed_nick(%{nick: prev}, %{nick: next} = state)
       when prev != next do
    secret = Map.get(state, :deferred_identify_secret)

    if is_binary(secret) and fold_key(state, next) == fold_key(state, configured_nick(state)),
      do: send_held_identify(Map.put(state, :deferred_identify_secret, nil), secret),
      else: state
  end

  defp maybe_identify_on_reclaimed_nick(_, state), do: state

  @spec send_held_identify(t(), String.t()) :: t()
  defp send_held_identify(state, secret) do
    if match?(%RecoverIdentity{}, Map.get(state, :recover_identity)),
      do: state,
      else: send_perform_line(state, "PRIVMSG NickServ :IDENTIFY #{secret}")
  end

  # Cancel-and-arm the timed `pending_auth` rendezvous slot. Latest-wins
  # serialization for concurrent IDENTIFYs is automatic via Session.Server
  # mailbox FIFO (W8): if a second IDENTIFY arrives before the first's +r
  # confirmation, the second overwrites and the first's password is lost
  # (correct — the user changed their mind between the two calls). Cancel the
  # in-flight timer before arming a fresh one so timeouts always reflect the
  # most-recent capture.
  defp stage_pending_auth(state, password) do
    :ok = cancel_and_drain(state.pending_auth_timer, :pending_auth_timeout)

    # issue 2388 — the ceiling, not a fixed SLA: the `+r` (or any identity
    # source) releases the slot the moment it lands, so only a slot no
    # identity TRANSITION releases actually waits this out.
    ceiling_ms = Map.get(state, :pending_auth_timeout_ms, @pending_auth_timeout_ms)

    timer = Process.send_after(self(), :pending_auth_timeout, ceiling_ms)
    deadline = System.monotonic_time(:millisecond) + ceiling_ms

    %{state | pending_auth: {password, deadline}, pending_auth_timer: timer}
  end

  # issue 2388 — what the `:pending_auth_timeout` discard observed: the
  # identity verdict at the ceiling. Identified there, with the slot still
  # held, means no `:acquired` transition arrived while it was staged — e.g.
  # an IDENTIFY sent while the session was already identified.
  @spec pending_auth_discard_reason(t()) :: String.t()
  defp pending_auth_discard_reason(state) do
    if IdentityState.identified?(state),
      do: "session is identified, but no identity transition released the slot before the ceiling",
      else: "no identity before the ceiling"
  end

  # #129: REGISTER's secret goes in an UNTIMED slot. Services grant +r
  # minutes-to-hours after REGISTER (the user submits an emailed auth code
  # via `/ns AUTH` later), so the `pending_auth` ceiling (60s, issue 2388)
  # would discard it long before +r ever arrives. No timer here: held until
  # the +r transition commits it (`apply_effects/2`) or the session
  # terminates (GC). A second
  # REGISTER overwrites (latest-wins, mailbox FIFO). The unconfirmed secret
  # is never persisted — the DB invariant `password_encrypted set ⟺
  # permanent` stays pristine.
  #
  # #2371 — a USER session stages only a REGISTER of the CONFIGURED nick.
  # REGISTER carries no nick: services register the one worn when the line
  # arrives, so a REGISTER sent while wearing another nick registers THAT
  # account, and committing its secret would overwrite the configured nick's
  # (the credential holds one nick and one password). Visitors are left out
  # on purpose: `commit_identity/4` binds the password AND the nick held at
  # `+r` together, so their pair cannot drift this way.
  @spec maybe_stage_pending_registration(t(), String.t()) :: t()
  defp maybe_stage_pending_registration(%{subject: {:user, _}} = state, password) do
    if configured_nick?(state, state.nick) do
      stage_pending_registration(state, password)
    else
      Logger.info(
        "NickServ REGISTER of #{state.nick} is not the configured nick — credential left alone (#2371)",
        verb: :ns_capture
      )

      state
    end
  end

  defp maybe_stage_pending_registration(state, password),
    do: stage_pending_registration(state, password)

  defp stage_pending_registration(state, password) do
    Logger.debug("staged pending NickServ registration secret (untimed, #129)",
      verb: :ns_capture
    )

    %{state | pending_registration_secret: password}
  end

  # #978 / #2371 — does `nick` name the credential's account? RESETPASS
  # passes its explicit target; REGISTER and SET PASSWD act on the nick worn
  # when services read the line, so they pass `state.nick`. Folded, never
  # `==`: `Grappa-Test` and `grappa-test` are one account.
  @spec configured_nick?(t(), String.t()) :: boolean()
  defp configured_nick?(state, nick),
    do: fold_key(state, nick) == fold_key(state, configured_nick(state))

  # Single choke point for outbound-line NickServ-secret capture. Every
  # path that puts a line on the wire (send_privmsg, send_raw/`/quote`,
  # the #189 on-connect perform list + built-in identify, ghost-recovery
  # flush) runs this so no NickServ-secret form can bypass capture. Since
  # #189 the built-in registration IDENTIFY at 001 also flows through here
  # (see `run_perform_and_identify/2`) rather than being staged by hand.
  # The verb class from NSInterceptor picks the action: IDENTIFY-family →
  # stage timed `pending_auth`; REGISTER → stage untimed
  # `pending_registration_secret`; SET PASSWD → commit OPTIMISTICALLY
  # on-send (#131 — no `+r` fires for a password change, so there's no
  # rendezvous to stage against).
  #
  # The third argument is the WRITE's result, and every door runs this
  # AFTER its write: the secret counts only from a line that went out. A
  # line that did not changed nothing upstream, so committing or staging
  # it would store a password services never saw. `:timeout` is not a
  # write either, although its frame may still go out (issue 2370): the
  # stored password then stays the old one, and retyping it into the
  # network's password field (#124) repairs it, as it does for a change
  # services refused. `{:ok, _}` is the reply of a door that persists, which
  # answers ok only once every frame of the line was written.
  @spec capture_outbound_ns_secret(t(), String.t(), :ok | {:ok, term()} | {:error, term()}) :: t()
  defp capture_outbound_ns_secret(state, _, {:error, _}), do: state
  defp capture_outbound_ns_secret(state, line, {:ok, _}), do: capture_outbound_ns_secret(state, line, :ok)

  defp capture_outbound_ns_secret(state, line, :ok) do
    case NSInterceptor.intercept(line, state.nick) do
      {:capture, :register, password} ->
        maybe_stage_pending_registration(state, password)

      {:capture, :identify, password} ->
        Logger.debug("staged pending NickServ password from outbound identify",
          verb: :ns_capture
        )

        stage_pending_auth(state, password)

      {:capture, :set_passwd, new_password} ->
        commit_set_passwd(state, new_password)

      # #977 — a SET PASSWD Azzurra will refuse. Nothing is committed
      # BECAUSE nothing changes upstream either, so the two stay in sync and
      # services deliver the error notice to the user themselves; the reason
      # atom is the services error constant. Debug, not an alarm — same class
      # as the unidentified-visitor skip below. NEVER log the password.
      {:reject, :set_passwd, reason} ->
        Logger.debug("SET PASSWD not committed — services would reject it (#{reason})",
          verb: :ns_set_passwd
        )

        state

      # #978 — RESETPASS also commits on-send, and for a stronger reason:
      # `do_resetpass` de-identifies the user, so the `+r` a staged capture
      # would rendezvous with can never arrive.
      {:capture, :reset_passwd, target_nick, new_password} ->
        commit_reset_passwd(state, target_nick, new_password)

      # #978 — the same posture as the SET PASSWD reject above, for the
      # sibling verb's own guard chain.
      {:reject, :reset_passwd, reason} ->
        Logger.debug("RESETPASS not committed — services would reject it (#{reason})",
          verb: :ns_reset_passwd
        )

        state

      :passthrough ->
        state
    end
  end

  # The capture for a `handle_call` door that writes through a typed verb
  # helper: its reply IS the write's result — `:ok` / `{:ok, _}` only once
  # every frame went out, `{:error, _}` otherwise, including a persist that
  # failed before any write — so the reply is what decides, and `line` is
  # the line the door wrote, rebuilt for the sniff.
  @spec reply_capturing({:reply, reply, t()}, String.t()) :: {:reply, reply, t()}
        when reply: :ok | {:ok, term()} | {:error, term()}
  defp reply_capturing({:reply, reply, state}, line),
    do: {:reply, reply, capture_outbound_ns_secret(state, line, reply)}

  # #1394 — the outbound door for an ALREADY-ASSEMBLED wire line: send, then
  # sniff what was written. The sniff above is a choke point only where something calls it, and
  # until now what called it was the author of each new send site remembering
  # to — two comments were the whole enforcement mechanism. A path that
  # forgets does not fail; it stages nothing, the `+r` rendezvous never fires,
  # and the symptom surfaces later and elsewhere as a saved password that
  # stopped updating. Pairing the two here means a future path inherits the
  # capture by calling the ordinary sender.
  #
  # Scope is deliberately the two paths that hand over a RAW assembled line.
  # The typed verb helpers (`Client.send_privmsg` and friends) are left alone:
  # they build the line inside `IRC.Client`, so the sniff cannot see it here,
  # and every user-authored line already crosses the capture one frame up at
  # its `handle_call`. Widening the door to them would sniff the same line
  # TWICE — harmless for `:identify` (idempotent staging) but not for
  # `:set_passwd`/`:reset_passwd`, which commit on a written line.
  #
  # `origin` is not decoration. The door has ONE caller, the `{:reply, _, _}`
  # arm of `apply_effects/2`, which both paths reach (`emit_reply_lines/3`
  # maps the sub-machine lines onto it), so only `origin` still says which of
  # the three producers lost a line, and each loss is a different incident: a
  # dropped ghost-recovery line means a GHOST, a WHOIS or one of its two NICKs
  # never went out, a dropped recover-identity line means a NICK, an IDENTIFY,
  # a RECOVER or a RELEASE never went out, and a dropped `:event_router_reply`
  # line means either a CTCP answer to a stranger (VERSION, PING, USERINFO,
  # AVATAR) or, with `show_peer_profiles` on, our OWN USERINFO/AVATAR query
  # to a peer never went out — the atom says "reply", but the two queries
  # EventRouter sends on a peer's JOIN or a NAMES fold ride it too. One message
  # for all three would erase which. It rides as Logger metadata rather than
  # as prose so the message itself stays one greppable string.
  #
  # Fire-and-forget on send failure (REV-E H11): a dead socket must not
  # MatchError the Session, which a strict `:ok =` bind used to do on both
  # paths. Supervisor restart owns reconnect. The line is never logged — it
  # may BE the secret.
  @spec send_outbound(t(), String.t(), EventRouter.origin()) :: t()
  defp send_outbound(state, line, origin) do
    result = Client.send_line(state.client, line)

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("outbound line dropped: send_line failed",
          origin: origin,
          reason: inspect(reason)
        )
    end

    capture_outbound_ns_secret(state, line, result)
  end

  # #540 B1 — if the raw `/quote` line is a WHO command, prime the WHO
  # accumulator so its 352/315 reply drains into a WhoModal, exactly like the
  # structured `:send_who` verb (`who_pending` keyed by the folded target;
  # `target_display` preserves the raw args for the modal header). Without
  # this, a raw-WHO reply is unsolicited server-side and drops silently — the
  # "no error, no output" hole #540 B reports. Detected by an anchored regex,
  # mirroring the NickServ `NSInterceptor` sibling (a raw IRC frame starts
  # with its command verb; `Grappa.IRC.Parser` is NOT exported to this
  # boundary). `^WHO` followed by whitespace-or-EOL matches `WHO` and bare
  # `WHO` ONLY — `WHOIS`/`WHOWAS` (their own caches own the reply) never
  # match. The stripped args are the accumulator KEY (folded) + display ONLY;
  # the wire line was already shipped verbatim by `Client.send_raw`. A
  # malformed WHO the ircd never answers leaves a stranded entry that
  # `prime_pending/3`'s TTL sweep reaps.
  @who_line_re ~r/^WHO(\s|$)/i
  @who_strip_re ~r/^WHO\s*/i

  @spec maybe_prime_raw_who(t(), String.t()) :: t()
  defp maybe_prime_raw_who(state, line) do
    if Regex.match?(@who_line_re, line) do
      target = line |> String.replace(@who_strip_re, "") |> String.trim()
      chan_key = fold_key(state, target)

      pending =
        prime_pending(state.who_pending, chan_key, %{target_display: target, replies: []})

      %{state | who_pending: pending}
    else
      state
    end
  end

  # #131 — optimistic commit-on-send for an in-session NickServ SET PASSWD.
  # No `+r` MODE transition fires for a password change from an
  # already-identified session, and NOTICE-confirmation scraping is banned
  # (#91), so there is no positive confirmation signal: commit immediately
  # when a well-formed SET PASSWD leaves the wire. The user is
  # authenticated and it's their own deliberate change — success is the
  # common case. A rejected change (Azzurra `do_set_password` refuses
  # insecure / over-PASSMAX / same-as-current) stores a password that
  # didn't take, which the operator repairs by retyping it into
  # the per-network password field (#124, Settings -> General).
  #
  # Both credential homes via the same opaque committers the +r path uses,
  # picked per subject: visitors via `visitor_password_rotator`
  # (`Visitors.rotate_password/2` — identity-gated so an optimistic commit
  # can't promote an unidentified anon row to permanent, unlike the +r-only
  # `visitor_committer`), users via the #131 sibling `credential_committer`
  # (`Credentials.commit_password/3`). The commit is a side-effect (DB
  # write) with no capture slot of its own to stage; what it changes in
  # `state` is the identify slot it supersedes (`supersede_staged_identify/2`).
  #
  # #2371 — a USER session commits only while wearing the configured nick:
  # `do_set_password` rotates the WORN nick's account, and a rotation of any
  # other account must not land in this credential. Visitors keep the
  # unconditional path (see `maybe_stage_pending_registration/2`).
  @spec commit_set_passwd(t(), String.t()) :: t()
  defp commit_set_passwd(%{subject: {:user, _}} = state, new_password) do
    if configured_nick?(state, state.nick) do
      rotate_set_passwd(state, new_password)
    else
      Logger.info(
        "SET PASSWD on #{state.nick} is not the configured nick — credential left alone (#2371)",
        verb: :ns_set_passwd
      )

      state
    end
  end

  defp commit_set_passwd(state, new_password), do: rotate_set_passwd(state, new_password)

  defp rotate_set_passwd(state, new_password) do
    {result, meta} = rotate_stored_password(state, new_password)
    log_set_passwd_commit(result, meta)
    supersede_staged_identify(state, result)
  end

  # A rotation that committed makes the secret still staged for the `+r`
  # rendezvous stale. The slot is typically the 001 built-in IDENTIFY's,
  # waiting on its `+r`: left in place, that `+r` would commit the OLD
  # secret over the one just stored (`{:identity_secret_confirmed, _}` on a
  # visitor), while services now hold the new one. A rotation that did not
  # commit changed nothing stored, so the slot stays.
  @spec supersede_staged_identify(t(), {:ok, term()} | {:error, term()}) :: t()
  defp supersede_staged_identify(state, {:ok, _}) do
    :ok = cancel_and_drain(state.pending_auth_timer, :pending_auth_timeout)
    %{state | pending_auth: nil, pending_auth_timer: nil}
  end

  defp supersede_staged_identify(state, {:error, _}), do: state

  # Picks the committer for this subject and runs it, returning the result
  # plus the Logger metadata naming the credential home. Shared by the two
  # optimistic on-send rotations (SET PASSWD #131, RESETPASS #978) — they
  # write the same secret to the same row and differ only in what they log,
  # so the verb-specific part is the log helper, not the write.
  #
  # `{:error, :no_committer}` means no committer in the plan: a test fixture
  # / Bootstrap path without injection, or a pre-#131 session HOT-reloaded
  # before the `credential_committer` / `visitor_password_rotator` field
  # existed (the struct-key patterns fail to match, so we land on the
  # catch-all rather than crashing). The capture is observed but not
  # persisted; the operator-visible signal is the caller's log line, and
  # the now-stale stored password is repaired by retyping it into
  # the per-network password field (#124, Settings -> General). A cold restart re-inits with the committer wired.
  @spec rotate_stored_password(t(), String.t()) :: {{:ok, term()} | {:error, term()}, keyword()}
  defp rotate_stored_password(
         %{subject: {:visitor, visitor_id}, deps: %Deps{visitor_password_rotator: rotator}},
         new_password
       )
       when is_function(rotator, 2),
       do: {rotator.(visitor_id, new_password), [visitor_id: visitor_id]}

  defp rotate_stored_password(
         %{subject: {:user, user_id}, deps: %Deps{credential_committer: committer}},
         new_password
       )
       when is_function(committer, 1),
       do: {committer.(new_password), [user: user_id]}

  defp rotate_stored_password(_, _), do: {{:error, :no_committer}, []}

  # #978 — RESETPASS names the account it rotates, and it need not be ours:
  # the code is emailed, so a user holding two nicks can recover the other
  # one from this session. Committing that would store a secret belonging to
  # a different account in this credential — strictly worse than the stale
  # secret #978 exists to replace. The compare is against
  # `configured_nick/1` (the credential's `nick` column, #885), NOT the live
  # nick: after a 433 fallback the live nick is precisely the wrong one, and
  # it is the credential we are about to write.
  @spec commit_reset_passwd(t(), String.t(), String.t()) :: t()
  defp commit_reset_passwd(state, target_nick, new_password) do
    if configured_nick?(state, target_nick) do
      {result, meta} = rotate_stored_password(state, new_password)
      log_reset_passwd_commit(result, meta)
      supersede_staged_identify(state, result)
    else
      Logger.debug(
        "RESETPASS targets another account (#{target_nick}) — this credential left alone",
        verb: :ns_reset_passwd
      )

      state
    end
  end

  defp log_reset_passwd_commit({:ok, _}, meta) do
    Logger.info(
      "RESETPASS captured → stored credential updated (optimistic, #978)",
      Keyword.put(meta, :verb, :ns_reset_passwd)
    )
  end

  # A visitor whose credential never held a password. NOT the SET PASSWD
  # case: services accept a RESETPASS from an unidentified user — that is
  # what the verb is FOR — so this is not "services would reject it". We
  # simply have no stored secret to rotate, and `rotate_password/3` refuses
  # to promote an anon row on an optimistic write. The follow-up IDENTIFY
  # binds the new secret through the `+r` rendezvous instead.
  defp log_reset_passwd_commit({:error, :not_identified}, meta) do
    Logger.debug(
      "RESETPASS from a visitor with no stored credential — nothing to rotate",
      Keyword.put(meta, :verb, :ns_reset_passwd)
    )
  end

  defp log_reset_passwd_commit({:error, :no_committer}, meta) do
    Logger.error(
      "RESETPASS captured but no committer in plan — not persisted",
      Keyword.put(meta, :verb, :ns_reset_passwd)
    )
  end

  defp log_reset_passwd_commit({:error, reason}, meta) do
    Logger.error(
      "RESETPASS captured but credential commit failed",
      meta |> Keyword.put(:reason, inspect(reason)) |> Keyword.put(:verb, :ns_reset_passwd)
    )
  end

  defp log_set_passwd_commit({:ok, _}, meta) do
    Logger.info(
      "SET PASSWD captured → stored credential updated (optimistic, #131)",
      Keyword.put(meta, :verb, :ns_set_passwd)
    )
  end

  # An anon (never-`+r`-identified) visitor's SET PASSWD — services would
  # reject it, and `rotate_password/2` refuses to pin the row permanent.
  # Expected skip, not a failure: log at debug, no operator alarm.
  defp log_set_passwd_commit({:error, :not_identified}, meta) do
    Logger.debug(
      "SET PASSWD from unidentified visitor — not committed (services would reject)",
      Keyword.put(meta, :verb, :ns_set_passwd)
    )
  end

  defp log_set_passwd_commit({:error, :no_committer}, meta) do
    Logger.error(
      "SET PASSWD captured but no committer in plan — not persisted",
      Keyword.put(meta, :verb, :ns_set_passwd)
    )
  end

  defp log_set_passwd_commit({:error, reason}, meta) do
    Logger.error(
      "SET PASSWD captured but credential commit failed",
      meta |> Keyword.put(:reason, inspect(reason)) |> Keyword.put(:verb, :ns_set_passwd)
    )
  end

  # Drive the GhostRecovery FSM forward by one input. Terminal phases
  # (`:succeeded`, `:failed`) cancel the 8s timer and wipe both ghost
  # fields; non-terminal transitions just update the FSM struct.
  defp advance_ghost(state, input) do
    {_, next, lines} = GhostRecovery.step(state.ghost_recovery, input)
    state = emit_reply_lines(state, lines, :ghost_recovery)

    case next.phase do
      # The nick came back, so the fallback the 001 wanted to announce never
      # became true. Drop the parked row rather than announce a rename we
      # just undid.
      :succeeded ->
        :ok = cancel_and_drain(state.ghost_timer, :ghost_timeout)
        {:noreply, clear_ghost(state)}

      :failed ->
        :ok = cancel_and_drain(state.ghost_timer, :ghost_timeout)
        {:noreply, state |> release_nick_fallback() |> clear_ghost()}

      _ ->
        {:noreply, %{state | ghost_recovery: next}}
    end
  end

  defp clear_ghost(state),
    do: %{state | ghost_recovery: nil, ghost_timer: nil, parked_nick_fallback: nil}

  # issue 2253 — arm the bounded reclaim when 001 welcomed us under a nick that
  # is not the configured one. Returns `:ok`, not the state: the tick carries no
  # payload and no ref is kept, so there is genuinely nothing to thread, and a
  # `t()` return whose value every caller discards would only look like there
  # were.
  #
  # ONE tick per REGISTRATION, deliberately, and that is the bound. A second
  # 001 in the same process (the defensive re-welcome) arms a second tick, which
  # is right rather than sloppy: a fresh registration is a fresh world — other
  # channels, a lapsed ban, a ghost that has since died — so the refusal that
  # ended the previous attempt no longer describes it. What is NOT re-armed is
  # the attempt itself; see `reclaim_configured_nick/1`.
  #
  # `Map.get` for the delay mirrors the #229 hot-reload posture used by every
  # other field added to this state: a live proc predating the field must not
  # KeyError on its next 001. The fallback is the module default, which is the
  # production value, so a hot-reloaded session gets the real behaviour rather
  # than a degraded one.
  #
  # issue 2656 — keepnick makes the return value the state: with the switch on
  # the same delay arms keepnick's CANCELLABLE chain instead of the one-shot
  # (see `arm_keep_nick_tick/2`), and every 001 — drifted or not — first
  # cancels the chain of the registration before it, because a fresh
  # registration is the fresh world the paragraph above describes. With the
  # switch off the one-shot path below is byte-for-byte what #2253 shipped: no
  # ref kept.
  @spec maybe_arm_nick_reclaim(t(), String.t()) :: t()
  defp maybe_arm_nick_reclaim(state, welcomed_nick) do
    state = cancel_keep_nick(state)
    delay = Map.get(state, :nick_reclaim_ms, @nick_reclaim_ms)

    cond do
      fold_key(state, welcomed_nick) == fold_key(state, configured_nick(state)) ->
        state

      keep_nick?(state) ->
        arm_keep_nick_tick(state, delay)

      true ->
        _ = Process.send_after(self(), :nick_reclaim, delay)
        state
    end
  end

  # issue 2253 — ONE attempt at the configured nick, then done.
  #
  # Terminal by CONSTRUCTION rather than by reading the refusal. The measured
  # reason is that bahamut's refusal is not about the nick at all: the wire
  # trace in the issue is `437 [..., "#grappa-live", "Cannot change nickname
  # while banned or moderated on channel"]` and `435 [..., "#sniffo", "Cannot
  # change to a banned nickname"]` — the server is answering about THIS
  # session's condition in a channel it is joined to (`+m` without `+v`, a
  # matching ban), not about who holds the target nick. Asking again cannot
  # change that answer, so a ladder here would spin for as long as the session
  # stays in the channel. The refusal is therefore left to ROUTE (issue 2252's
  # half) instead of being consumed here: the operator needs to read why their
  # nick did not come back, and silence is what made this invisible for hours.
  #
  # This does NOT touch `RecoverIdentity`'s #623 bounded retry, which answers a
  # different question — there the 433/437 follows a `RECOVER`/`RELEASE` and
  # means "the services hold has not cleared YET", a condition that genuinely
  # does change on its own. Same numerics, different fact behind them.
  #
  # Three arms, and the middle one is the load-bearing skip:
  #
  #   * converged — the nick came back on its own (GhostRecovery's `:succeeded`
  #     leg, a services rename, the operator's own `/nick`). Folded compare, so
  #     a case-only difference is NOT a drift: bahamut folds `A-Z`, so `VJT` and
  #     `vjt` are one nick and re-NICKing between them is churn.
  #   * owned — GhostRecovery or RecoverIdentity is mid-sequence on this very
  #     nick. Firing here would race a machine already trying to win it. This
  #     cannot happen on the production delay (see `@nick_reclaim_ms`), so it
  #     exists for the shortened test seam and for a future caller — and it
  #     LOGS, because a silent skip is indistinguishable from "never armed",
  #     which is precisely the diagnosis this issue could not make.
  #   * drifted — send it, once. `maybe_log_send_failure/2` keeps a dead socket
  #     non-fatal: `Client.send_line/2` answers `{:error, :no_socket}` on a nil
  #     client, so a session whose socket died inside the delay warns instead of
  #     crashing.
  @spec reclaim_configured_nick(t()) :: t()
  defp reclaim_configured_nick(state) do
    want = configured_nick(state)

    cond do
      fold_key(state, state.nick) == fold_key(state, want) ->
        state

      identity_sequence_armed?(state) ->
        Logger.info("nick reclaim skipped — an identity sequence owns the nick",
          from: state.nick,
          to: want
        )

        state

      true ->
        Logger.info("nick reclaim attempted", from: state.nick, to: want)
        maybe_log_send_failure("nick_reclaim", Client.send_nick(state.client, want))
        state
    end
  end

  # #229 hot-reload safety — `Map.get`, never dot-access, for the same reason
  # the `:recover_identity` readers elsewhere in this module use it.
  @spec identity_sequence_armed?(t()) :: boolean()
  defp identity_sequence_armed?(state) do
    match?(%GhostRecovery{}, Map.get(state, :ghost_recovery)) or
      match?(%RecoverIdentity{}, Map.get(state, :recover_identity))
  end

  # ---------------------------------------------------------------------------
  # issue 2656 — keepnick: the #2253 reclaim, re-armed while the credential
  # opts in
  # ---------------------------------------------------------------------------
  #
  # Not a new machine. The #2253 tick already answers "are we wearing the nick
  # we were configured with?" off the LIVE nick; keepnick asks the same
  # question every `@keep_nick_interval_ms` instead of once, until the answer
  # is yes or a stop condition says asking again is pointless or unwanted.
  # What #2253 did not need and this does:
  #
  #   * a cancellable tick (`keep_nick_timer`), because a re-arming chain
  #     started twice runs twice;
  #   * attribution (`keep_nick_in_flight?`): a refusal that answers one of
  #     OUR tries is ours to read, one that answers the operator's `/nick` is
  #     theirs and routes as it always did;
  #   * a terminality table per (numeric, state) — `keep_nick_refusal/2`, the
  #     "say which of the two you are looking at" that #2253's decision-log
  #     entry demands of any arm that feeds 433/435/437 to a state machine.
  #
  # Coexistence with GhostRecovery is vjt's option A (issue 2656, relayed):
  # keepnick is allowed on every credential and neither sends nor swallows
  # while `identity_sequence_armed?/1` holds (arming RecoverIdentity also
  # lowers a try in flight); its first try is the #2253 try, after the ghost
  # window by ordering. Where services work, the nick is ours
  # before keepnick looks; where they do not (a ghost that will not die,
  # services down, a network with none, like IRCnet), keepnick keeps knocking.

  @spec keep_nick?(t()) :: boolean()
  defp keep_nick?(state), do: Map.get(state, :keep_nick, false) == true

  # The nick keepnick asks for: the configured one, cut to the advertised
  # NICKLEN (nil before 005 — no cut, as in `away_nick_target/1`). The cut is
  # what lets a REPEATED try converge: the ircd truncates an over-long NICK
  # (bahamut `strncpyzt(nick, parv[1], NICKLEN+1)`), so the live nick would
  # never fold-equal the uncut one and the chain would ask for ever. Nicks are
  # ASCII by `Identifier.valid_nick?/1`, so bytes are characters here.
  @spec keep_nick_target(t()) :: String.t()
  defp keep_nick_target(state) do
    want = configured_nick(state)

    case ISupport.nicklen(Map.get(state, :isupport, ISupport.default())) do
      cap when is_integer(cap) and byte_size(want) > cap -> binary_part(want, 0, cap)
      _ -> want
    end
  end

  # One tick. Four arms, and each says what it OBSERVED:
  #
  #   * converged — the chain ends: no send, no re-arm, no line (convergence
  #     already has its own `:nick_change` row in `$server`);
  #   * an identity sequence owns the nick — skip and LOG, like #2253;
  #   * an away rename is outstanding — pause without sending. Winning the
  #     nick now would be undone by `restore_away_nick/1`, which sends us back
  #     to the nick the away rename left (`vjt_`), losing the primary we just
  #     took. After the restore the next tick asks again;
  #   * otherwise — ask. Only a send the socket took marks a try in flight.
  #
  # There is no "switched off or stopped" arm, and that is not an omission:
  # a tick can only fire inside a running chain. Turning the switch off and
  # every stop go through `cancel_keep_nick/1`, which cancels the pending tick
  # AND drains one already fired; the review of PR 2688 measured the arm that
  # used to sit here unreachable (deleting it changed no outcome) and found it
  # masking a missing cancel on the switch-off path.
  @spec keep_nick_tick(t()) :: t()
  defp keep_nick_tick(state) do
    target = keep_nick_target(state)

    cond do
      fold_key(state, state.nick) == fold_key(state, target) ->
        state

      identity_sequence_armed?(state) ->
        Logger.info("keepnick try skipped — an identity sequence owns the nick", from: state.nick, to: target)
        rearm_keep_nick(state)

      Map.get(state, :away_nick_restore) != nil ->
        Logger.debug("keepnick try paused — an away rename is outstanding", from: state.nick, to: target)
        rearm_keep_nick(state)

      true ->
        state |> send_keep_nick_try(target) |> rearm_keep_nick()
    end
  end

  @spec send_keep_nick_try(t(), String.t()) :: t()
  defp send_keep_nick_try(state, target) do
    case Client.send_nick(state.client, target) do
      :ok ->
        Logger.debug("keepnick try", from: state.nick, to: target)
        Map.put(state, :keep_nick_in_flight?, true)

      {:error, _} = err ->
        maybe_log_send_failure("keep_nick", err)
        state
    end
  end

  @spec rearm_keep_nick(t()) :: t()
  defp rearm_keep_nick(state),
    do: arm_keep_nick_tick(state, Map.get(state, :keep_nick_interval_ms, @keep_nick_interval_ms))

  # Every keepnick tick goes through here, and every caller arrives with no
  # tick pending: the 001 cancels first; a live toggle arms only when the
  # switch was off, and turning it off cancelled; the tick re-arms from inside
  # its own fire, whose ref the handler has already cleared. That is what
  # keeps it ONE chain; a second cancel here would be dead, and mutation
  # measured that it was.
  @spec arm_keep_nick_tick(t(), non_neg_integer()) :: t()
  defp arm_keep_nick_tick(state, delay),
    do: Map.put(state, :keep_nick_timer, Process.send_after(self(), :keep_nick_tick, delay))

  @spec cancel_keep_nick(t()) :: t()
  defp cancel_keep_nick(state) do
    :ok = cancel_and_drain(Map.get(state, :keep_nick_timer), :keep_nick_tick)
    state |> Map.put(:keep_nick_timer, nil) |> Map.put(:keep_nick_in_flight?, false)
  end

  # A stop ends the chain for this registration: the cancel, and one line
  # saying so. The line is written only when there WAS a chain to stop, which
  # is a pending tick — every arm that keeps asking re-arms in the same tick,
  # the one that sends included, so a try in flight always has a tick behind
  # it. A `/nick <other>` on a session that already converged finds none and
  # logs nothing (log honesty). Nothing records the stop: with the tick gone,
  # nothing asks again until the next 001 or the switch going off and on.
  @spec stop_keep_nick(t(), :user_renamed | {:refused, keep_nick_refusal_code()}) :: t()
  defp stop_keep_nick(state, reason) do
    if Map.get(state, :keep_nick_timer) != nil,
      do: Logger.info("keepnick stopped", to: keep_nick_target(state), reason: inspect(reason))

    cancel_keep_nick(state)
  end

  # The terminality table, for a NICK-family refusal that arrived while one of
  # our tries was in flight. ONE rule, structural and the same on every ircd
  # we bind: only a refusal ABOUT THE TARGET NICK is swallowed, and only
  # 433/437 can be about it in the way that waiting changes —
  #
  #   433 [own, target, _]  somebody holds it (bahamut, solanum, IRCnet);
  #   437 [own, target, _]  a nick delay (solanum `nd_dict`, IRCnet history).
  #
  # Everything else is about THIS session and is shown and ends the attempt:
  # bahamut's 437 carries a CHANNEL in `params[1]` (banned or moderated there,
  # its only emitter), 435 a channel ban, 432 an erroneous / Q:lined / RESV'd
  # nick, 438 a `+d` channel or nick-flood, 484 IRCnet's restricted client,
  # 447 UnrealIRCd's `+N`. Asking again cannot change any of them, and hiding
  # them would hide why the nick does not come back — #2253's lesson. On
  # bahamut, 447 and 484 never answer a NICK (`m_nick.c` sends neither; 447 is
  # ERR_RESTRICTED from `/admin`, `/links` and channel code, 484
  # ERR_NOUNKNOWNLISTS from `m_list`), so there one can only arrive as the
  # reply to another verb, caught inside a try's round trip.
  #
  # Both ircds check collision (433) BEFORE the ban/moderation checks, so the
  # channel refusal arrives only on the try where the nick has become free:
  # that is when it is worth telling the operator, and it is the try this arm
  # sees.
  @spec keep_nick_refusal(t(), Message.t()) :: :swallow | :route
  defp keep_nick_refusal(state, %Message{command: {:numeric, code}, params: [_, about | _]})
       when code in [433, 437] do
    if fold_key(state, about) == fold_key(state, keep_nick_target(state)),
      do: :swallow,
      else: :route
  end

  defp keep_nick_refusal(_, _), do: :route

  # A refusal of one of our tries: swallow it, or route it exactly as it
  # always routed (the operator reads it in `$server`) and then stop with one
  # structured line saying so. Either way the try is answered. A try in
  # flight implies a running chain: only `keep_nick_tick/1` raises the flag,
  # re-arming in the same breath, and every door that turns the switch off or
  # stops keepnick lowers it (`cancel_keep_nick/1`), as does an identity
  # sequence arming. So the stop below always describes a live chain.
  @spec handle_keep_nick_refusal(Message.t(), t()) :: {:noreply, t()}
  defp handle_keep_nick_refusal(%Message{command: {:numeric, code}} = msg, state) do
    state = Map.put(state, :keep_nick_in_flight?, false)

    case keep_nick_refusal(state, msg) do
      :swallow ->
        {:noreply, state}

      :route ->
        {:noreply, routed} = route_numeric(msg, state)
        {:noreply, routed |> stop_keep_nick({:refused, code}) |> persist_keep_nick_stop(code)}
    end
  end

  # The "tell the user once" line (ruling point 4): `:server_event` on
  # `$server`, structured in `meta.keep_nick` for a client to render, with a
  # plain body for a client that does not know the key — the exception #676
  # already took for its fallback row, inherited here rather than decided
  # anew. Anonymous sender: grappa is speaking, nobody on the wire said it
  # (`persist_link_failure/2`'s posture).
  @spec persist_keep_nick_stop(t(), keep_nick_refusal_code()) :: t()
  defp persist_keep_nick_stop(state, code) do
    target = keep_nick_target(state)

    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          channel: "$server",
          server_time: System.system_time(:millisecond),
          sender: Message.anonymous_sender(),
          body: "stopped trying to get nick #{target} back: the server refused it (#{code})",
          meta: %{keep_nick: %{outcome: "stopped", target: target, numeric: code}}
        },
        state.subject
      )

    apply_effects([{:persist, :server_event, attrs}], state)
  end

  # The `/nick` door (#1894's rule: the DOOR tells the operator's rename from
  # ours, never the string). `/nick <target>` is "try now" and stops nothing;
  # any other nick is a choice made more recently than ours, and keepnick
  # stops for this registration rather than overrule it. No "switch on, and
  # registered" guard: a chain runs only then, and a stop with no chain
  # running is the no-op `stop_keep_nick/2` describes.
  @spec keep_nick_on_user_nick(t(), String.t()) :: t()
  defp keep_nick_on_user_nick(state, new_nick) do
    if fold_key(state, new_nick) == fold_key(state, keep_nick_target(state)),
      do: state,
      else: stop_keep_nick(state, :user_renamed)
  end

  # A self-NICK echo that lands us ON the target, by any route (our try,
  # services, the operator): the chain ends here, and the try it answers is
  # no longer in flight, so a refusal of some LATER rename (an away rename to
  # a taken nick) routes as the operator's and is not read as keepnick's.
  # The `:nick` command only: the 001 reconcile moves `state.nick` too.
  #
  # Being renamed back OFF the target needs no rule of its own. The chain
  # ended when we landed on it and nothing re-arms it within the
  # registration, so a services rename is never fought (ZNC's "do not fight
  # nickserv" holds by construction). Mutation measured it: a stop rule here
  # changed no test outcome, because nothing was left running to stop. No
  # switch guard either: with the switch off there is no chain, and the
  # cancel is a no-op.
  @spec keep_nick_on_own_nick(Message.t(), t(), t()) :: t()
  defp keep_nick_on_own_nick(%Message{command: :nick}, %{nick: prev}, %{nick: next} = state)
       when prev != next do
    if fold_key(state, next) == fold_key(state, keep_nick_target(state)),
      do: cancel_keep_nick(state),
      else: state
  end

  defp keep_nick_on_own_nick(_, _, state), do: state

  # A live toggle from `Credentials.update_credential_keep_nick/2`. Off cancels
  # the chain. On — turning it on IS asking again, so it is also how a stopped
  # keepnick resumes — starts the chain now if the session is registered,
  # rather than at the next 001; before 001 the welcome arms it. There is
  # nothing to cancel on the way in: the switch was off, and off cancelled.
  # The same value twice is a no-op, so a repeated write cannot start a second
  # chain beside a running one.
  @spec apply_keep_nick_toggle(t(), boolean()) :: t()
  defp apply_keep_nick_toggle(state, enabled) do
    cond do
      keep_nick?(state) == enabled ->
        state

      not enabled ->
        state |> cancel_keep_nick() |> Map.put(:keep_nick, false)

      registered(state) ->
        state |> Map.put(:keep_nick, true) |> arm_keep_nick_tick(0)

      true ->
        Map.put(state, :keep_nick, true)
    end
  end

  # #676 h14 — release the advisory EventRouter parked at 001.
  #
  # Called from BOTH failure terminals. `advance_ghost/2` is the obvious
  # one; `handle_info(:ghost_timeout, ...)` clears the FSM on its own and is
  # the likeliest failure in the field — NickServ simply never answers. A
  # release wired to only one of them is silent exactly when the underscore
  # is most likely to be permanent, which is the accident #676 exists to
  # prevent.
  defp release_nick_fallback(%{parked_nick_fallback: nil} = state), do: state

  defp release_nick_fallback(%{parked_nick_fallback: {:persist, kind, attrs}} = state) do
    # Stamped at the terminal, not at 001. The row records that the fallback
    # is now PERMANENT, which is decided here; a connect-time stamp would
    # also sort it above the recovery's own $server chatter on reload while
    # a live client had appended it below.
    fresh = Map.put(attrs, :server_time, System.system_time(:millisecond))
    apply_effects([{:persist, kind, fresh}], %{state | parked_nick_fallback: nil})
  end

  # Sub-machine lines (ghost AND recover) bypass `handle_call({:send_privmsg,
  # ...})`, so they reach the wire through the #1394 door, which runs
  # NSInterceptor over each one it wrote and stages `pending_auth` on capture. This is
  # what keeps the +r MODE rendezvous (Task 15) firing for the `IDENTIFY`
  # RecoverIdentity emits — same one-feature-one-code-path discipline as the
  # #189 built-in IDENTIFY at 001 (routed through the same choke point by
  # `run_perform_and_identify/2`), which is also the identify a GhostRecovery
  # ends in: held at the drifted 001, released by the `NICK` echo. A dead
  # socket mid-recovery is survivable: the next reconnect retries GHOST +
  # IDENTIFY from scratch, and the staging that already happened is discarded
  # on terminate/2.
  # #1390 slice 6 — the sub-machines' `lines` travel on the ONE effect grammar
  # now. This is an adapter, not a second interpreter: it maps them onto
  # `{:reply, _, _}` and hands the list to `apply_effects/2`, which owns the
  # door. `origin` is a parameter because the hard-coded `:ghost_recovery` it
  # replaces named the ghost FSM for RecoverIdentity's two call sites too —
  # the drop warning accused the wrong machine.
  @spec emit_reply_lines(t(), [String.t()], EventRouter.origin()) :: t()
  defp emit_reply_lines(state, lines, origin) do
    apply_effects(Enum.map(lines, &{:reply, &1, origin}), state)
  end

  # #581 — resolve the PERSISTENT recover target (the registered nick + the
  # NickServ secret) via the plan-injected `recover_source` closure. Session
  # can't statically dep Networks/Visitors (Boundary cycle — Visitors deps
  # Session via Login), so the plan injects the reader (mirroring
  # `visitor_committer`). Reads the LIVE credential each call — NOT the
  # one-shot-cleared `pending_password` — so the
  # action resolves the SAME source as the `recoverable` button gate
  # (`Credential.has_nickserv_secret?/1`); both go through
  # `Credential.recover_secret/1`, so the action can never refuse a session the
  # button offered (review #1). `Map.get` guards the hot-reload window (a proc
  # predating the field): a state-shape change forces a COLD deploy, so in
  # practice the reader is always present — the nil clause is pure defense.
  @spec recover_source(t()) :: {:ok, {String.t(), String.t()}} | {:error, :nothing_to_recover}
  defp recover_source(state) do
    case Map.get(state, :deps, %Deps{}).recover_source do
      fun when is_function(fun, 0) -> fun.()
      _ -> {:error, :nothing_to_recover}
    end
  end

  # #581 — drive the RecoverIdentity FSM one input. Sibling to
  # `advance_ghost/2`, but returns the STATE (not `{:noreply, _}`) so it
  # composes from BOTH the numeric-feed `handle_info` clauses AND the
  # `apply_effects` (+r) / `delegate` (nick_ok) hooks. Broadcasts the
  # transition's progress step(s) on the user topic (A1); on entry to
  # `:awaiting_verb_settle` arms the post-verb settle tick; on a terminal
  # phase cancels both timers (nil-safe), broadcasts the terminal
  # `recover_result`, and clears the recover fields.
  @spec advance_recover(t(), RecoverIdentity.input()) :: t()
  defp advance_recover(state, input) do
    old_phase = state.recover_identity.phase
    {_, next, lines} = RecoverIdentity.step(state.recover_identity, input)

    state =
      state
      |> emit_reply_lines(lines, :recover_identity)
      |> broadcast_recover_events(old_phase, next)

    case next.phase do
      terminal when terminal in [:succeeded, :failed] ->
        :ok = cancel_and_drain(state.recover_timer, :recover_timeout)
        :ok = cancel_and_drain(state.recover_settle_timer, :recover_settle)
        %{state | recover_identity: nil, recover_timer: nil, recover_settle_timer: nil}

      :awaiting_verb_settle ->
        # #623 — the reclaim RETRY re-enters this phase (a 433/437 on the
        # re-NICK). Drain any spent/pending settle timer before re-arming so a
        # retry never double-arms a stale :recover_settle.
        :ok = cancel_and_drain(state.recover_settle_timer, :recover_settle)
        settle = Process.send_after(self(), :recover_settle, @recover_settle_ms)
        %{state | recover_identity: next, recover_settle_timer: settle}

      _ ->
        %{state | recover_identity: next}
    end
  end

  # #581 — broadcast the progress step(s) for a recover transition, plus
  # the terminal `recover_result` when the FSM stops. Presentational +
  # fire-and-forget (like `broadcast_connection_progress/2`): a dead WS
  # consumer must never fail the recovery. Returns state unchanged.
  @spec broadcast_recover_events(t(), RecoverIdentity.phase(), RecoverIdentity.t()) :: t()
  defp broadcast_recover_events(state, old_phase, next) do
    Enum.each(RecoverProgress.steps(old_phase, next), fn {step, status, reason} ->
      _ =
        Broadcaster.to_user(
          state,
          SessionWire.recover_progress(state.network_slug, step, status, reason)
        )
    end)

    # Fire-and-forget: discard the broadcast result (a dead WS consumer
    # must never fail the recovery — hence `_ =`, not a `:ok =` match).
    _ =
      case next.phase do
        :succeeded ->
          Broadcaster.to_user(state, SessionWire.recover_result(state.network_slug, :succeeded, nil))

        :failed ->
          Broadcaster.to_user(
            state,
            SessionWire.recover_result(state.network_slug, :failed, next.reason)
          )

        _ ->
          :ok
      end

    state
  end

  # Build the IRC.Client opts map from the pre-resolved primitive
  # plan. Nick-fallback + Cloak password decryption already happened
  # in `Grappa.Networks.SessionPlan.resolve/1`'s `build_plan/4` — the
  # Server is a pass-through here. Same `Client.opts()` shape
  # contract carried in via A23.
  @spec client_opts(init_opts()) :: Client.opts()
  defp client_opts(opts) do
    %{
      host: opts.host,
      port: opts.port,
      tls: opts.tls,
      # #1677 — the per-server certificate-verification posture, from the same
      # resolved plan row as `tls`. `Map.get` with a `true` default, unlike
      # `opts.tls` above: a live pre-#1677 plan map (hot reload) has no such
      # key, and the safe answer for a missing key is the STRICT one. The
      # crash-loud argument that governs `:tls` runs the other way here —
      # crashing would park a session that should simply keep verifying.
      tls_verify: Map.get(opts, :tls_verify, true),
      source_address: opts.source_address,
      dispatch_to: self(),
      logger_metadata: Log.session_context(opts.subject_label, opts.network_slug),
      nick: opts.nick,
      ident: opts.ident,
      realname: opts.realname,
      sasl_user: opts.sasl_user,
      auth_method: opts.auth_method,
      password: opts.password,
      # GH #1044 — the server `PASS` secret. `Map.get` rather than
      # `opts.server_pass`: a plan map built before this slice (a live process
      # surviving a hot reload, a hand-built test plan) has no such key, and
      # the honest answer for its absence is "no gate secret", which is what
      # every pre-#1044 row meant anyway.
      server_pass: Map.get(opts, :server_pass)
    }
  end

  # ---------------------------------------------------------------------------
  # S4.2 — labeled-response label generation + tracking
  # ---------------------------------------------------------------------------

  # If the upstream has ACK'd `labeled-response`, generates a new label,
  # records the label → origin_window correlation in labels_pending, and
  # returns `{label_string, new_state}`. If the cap is not active or
  # origin_window is nil, returns `{nil, state}` (caller sends without label).
  # Last_command_window is always updated when origin_window is non-nil.
  @spec prepare_label(t(), window_ref() | nil) :: {String.t() | nil, t()}
  defp prepare_label(state, nil) do
    {nil, state}
  end

  defp prepare_label(state, origin_window) when is_map(origin_window) do
    state = %{state | last_command_window: origin_window}

    if MapSet.member?(state.caps_active, "labeled-response") do
      label = generate_label()
      # S10 — prime the label + its sibling stamp, sweeping any label whose
      # labeled reply never arrived (stale > @pending_ttl_ms). last_command_window
      # keeps the RAW window_ref (no stamp) so its `window_ref()` type is intact.
      # `labels_pending_at` read via Map.get / written via Map.put (NOT
      # map-update) so a HOT reload of a pre-S10 process doesn't crash.
      now = System.monotonic_time(:millisecond)
      live_at = sweep_stale(Map.get(state, :labels_pending_at, %{}), now, fn at, _ -> at end)

      labels_pending =
        state.labels_pending |> Map.take(Map.keys(live_at)) |> Map.put(label, origin_window)

      new_state =
        state
        |> Map.put(:labels_pending, labels_pending)
        |> Map.put(:labels_pending_at, Map.put(live_at, label, now))

      {label, new_state}
    else
      {nil, state}
    end
  end

  # Generates a new UUID label string. RFC 4122 UUID v4 via `:crypto` —
  # sufficient uniqueness for in-flight correlation (bounded, short-lived map).
  @spec generate_label() :: String.t()
  defp generate_label, do: Ecto.UUID.generate()

  # issue 2097 — the CAP NEW re-REQ, lifted out of the clause so each refusal
  # reads at a clause head instead of inside a nested condition.
  #
  # Returns `:ok` and never a state: asking does not make a cap active. The
  # cap re-enters `caps_active` only when the upstream ACKs, through the same
  # seam that granted it the first time — so a NAK, a silent drop or a
  # hostile reply all leave us exactly where the DEL left us.
  #
  # First clause is the phase gate (not registered = CAP negotiation may
  # still be open; see the CAP NEW handler for why asking there can kill the
  # session). Second is the empty ask — a NEW that re-advertises only caps we
  # do not track, or already hold, sends nothing at all rather than an empty
  # `CAP REQ :`.
  @spec maybe_re_req_caps(t(), [String.t()]) :: :ok
  defp maybe_re_req_caps(state, _) when not registered(state), do: :ok
  defp maybe_re_req_caps(_, []), do: :ok

  defp maybe_re_req_caps(state, caps) do
    maybe_log_send_failure("cap_re_req", Client.send_line(state.client, AuthFSM.cap_req(caps)))
  end

  # ---------------------------------------------------------------------------
  # S10 — pending-accumulator lazy TTL sweep
  # ---------------------------------------------------------------------------

  # WHOIS/WHO/NAMES/WHOWAS accumulators (and labels_pending) shrink only on
  # the terminator numeric (318/315/366/369-or-406 / the labeled reply). A
  # withheld terminator — a dropped line or a non-conforming/hostile ircd —
  # would otherwise strand the entry for the always-on process lifetime. This
  # is the same failure mode `in_flight_joins` already guards against, so we
  # reuse its lazy pattern: stamp each entry at prime time with a monotonic
  # ms, and evict entries older than @pending_ttl_ms on the NEXT prime. No
  # separate Process.send_after timer — the sweep is O(map) amortized onto the
  # already-happening prime. 60s ≫ any real terminator latency (even a
  # many-line /WHO on a large channel resolves in seconds), so a legitimate
  # in-flight bundle is never dropped mid-stream.
  @pending_ttl_ms 60_000

  # Drop every `{key, value}` whose `read_stamp.(value, now)` monotonic ms is
  # older than @pending_ttl_ms. Shared "verb" for both stamp-storage shapes:
  # the open-map accumulators stamp in-value (`:__primed_at_ms`), labels_pending
  # stamps in its sibling `labels_pending_at`. `now` is threaded so a
  # (theoretical) unstamped entry defaults to "fresh" rather than being evicted.
  @spec sweep_stale(map(), integer(), (term(), integer() -> integer())) :: map()
  defp sweep_stale(pending, now, read_stamp) when is_map(pending) do
    cutoff = now - @pending_ttl_ms

    pending
    |> Enum.reject(fn {_, v} -> read_stamp.(v, now) < cutoff end)
    |> Map.new()
  end

  # Prime an open-map accumulator (whois/who/names/whowas): sweep stale
  # entries, then insert `value` stamped with the current monotonic ms under
  # the internal `:__primed_at_ms` key. The stamp never reaches the wire — the
  # `*_bundle` builders read the accumulator via explicit `Map.get` field
  # extraction — and dies with the entry on drain (Map.delete of the whole key),
  # so no drain site needs to know about it.
  # #1391 — `Map.put` and not `%{value | __primed_at_ms: now}`: this helper is
  # generic over FIVE keyed accumulators and only `whois_pending` carries a
  # struct so far. The update syntax would raise on the four that are still
  # plain maps without the key. Convert this to the update syntax — which
  # fails loudly on an accumulator that forgot to declare the field — once all
  # five are structs; until then it is the one map-generic seam left.
  @spec prime_pending(%{optional(term()) => map()}, term(), map()) ::
          %{optional(term()) => map()}
  defp prime_pending(pending, key, value) when is_map(pending) and is_map(value) do
    now = System.monotonic_time(:millisecond)

    pending
    |> sweep_stale(now, fn v, default -> Map.get(v, :__primed_at_ms, default) end)
    |> Map.put(key, Map.put(value, :__primed_at_ms, now))
  end

  # ---------------------------------------------------------------------------
  # NumericRouter state builder
  # ---------------------------------------------------------------------------

  # Builds the `NumericRouter.router_state()` view from full Session.Server
  # state. CP13: the router needs `own_nick` (to skip the params[0] echo and
  # exclude self-mentions from query candidates) and `labels_pending` (for
  # labeled-response correlation). It no longer reads `last_command_window`
  # or `open_query_nicks` — the "scan-then-server" fallback is purely
  # syntactic on params. The two correlation sets that follow (#221 WHOIS,
  # #1345 in-flight JOIN) are what keep a stateful numeric off the scan.
  defp build_router_state(state) do
    NumericRouter.new_router_state(
      state.nick,
      state.labels_pending,
      # #221 — derive the in-flight WHOIS target set from whois_pending
      # (keys are already canonical nicks). Lets NumericRouter delegate an
      # unhandled WHOIS-leg numeric to EventRouter's generic pass-through
      # instead of misrouting it to a bogus query window.
      MapSet.new(Map.keys(Map.get(state, :whois_pending, %{}))),
      # #785 — of those, the ones whose bundle already absorbed a 401. The
      # accumulator shape is EventRouter's, so the derivation lives there.
      EventRouter.whois_nosuchnick_absorbed(state),
      # #1345 — the in-flight JOIN keys (already folded by
      # `record_in_flight_join/2`). Lets the router delegate a join-failure
      # numeric ONLY when it correlates, so an uncorrelated one stays
      # visible instead of vanishing into EventRouter's numeric catch-all.
      # Map.get keeps a pre-CP15 hot-reloaded state map safe.
      MapSet.new(Map.keys(Map.get(state, :in_flight_joins, %{}))),
      # #537 — the fold both accumulator reads above must use: the keys
      # were written network-aware, so the lookup has to be too.
      session_casemapping(state)
    )
  end

  # Extracts the integer numeric code from a numeric Message.
  @spec numeric_code(Message.t()) :: 1..999
  defp numeric_code(%Message{command: {:numeric, code}}), do: code

  # Maps a NumericRouter routing decision (non-:delegated branch) to the
  # `channel` field of the persisted `:notice` row. CP13: `{:server, nil}`
  # routes to the synthetic `"$server"` window; `{:channel, c}` and
  # `{:query, n}` route directly to the named target. Mirrors
  # `Grappa.Scrollback.Message.@valid_target?` accept set.
  # #640 — a numeric routing to {:query, target} must land in an EXISTING
  # query window, never MINT one. `NumericRouter` stays a pure SYNTACTIC
  # classifier (CP13): it resolves a nick-shaped param to {:query, target}
  # without knowing whether a window exists. The window-existence POLICY is
  # the server's — it owns window state — so the gate lives here, using the
  # SAME `state.query_window_open?` predicate EventRouter's
  # `open_query_or_server/2` uses for the identical "route to the window iff
  # already open, else $server; never auto-open" decision. #546 widened that
  # helper's caller set (every NOTICE sender, not just services); the
  # decision it encodes — and this numeric gate's reuse of it — is unchanged.
  #
  # The concrete bug: a 401 ERR_NOSUCHNICK from a /ctcp or /ping to a
  # nonexistent nick scans to {:query, target}; with no window open it used
  # to mint a phantom query window for a nick that does not exist (#640's
  # e2e). The SAME 401 for a nick the operator has an OPEN window with (they
  # /msg'd it — the window was opened by the outbound-DM auto-open) belongs
  # in that window (cp13-s5-msg-ghost-401). The open-window fact splits the
  # two. {:channel, _} and {:server, nil} pass through untouched.
  @spec resolve_numeric_query_window(
          {:channel, String.t()} | {:query, String.t()} | {:server, nil},
          t()
        ) :: {:channel, String.t()} | {:query, String.t()} | {:server, nil}
  defp resolve_numeric_query_window({:query, target}, state) when is_binary(target) do
    open? = Map.get(state, :deps, %Deps{}).query_window_open?

    if open?.(state.subject, state.network_id, target),
      do: {:query, target},
      else: {:server, nil}
  end

  defp resolve_numeric_query_window(routing, _), do: routing

  @spec routing_to_channel({:channel, String.t()} | {:query, String.t()} | {:server, nil}) ::
          String.t()
  defp routing_to_channel({:channel, c}) when is_binary(c), do: c
  defp routing_to_channel({:query, n}) when is_binary(n), do: n
  defp routing_to_channel({:server, nil}), do: "$server"

  # The body of the generic numeric `handle_info/2` clause (the CP13 comment
  # above it describes it), named so the keepnick refusal path (issue 2656)
  # routes a refusal it does not swallow through the very same door rather
  # than a copy of it.
  @spec route_numeric(Message.t(), t()) :: {:noreply, t()}
  defp route_numeric(msg, state) do
    state = maybe_release_autojoin_on_401(state, msg)
    router_state = build_router_state(state)

    case NumericRouter.route(msg, router_state) do
      :delegated ->
        # Delegated: existing handlers own this numeric via EventRouter.
        delegate(msg, state)

      routing ->
        # Consume label if matched (keeps labels_pending bounded). S10 —
        # drop the sibling stamp in lockstep so the two maps never diverge.
        # `labels_pending_at` is a NEW field: read via Map.get / written via
        # Map.put (NOT map-update syntax) so a HOT reload of a pre-S10 process
        # — whose state map lacks the key — doesn't KeyError on the next
        # routed numeric. Same defensive contract as awaiting_invite /
        # in_flight_joins.
        label = Message.tag(msg, "label")
        prev_labels_at = Map.get(state, :labels_pending_at, %{})

        {labels_pending, labels_pending_at} =
          if label do
            {Map.delete(state.labels_pending, label), Map.delete(prev_labels_at, label)}
          else
            {state.labels_pending, prev_labels_at}
          end

        state_with_labels =
          state
          |> Map.put(:labels_pending, labels_pending)
          |> Map.put(:labels_pending_at, labels_pending_at)

        numeric_code = numeric_code(msg)
        trailing = List.last(msg.params)
        sender = Message.sender_nick(msg)

        # issue 2497 — read BEFORE the #640 gate below: the nick is absent
        # whether its row lands in the open query or on $server.
        :ok = maybe_no_such_nick(state, numeric_code, routing)

        # #640 — resolve a {:query, target} decision against actual window
        # existence: a numeric lands in an EXISTING conversation or on $server,
        # it never MINTS a query window (see resolve_numeric_query_window/2).
        routing = resolve_numeric_query_window(routing, state)

        # Persist the numeric as a `:notice` row in the routed window —
        # iff the trailing param is a string (defensive: malformed numerics
        # with no trailing text are dropped silently rather than crashing
        # the changeset on body=nil for body-required kind :notice).
        persist_state =
          if is_binary(trailing) do
            channel = routing_to_channel(routing)
            severity = NumericRouter.severity(numeric_code)
            # #424 — `body` is only the TRAILING param, but many numerics carry
            # their payload in the MIDDLE params (STATS: `213 <nick> C <host>
            # <*> <server> <port> <class>` → without this, only the trailing
            # class letter reaches the DB and host/server/port are lost). Keep
            # the full param list in `raw_params`, mirroring EventRouter's
            # `persist_raw_event/3`, so cic can render the whole reply. Fixes
            # the CLASS (every middle-param numeric), not just the STATS example.
            meta = %{numeric: numeric_code, severity: severity, raw_params: msg.params}

            attrs =
              Session.put_subject_id(
                %{
                  network_id: state.network_id,
                  channel: channel,
                  server_time: System.system_time(:millisecond),
                  sender: sender,
                  body: trailing,
                  meta: meta
                },
                state.subject
              )

            apply_effects([{:persist, :notice, attrs}], state_with_labels)
          else
            state_with_labels
          end

        # Also delegate so EventRouter can update state (e.g. 305/306
        # away_confirmed). EventRouter's catch-all returns `[]` for
        # numerics we haven't given dedicated handlers, so this is a
        # no-op for most numerics; the state mutations it owns (e.g.
        # AWAY confirmation) still flow.
        {:cont, next_state, effects} = EventRouter.route(msg, persist_state)
        final_state = effects |> apply_effects(next_state) |> prune_seeded_channels()
        maybe_broadcast_channels_changed(state, final_state, departed_channels(effects, state))
        on_own_nick_change(state, final_state)
        {:noreply, final_state}
    end
  end

  #
  # Channels-list mutation (self-JOIN / self-PART / self-KICK changes the
  # `state.members` keyset) fires a fan-out broadcast on the per-user
  # topic so every connected tab refetches GET /channels and re-subscribes
  # to per-channel WS topics. Direction-agnostic: grow + shrink share the
  # same heartbeat shape; the cause is irrelevant to subscribers, the
  # REST endpoint is the source of truth for the new list.
  @spec delegate(Message.t(), t()) :: {:noreply, t()}
  defp delegate(msg, state) do
    {:cont, derived_state, effects} = EventRouter.route(msg, state)
    next_state = effects |> apply_effects(derived_state) |> prune_seeded_channels()
    maybe_broadcast_channels_changed(state, next_state, departed_channels(effects, state))
    on_own_nick_change(state, next_state)
    # #623 — a self-NICK arrives as a :nick command → this delegate path (never
    # the numeric path). Feed the recover FSM `:nick_observed` when our nick
    # just landed on the credential nick the reclaim leg is chasing.
    # issue 2380 — and send the identify a drifted welcome held, AFTER the
    # recover step so an armed recover is seen and owns the IDENTIFY.
    recovered = maybe_advance_recover_on_nick(state, next_state)
    identified = maybe_identify_on_reclaimed_nick(state, recovered)
    # issue 2656 — last, so keepnick reads the echo after the recover FSM and
    # the held identify have had theirs.
    {:noreply, keep_nick_on_own_nick(msg, state, identified)}
  end

  # CP24 bucket E web/S8: keep `seeded_channels` consistent with
  # `state.members` keys. EventRouter mutates `state.members` for
  # self-PART (`Map.delete(state.members, channel)`) and self-KICK
  # (same), but doesn't know about the bucket-E sentinel set. A
  # post-route intersect drops stale entries — symmetric with the
  # JOIN-time wipe (self-JOIN reseeds `state.members[channel] =
  # %{nick => []}` so the next 366 fires `apply_effects` and re-adds
  # to `seeded_channels`).
  @spec prune_seeded_channels(t()) :: t()
  defp prune_seeded_channels(state) do
    member_keys = MapSet.new(Map.keys(state.members))
    %{state | seeded_channels: MapSet.intersection(state.seeded_channels, member_keys)}
  end

  @spec maybe_broadcast_channels_changed(t(), t(), [String.t()]) :: :ok
  defp maybe_broadcast_channels_changed(prev, next, departed) do
    if channels_keyset(prev) != channels_keyset(next) do
      broadcast_channels_changed(next)
    end

    maybe_persist_last_joined(prev, next, departed)
  end

  # #1385 — the departures this batch of effects carries, folded to the
  # members-map key space. `:parted` is emitted by EventRouter ONLY for
  # ourselves (a peer's PART is a scrollback row and leaves the keyset
  # alone), so it IS the leave set.
  #
  # Issue 2317 — `:kicked` is deliberately NOT a departure. It empties the
  # keyset exactly as a PART does, but the subject did not choose to leave,
  # and the `:kicked` arm of `apply_effects/2` already keeps the window in
  # the sidebar so the operator can retry. Counting it here made the
  # persisted plan contradict that: the next reconnect dropped the channel
  # outright instead of rejoining it (and failing visibly on a ban). No
  # auto-rejoin rides on this — the snapshot is only read at boot.
  #
  # This is deliberately sourced from the EVENTS and not from a diff of the
  # previous and current keyset. A diff reads any keyset that empties as
  # "left everything" — today a drop stops the session instead of clearing
  # the map in place, so the two agree, but the day one does not the diff
  # form deletes the entire snapshot. That is #1385 with a bigger blast
  # radius, and the shape that prevents it costs nothing.
  @spec departed_channels([EventRouter.effect()], t()) :: [String.t()]
  defp departed_channels(effects, state) do
    Enum.flat_map(effects, fn
      {:parted, channel} -> [fold_key(state, channel)]
      _ -> []
    end)
  end

  # CP22 cluster B (channel-client-polish #14, B-restart) — persist the
  # post-mutation channel keyset to the subject's `last_joined_channels`
  # rejoin snapshot whenever membership changed, so a graceful or crash
  # restart rehydrates the right window list. The keyset is the only field
  # that affects rejoin; one Repo write per channels-list mutation (a typical
  # session sees a handful per hour). Failure logged but NOT fatal
  # (`persist_last_joined/5`): the next mutation unions the live keyset back
  # in, and a missing snapshot only forces the next restart to fall back to
  # operator autojoin.
  #
  # #87 (2026-06-26) — SINGLE persister call site, shared with the explicit
  # `handle_cast({:send_part, _})` leave path. Both the organic
  # membership-change path and the eager-PART path converge here, so the
  # snapshot stays consistent regardless of which one fired.
  #
  # #1385 — the WRITE is a merge on the far side (row ∪ keyset − departed),
  # so what travels is the change, not a replacement. `departed` alone is
  # enough to fire it: the eager-PART of a channel we were never live in
  # does not move the keyset, but it IS a leave and must reach the row.
  @spec maybe_persist_last_joined(t(), t(), [String.t()]) :: :ok
  defp maybe_persist_last_joined(prev, next, departed) do
    next_keys = channels_keyset(next)

    if departed != [] or channels_keyset(prev) != next_keys do
      :ok =
        persist_last_joined(
          prev.subject,
          prev.network_id,
          next_keys,
          departed,
          prev.deps.last_joined_persister
        )
    end

    :ok
  end

  @spec channels_keyset(t()) :: [String.t()]
  defp channels_keyset(state), do: state.members |> Map.keys() |> Enum.sort()

  # UX-4 bucket H — `handle_cast({:send_part, _})` calls this directly
  # to force a `channels_changed` broadcast regardless of whether the
  # state.members keyset changed. The eager-PART cleanup may be a no-op
  # (operator PARTed a chan they never joined), but cic's channelsBySlug
  # still needs to refetch — the controller-side autojoin removal already
  # happened, and a stale autojoin entry would leave the row in the
  # sidebar without a refetch trigger. Mirror of the broadcast inside
  # `maybe_broadcast_channels_changed/2` so the wire shape stays single-
  # sourced.
  @spec broadcast_channels_changed(t()) :: :ok
  defp broadcast_channels_changed(state) do
    :ok = Broadcaster.to_user(state, SessionWire.channels_changed())
  end

  # UX-5 bucket BK (2026-05-19) + #459: the `:join_failed` and `:kicked`
  # apply_effects arms and the `handle_cast({:send_part, _})` cast handler
  # each call this when a channel becomes archive-eligible, so cic's
  # `archivedBySlug` cache refreshes without waiting for a manual
  # archive-section toggle. (The `:parted` arm deliberately does NOT — it
  # is the upstream-echo tail of a send_part the cast already broadcast
  # for.) The broadcast shape's single source of truth is
  # `Grappa.Scrollback.Wire.archive_changed_payload/1`. Without this, the operator
  # dismisses a pseudo-row via the Sidebar × and the archive section
  # stays empty until they toggle it open. The cic-side handler is
  # `userTopic.ts`'s `archive_changed` arm — idempotent `loadArchive`
  # refetch, so redundant broadcasts are cheap.
  @spec broadcast_archive_changed(t()) :: :ok
  defp broadcast_archive_changed(state) do
    :ok = Broadcaster.to_user(state, Wire.archive_changed_payload(state.network_slug))
  end

  @spec persist_last_joined(
          Grappa.Session.subject(),
          pos_integer(),
          [String.t()],
          [String.t()],
          Deps.last_joined_persister() | nil
        ) :: :ok
  defp persist_last_joined(_, _, _, _, nil), do: :ok

  defp persist_last_joined(_, _, channels, departed, fun)
       when is_function(fun, 2) do
    case fun.(channels, departed) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("last_joined_channels persist failed",
          reason: inspect(reason)
        )

        :ok
    end
  end

  # On a live-nick change (NICK event, 001 RPL_WELCOME reconciliation), three
  # obligations fire together off the SAME trigger (`prev != next`) so
  # none can drift onto a nick change the others miss:
  #   1. #498 — publish the new nick into this session's SessionRegistry
  #      entry value so `Grappa.Session.current_nick/2` is a cheap ETS
  #      lookup, not a GenServer.call. The badge / `/me` unread seed /
  #      read-cursor settle resolve own_nick through it, so the notify count
  #      follows the rename immediately instead of matching the stale
  #      credential nick forever (the pre-#498 permanent staleness).
  #   2. Broadcast `own_nick_changed` on the user topic — cicchetto's
  #      userTopic handler updates the per-network nick, re-subscribing to
  #      the correct own-nick DM topic (else DMs to the new nick drop).
  #   3. #618 — record it in `SessionLog`. cic learns via (2), but the
  #      OPERATOR surface had nothing: a failed ghost recovery leaves the
  #      session answering to `<nick>_` for its whole life and the log's
  #      last word stayed the `:registered` row. Riding the SAME trigger is
  #      what makes it total — the 433 fallback, the AuthFSM ladder, a
  #      services rename and a deliberate /nick all move `state.nick`, and
  #      none of them is a special case worth its own emit site.
  # Publish BEFORE broadcast so a consumer reacting to the event reads the
  # fresh registry value.
  @spec on_own_nick_change(t(), t()) :: :ok
  defp on_own_nick_change(%{nick: prev_nick}, %{nick: next_nick} = next_state)
       when prev_nick != next_nick do
    :ok =
      publish_live_nick(
        next_state.subject,
        next_state.network_id,
        next_state.nick,
        next_state.subject_label,
        registered(next_state)
      )

    :ok = Broadcaster.to_user(next_state, SessionWire.own_nick_changed(next_state.network_id, next_nick))

    SessionLog.emit(:nick_changed, next_state, old_nick: prev_nick)
  end

  defp on_own_nick_change(_, _), do: :ok

  # #623 — feed the recover FSM `:nick_observed` when our OWN nick just changed
  # to the credential nick the reclaim leg is chasing. This is the sequencing
  # barrier: the FSM withholds the reclaim IDENTIFY until the NICK is provably
  # landed, so a services-side ordering lag can never leave the IDENTIFY under
  # the old (Guest) nick, where sameNick fails and `+r` never arrives. Only
  # fires in `:awaiting_nick`; every other phase — and a non-recover nick change
  # — is a no-op. `Map.get` for #229 hot-reload safety (a proc predating the
  # `:recover_identity` field has no such key). The compare folds both sides
  # (nick KEYs fold, GH #121/#537).
  @spec maybe_advance_recover_on_nick(t(), t()) :: t()
  defp maybe_advance_recover_on_nick(%{nick: prev}, %{nick: next} = state) when prev != next do
    case Map.get(state, :recover_identity) do
      %RecoverIdentity{phase: :awaiting_nick, cred_nick: cred} ->
        if fold_key(state, next) == fold_key(state, cred),
          do: advance_recover(state, :nick_observed),
          else: state

      _ ->
        state
    end
  end

  defp maybe_advance_recover_on_nick(_, state), do: state

  # #498 — mirror `state.nick` into this session's own SessionRegistry entry
  # value. The ONE writer of the cheap live-nick copy: it always writes
  # `state.nick` (a copy, never a parallel computation) and is called at
  # EXACTLY the points `state.nick` is set — `do_init/1` (initial) and
  # `on_own_nick_change/2` (001 reconcile + self-NICK) — plus the 001 itself,
  # so the copy cannot fork from the authoritative nick (the identity-fork bug
  # class #498 fixes).
  #
  # issue 2597 — the value is `{nick, subject_label, registered?}`.
  # `current_nick/2` reads the nick alone and is unchanged: before 001 it
  # still answers the configured seed, which its consumers want as a
  # fallback. `registered?` is false from `do_init/1` until the 001 handler
  # publishes true, and a respawn is a new process back on `do_init/1`, so
  # it can only be true while THIS process holds the nick upstream. That is
  # what `Session.registered_holders/3` keys on: the seed alone would answer
  # "ours" for a nick a session in backoff or a 433 loop does not hold, and
  # somebody else may. The label rides along so that lookup can reach
  # `WSPresence` without a DB read. Runs in the process that OWNS the entry, so
  # `Registry.update_value/3` is a direct ETS write with no message
  # round-trip; on session crash the Registry drops the entry →
  # `current_nick/2` reports `:no_session` → callers fall back to the
  # credential nick. A `:error` return would mean the process is not
  # registered under its own key — an impossible invariant break we let
  # crash rather than silently swallow.
  # Takes the scalars it needs, NOT the whole `state`: passing `t()` handed dialyzer the state's OPAQUE `MapSet`
  # fields (`awaiting_invite`, `caps_active` → `%MapSet{map =>
  # MapSet.internal(_)}`) at the `do_init/1` call site, tripping
  # `call_without_opaque`. The warning was a design signal — the interface
  # was too wide. A narrow scalar interface cannot break opacity.
  @spec publish_live_nick(Grappa.Session.subject(), integer(), String.t(), String.t(), boolean()) :: :ok
  defp publish_live_nick(subject, network_id, nick, label, registered?) do
    {_, _} =
      Registry.update_value(Grappa.SessionRegistry, Session.registry_key(subject, network_id), fn _ ->
        {nick, label, registered?}
      end)

    :ok
  end

  # #336 — `Scrollback.persist_event/1` returns a closed error set
  # (`Scrollback.persist_error()`): an `%Ecto.Changeset{}` on validation
  # failure, or the `:persist_unavailable` atom when the SQLite pool
  # saturated and the row was dropped after bounded retry. Every persist
  # consumer in this module logs and the session CONTINUES — a slow DB
  # degrades scrollback durability, it must never disconnect the user
  # (mirrors the `:reply` effect's fire-and-forget hardening). The
  # pre-#336 handlers assumed a changeset and called `.errors`, which
  # would itself crash the session the instant it received the atom.
  @spec log_persist_failure(Scrollback.persist_error(), keyword()) :: :ok
  defp log_persist_failure(%Ecto.Changeset{} = changeset, metadata) do
    Logger.error(
      "scrollback insert failed — session continues",
      Keyword.put(metadata, :error, inspect(changeset.errors))
    )
  end

  # #1657 — the DROP's census line moved to `Persistor.persist_and_broadcast/3`,
  # the one door every persist passes through, because only two of its five
  # call sites ever reached this clause: the herd's loss count was a floor by
  # construction. This arm stays (and stays a no-op) for two reasons — the atom
  # must still MATCH here or the pre-#336 CaseClauseError this whole helper
  # exists to prevent comes straight back, and a second line per drop would
  # double the census. Nothing diagnostic is lost: `Persistor` derives channel,
  # kind and network from the attrs it is holding, and `numeric` rides
  # `attrs.meta` on the one arm that carries it.
  defp log_persist_failure(:persist_unavailable, _), do: :ok

  # #422 — a just-persisted DM (query-window) content row ensures its
  # server-side query window exists, next to the persist, so a bouncer
  # session with NO browser attached still surfaces the conversation in the
  # active window list (unread) at the next login — not silently in Archive.
  #
  # The window key is `dm_with || channel`, mirroring `list_archive/3`'s
  # `COALESCE(dm_with, channel)` grouping: an inbound PRIVMSG/ACTION to our
  # nick persists at `channel = own_nick, dm_with = peer` (key = peer), while
  # a nick-targeted peer NOTICE is re-keyed at `channel = sender, dm_with =
  # nil` (key = sender) — both resolve to the peer. `Scrollback.dm_eligible?/1`
  # is the SINGLE predicate deciding "is this a query window" (nick-shaped,
  # NOT a channel, NOT `$server`), so services traffic re-keyed to `$server`
  # (#400) mints NO window without re-deriving the carve-out here.
  #
  # `QueryWindows.open/4` is idempotent (ASCII-fold unique index) and
  # broadcasts `query_windows_list` on the user topic — ordered AFTER the
  # row+message broadcast, preserving the #373 "history already landed"
  # barrier. This makes the server the single origin of query-window state:
  # cic's own-nick dm-listener drops its `openQueryWindowState` calls and
  # becomes a pure renderer ("cic NEVER originates state"). A failed open
  # logs + continues (mirrors the persist hardening — a query-window write
  # must never disconnect the user).
  @spec maybe_open_query_window(t(), map()) :: :ok
  defp maybe_open_query_window(state, attrs) do
    window_key = attrs[:dm_with] || attrs[:channel]

    if is_binary(window_key) and Scrollback.dm_eligible?(window_key) do
      case QueryWindows.open(state.subject, state.network_id, window_key, state.subject_label) do
        {:ok, _} ->
          :ok

        {:error, %Ecto.Changeset{} = changeset} ->
          Logger.error(
            "query-window auto-open failed — session continues",
            target: window_key,
            network_id: state.network_id,
            error: inspect(changeset.errors)
          )

        # #523/#518 — a transient SQLITE_BUSY that outlasted the BusyRetry budget
        # on the auto-open write (`QueryWindows.open/4` gained `:db_unavailable`
        # in B1). #590 policy: a background query-window write must NEVER crash
        # the session — log + continue (mirrors the changeset arm's "session
        # continues" contract above), no 503 (this is IRC-driven, no web caller).
        {:error, :db_unavailable} ->
          Logger.warning(
            "query-window auto-open db unavailable — session continues",
            target: window_key,
            network_id: state.network_id
          )
      end
    else
      :ok
    end
  end

  @spec apply_effects([EventRouter.effect()], t()) :: t()
  defp apply_effects([], state), do: state

  # issue 2430 — one inbound E2E line addressed to us. It is never a row:
  # the whole message, once reassembled, goes to the client and nowhere
  # else (see `receive_e2e_fragment/4`). `channel` is nil for a DM, the
  # folded channel name for a channel message (protocol v63).
  defp apply_effects([{:e2e_fragment, from, fragment, channel} | rest], state) do
    apply_effects(rest, receive_e2e_fragment(state, from, fragment, channel))
  end

  defp apply_effects([{:topic_changed, channel, entry} | rest], state) do
    :ok = Broadcaster.to_channel(state, channel, SessionWire.topic_changed(state.network_slug, channel, entry))

    apply_effects(rest, state)
  end

  defp apply_effects([{:channel_modes_changed, channel, entry} | rest], state) do
    :ok =
      Broadcaster.to_channel(
        state,
        channel,
        SessionWire.channel_modes_changed(state.network_slug, channel, entry)
      )

    apply_effects(rest, state)
  end

  # #229 — per-session umode set changed (221 RPL_UMODEIS snapshot OR a
  # self-MODE echo delta, both from EventRouter). Broadcast on Topic.user
  # (umodes are per (subject, network), not per-channel — same carrier as
  # own_nick_changed / isupport_changed). `state.umodes` was already
  # updated by EventRouter (Map.put); this arm just fans out the payload.
  defp apply_effects([{:umode_changed, modes} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.umode_changed(state.network_id, modes))

    apply_effects(rest, state)
  end

  # #249 — per-session SUPPORTED umode set changed (004 RPL_MYINFO parse from
  # EventRouter). Broadcast on Topic.user (umodes are per (subject, network),
  # not per-channel — same carrier as umode_changed / isupport_changed).
  # `state.supported_umodes` was already updated by EventRouter (Map.put); this
  # arm just fans out the payload.
  defp apply_effects([{:supported_umodes_changed, modes} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.supported_umodes_changed(state.network_id, modes))

    apply_effects(rest, state)
  end

  # #247 — one /notify presence report (EventRouter's MONITOR/WATCH
  # clauses). Same Topic.user carrier as umode_changed: presence is per
  # (subject, network), and cic's user-topic dispatch reaches every
  # attached client without a per-channel subscription dance.
  defp apply_effects([{:presence_changed, nick, presence, kind, source} | rest], state) do
    :ok =
      Broadcaster.to_user(
        state,
        SessionWire.presence_changed(
          state.network_id,
          nick,
          presence,
          kind == :initial,
          source,
          DateTime.utc_now()
        )
      )

    # #378 — one effect, two consumers: the wire broadcast above feeds the
    # attached clients' in-app toast, this feeds the OS-level push for the
    # clients that are NOT attached. Both gates (baseline-vs-transition and
    # the two prefs) live in Triggers, per the canonical-gate rule the
    # message path documents — the effect arm must not fork the decision.
    # `source` is a transport detail and does not travel: a notification
    # cannot care whether MONITOR or WATCH carried the report.
    :ok =
      PushTriggers.dispatch_presence(nick, presence, kind, %{
        subject: state.subject,
        subject_label: state.subject_label,
        network_slug: state.network_slug,
        own_nick: state.nick
      })

    apply_effects(rest, state)
  end

  # #247 — upstream watch-list rejection. Typed event on Topic.user;
  # the raw numeric is additionally persisted on $server by the routing
  # matrix (734/512 are NOT delegated).
  defp apply_effects([{:presence_error, reason, detail} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.presence_error(state.network_id, reason, detail))

    apply_effects(rest, state)
  end

  # #247 — 421 ERR_UNKNOWNCOMMAND for a WATCH/MONITOR line we sent
  # (EventRouter's gated 421 clause). The fallback chain of the
  # 005-independent arm: WATCH rejected → re-arm the full DB list via
  # MONITOR; MONITOR rejected too → resolve `:none` and log honestly.
  # Stale/unrelated rejections (mechanism already moved on) are
  # ignored. The raw 421 additionally lands on `$server` via the
  # routing matrix (421 is deny-listed, not delegated) — visible,
  # never silent.
  defp apply_effects([{:presence_command_unknown, cmd} | rest], state) do
    next_state =
      case {cmd, Map.get(state, :presence_mechanism)} do
        {:watch, {:watch, _}} ->
          # S3 (#364) — WATCH is genuinely dead, so record the MONITOR
          # fallback regardless; only the ≤64-row re-arm read is degrade-
          # guarded so a saturated pool can't crash the session. On a DB
          # fault we skip the burst; the nicks re-arm on the next /notify
          # sync or reconnect (which reads the DB again).
          case Grappa.Notify.list_available(state.subject, state.network_id) do
            {:ok, entries} ->
              nicks = Enum.map(entries, & &1.nick)

              Logger.info(
                "presence: WATCH unknown on this ircd — falling back to MONITOR " <>
                  "(#{length(nicks)} watched nicks)"
              )

              send_arm_burst(state, {:monitor, :unlimited}, nicks)

            {:error, :unavailable} ->
              Logger.warning(
                "presence: WATCH unknown on this ircd — falling back to MONITOR, but " <>
                  "watch-list read unavailable; nicks re-arm on next /notify or reconnect"
              )
          end

          Map.put(state, :presence_mechanism, {:monitor, :unlimited})

        {:monitor, {:monitor, _}} ->
          # #1946 — the terminal fallback is ISON, not `:none`. MONITOR and
          # WATCH are optional extensions, so a 421 is a real answer about
          # them; ISON is RFC 1459/2812 mandatory, so there is nothing left to
          # discover and it is used rather than probed. This is the rung that
          # makes /notify work on IRCnet.
          Logger.info("presence: MONITOR also unknown — falling back to ISON polling")

          state
          |> Map.put(:presence_mechanism, :ison)
          |> start_presence_poll()

        {:ison, :ison} ->
          # Unreachable in practice (see the ISON rung of EventRouter's 421
          # clause); named so an ircd that refuses ISON stops polling and says
          # so, instead of sweeping into the void forever.
          Logger.warning(
            "presence: ISON unknown too — no presence mechanism on this ircd; " <>
              "watched nicks stay :unknown until reconnect"
          )

          state
          |> cancel_presence_poll()
          |> Map.put(:presence_mechanism, :none)

        _ ->
          state
      end

    apply_effects(rest, next_state)
  end

  # #215 — the session's services identity flipped (any of the #388 sources:
  # self-MODE echo, 221 snapshot, self-rename strip, inbound `ACCOUNT`, self
  # 330). Emit the `:identified` / `:deidentified` session-lifecycle event.
  defp apply_effects([{:session_identity_changed, transition} | rest], state) do
    event = if transition == :acquired, do: :identified, else: :deidentified
    SessionLog.emit(event, state, [])

    # #388 — fan the NORMALIZED verdict out to cic on Topic.user. This is
    # what the registration + recover launchers gate on; before #388 cic
    # re-derived it from the `umode_changed` letter list, which is a
    # bahamut-only spelling AND is never re-seeded after a page reload.
    # Re-reads `identified?/1` rather than mapping the transition atom so
    # the pushed value and the `GET /networks` cold twin cannot disagree.
    :ok =
      Broadcaster.to_user(
        state,
        SessionWire.session_identity_changed(
          state.network_id,
          IdentityState.identified?(state),
          Map.get(state, :account)
        )
      )

    # On identity acquisition, TWO consumers fire (both gated on
    # `:acquired`, nested under one rebind — Credo VariableRebinding):
    #   #347 — acquisition is the identify-confirmed signal the deferred
    #   `:nickserv_identify` autojoin waits for. Fire the JOINs now
    #   (cancelling the fallback timer) so they land AFTER identify — +R
    #   channels accept and ChanServ ops. No-op for any path that didn't
    #   defer (latch nil): SASL/:none fired on 001.
    #   #581 — acquisition IS the recover FSM's `:r_observed` signal. Reuse
    #   the transition EventRouter already computed instead of re-parsing
    #   the MODE echo; only feed while a recover is armed
    #   (`advance_recover/2` no-ops the FSM off-phase).
    # A `:lost` transition triggers neither.
    #
    # #388 — both consumers now also fire for an identity learned from
    # `ACCOUNT` or a self 330, so the deferred autojoin is released and a
    # recover completes on networks that never emit a registered umode.
    state =
      if transition == :acquired do
        after_autojoin = fire_deferred_autojoin(state, :identified)

        # #229 hot-reload safety — `Map.get`, never `after_autojoin.recover_identity`
        # dot-access: this runs on EVERY +r (not just recover), so a session
        # predating the #581 field (force-hot-reloaded) would KeyError here on
        # the common identify path. Absent key → nil → no armed recover.
        if match?(%RecoverIdentity{}, Map.get(after_autojoin, :recover_identity)),
          do: advance_recover(after_autojoin, :r_observed),
          else: after_autojoin
      else
        state
      end

    apply_effects(rest, state)
  end

  defp apply_effects([{:channel_created, channel, %DateTime{} = dt} | rest], state) do
    :ok = Broadcaster.to_channel(state, channel, SessionWire.channel_created(state.network_slug, channel, dt))

    apply_effects(rest, state)
  end

  # Emitted on 366 RPL_ENDOFNAMES — tells cicchetto that state.members[channel]
  # is now fully populated and any racing GET /members can be re-issued.
  # Without this, a fresh /join lands in the sidebar before bahamut's 353
  # arrives; cicchetto's MembersPane fetch returns an empty list and the
  # one-shot loadedChannels gate prevents a re-fetch until page reload.
  defp apply_effects([{:members_seeded, channel, members_map} | rest], state) do
    # Sort + serialize the same way list_members/3 does — the wire payload
    # is identical to a GET /members snapshot, so the cicchetto seed path
    # is a single signal write with no extra fetch (the race window between
    # WS subscribe and HTTP fetch is what made the old re-fetch design
    # flaky on slow JOIN sequences).
    # M2 — merge in the cached peer gender (nil when never queried/
    # answered, e.g. `show_peer_profiles` off) so `Wire.member/1`'s
    # `:gender` key is populated straight from state, no extra fetch.
    sigils = session_member_sigils(state)

    members =
      members_map
      |> Enum.map(fn {nick, modes} ->
        gender = Map.get(state.peer_profile_cache, fold_key(state, nick), %{})[:gender]
        %{nick: nick, modes: modes, gender: gender}
      end)
      |> Enum.sort_by(&{member_sort_tier(&1.modes, sigils), &1.nick})

    # CP24 bucket E web/S8: mark channel as NAMES-seeded so
    # `list_members/3` discriminates `{:ok, :uninitialized}` (pre-NAMES)
    # from `{:ok, []}` (NAMES emitted empty). Channel keys match
    # `state.members` casing.
    state = %{state | seeded_channels: MapSet.put(state.seeded_channels, channel)}

    :ok =
      Broadcaster.to_channel(
        state,
        channel,
        SessionWire.members_seeded(state.network_slug, channel, members)
      )

    apply_effects(rest, state)
  end

  # #140 — explicit /names roster complete (366 RPL_ENDOFNAMES, gated on
  # a pending /names request). Broadcast the tier-sorted roster on the
  # user-level topic — ephemeral, NOT persisted (mirrors :whois_bundle).
  # cic's `namesModal` keys by network and renders a grouped, dismissable
  # modal. Same mIRC-tier sort + per-member projection as :members_seeded
  # (the authoritative sidebar set) — this is a parallel VIEW, not a
  # second source of truth.
  defp apply_effects([{:names_reply, channel, roster, reply_to} | rest], state) do
    # M2 — same gender merge as :members_seeded/list_members above: one
    # roster shape, one badge source, no parallel view left un-merged.
    sigils = session_member_sigils(state)

    members =
      roster
      |> Enum.map(fn {nick, modes} ->
        gender = Map.get(state.peer_profile_cache, fold_key(state, nick), %{})[:gender]
        %{nick: nick, modes: modes, gender: gender}
      end)
      |> Enum.sort_by(&{member_sort_tier(&1.modes, sigils), &1.nick})

    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.names_reply(state.network_slug, channel, members)
      )

    apply_effects(rest, state)
  end

  # #169 — /who reply drained (315 RPL_ENDOFWHO). Broadcast the parsed
  # per-user roster on the user-level topic — ephemeral, NOT persisted
  # (mirrors :names_reply). cic's `whoModal` keys by network and renders a
  # dismissable per-user table (nick, user@host, server, flags, hops,
  # realname). Wire order is preserved (the server's WHO ordering); the row
  # is a superset of `member` (adds user/host/server/hops/realname/channel),
  # so the sigil-tier sort the names arm applies does not fit — the flat
  # per-user table is shown in arrival order. Projection to the JSON-safe
  # wire shape lives in `SessionWire.who_reply/3`.
  defp apply_effects([{:who_reply, target, users, reply_to} | rest], state) do
    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.who_reply(state.network_slug, target, users)
      )

    apply_effects(rest, state)
  end

  # #127 — /info, /version, /motd reply drained (374 / 351 / 376|422),
  # plus /admin on 259 (#992). The closed set is
  # `Grappa.Session.Wire.server_reply_source/0` — this arm has no
  # catch-all sibling, so a source missing from that set arrives here as
  # a FunctionClauseError that takes the session down.
  # Broadcast the raw reply lines + typed source on the user-level topic —
  # ephemeral, NOT persisted (mirrors :who_reply). cic's serverReplyModal
  # keys by network and renders a dismissable retro modal; it maps `source`
  # to a human title (the server emits no display strings).
  defp apply_effects([{:server_reply, source, lines, reply_to} | rest], state) do
    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.server_reply(state.network_slug, source, lines)
      )

    apply_effects(rest, state)
  end

  # CP15 B1 + cluster #6: own-nick JOIN echo received → window
  # transitions to :joined. Delegates state mutation to
  # `WindowState.set_joined/2` (which clears any prior :failed /
  # :kicked metadata — see that fn's doc) and broadcasts the typed
  # `joined` event on `Topic.user/1` so cic's userTopic.ts dispatcher
  # flips render state without polling. F1 (2026-05-15) moved the
  # broadcast off the per-channel topic to close the
  # subscribe-then-broadcast race documented at
  # `broadcast_window_state/2`.
  defp apply_effects([{:joined, channel} | rest], state) do
    broadcast_window_state(state, SessionWire.joined(state.network_slug, channel))

    # #216: query the channel's current modes at join. ircds do NOT send
    # 324 RPL_CHANNELMODEIS unsolicited on JOIN (unlike the 332/333 topic
    # numerics), so without this the TopicBar mode indicator stays blank
    # until a mid-session MODE change. The bare `MODE #chan` query elicits
    # the 324, which EventRouter folds into channel_modes → broadcast →
    # cic renders modes from the moment of join. Every join path (autojoin,
    # /join, NickServ-driven, invite-rejoin) funnels through this self-JOIN
    # echo arm, so the query covers them all with one call.
    # `maybe_log_send_failure/2` keeps a dead-socket send non-fatal, matching
    # the away/topic send-failure handling — a failed mode query is cosmetic,
    # never a reason to crash the session.
    maybe_log_send_failure(
      "channel_modes_query",
      Client.send_channel_modes(state.client, channel)
    )

    # In-flight-JOIN tracker stays here — it's not part of WindowState
    # (different lifetime: TTL-swept, not state-driven). Stripped on
    # successful echo to keep the failure-numeric correlation map
    # bounded; symmetric with event_router.ex:698 stripping on the
    # failure side. Without this strip an unsolicited late 471/473
    # within the 30s TTL window can correlate against the ghost and
    # corrupt window state from :joined back to :failed (lifecycle
    # review HIGH S1).
    state = %{
      state
      | window_state: WindowState.set_joined(state.window_state, channel),
        in_flight_joins: Map.delete(state.in_flight_joins, Identifier.canonical_target(channel))
    }

    apply_effects(rest, state)
  end

  # CP15 B2 + cluster #6: JOIN failure numeric (471/473/474/475/403/405)
  # correlated against an in-flight JOIN. Three concerns, one arm:
  #   1. State — `WindowState.set_failed/4` records :failed +
  #      reason + numeric in one struct field. Cic projects from
  #      these via the typed broadcast below; the WindowState struct
  #      is the source of truth for any future REST snapshot fetch.
  #   2. Persistence — write a :notice row on the channel scrollback so
  #      the failure shows in window history (and survives reconnect).
  #      `sender = state.nick` matches Identifier.valid_sender? same as
  #      MOTD's BUG2 fix; meta.numeric is the only structured datum cic
  #      needs to render the failure differently from a regular notice.
  #   3. Event broadcast — typed `kind: "join_failed"` payload on the
  #      USER topic (sibling to the B1 `joined` event; F1 moved both off
  #      the per-channel topic — see `broadcast_window_state/2`). Cic
  #      flips the window's render state without polling.
  defp apply_effects([{:join_failed, channel, reason, numeric} | rest], state) do
    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          channel: channel,
          server_time: System.system_time(:millisecond),
          kind: :notice,
          sender: state.nick,
          body: reason,
          meta: %{numeric: numeric}
        },
        state.subject
      )

    # Persist + broadcast the failure notice via the shared Persistor
    # (`push: false` — a never-joined window has no live count to snapshot
    # and the notice is server-authored, not a peer message to notify on).
    # The broadcast makes cic append the notice to the channel scrollback
    # in real time; without it the row exists in the DB but cic only sees
    # it on the NEXT (loadedChannels-gated, non-re-firing)
    # loadInitialScrollback.
    case Persistor.persist_and_broadcast(attrs, state, push: false) do
      {:ok, _} ->
        # UX-5 bucket BK (2026-05-19): the persisted notice qualifies
        # as archive content (`Scrollback.list_archive/3` filters by
        # `active_keyset`; the failed channel was never JOINed so it's
        # absent from the keyset → archive includes it). Gated on
        # `{:ok, _}` so a persist failure doesn't fire a spurious
        # archive_changed (cic would refetch the unchanged archive set).
        broadcast_archive_changed(state)

      {:error, reason} ->
        log_persist_failure(reason, channel: channel, numeric: numeric)
    end

    broadcast_window_state(
      state,
      SessionWire.join_failed(state.network_slug, channel, reason, numeric)
    )

    next =
      maybe_request_chanserv_invite(
        %{state | window_state: WindowState.set_failed(state.window_state, channel, reason, numeric)},
        channel,
        numeric
      )

    apply_effects(rest, next)
  end

  # CP15 B3 + cluster #6: own-PART acked by upstream → window archived.
  # Delegates to `WindowState.set_parted/2` which drops the channel
  # from every sibling map; cic projects "no key + scrollback present"
  # as `:archived`. The :persist :part row that ships alongside is the
  # UI feed-line — there is intentionally NO `kind: "parted"` broadcast
  # (absence is the signal).
  #
  # No `archive_changed` broadcast here (unlike the BK :join_failed /
  # :kicked arms): this arm is the upstream-echo tail of a self-PART that
  # `handle_cast({:send_part, _})` already handled eagerly — that path ran
  # `PartCleanup.cleanup_local` and fired BOTH `channels_changed` AND
  # `archive_changed` (#459) the moment the channel left the active set.
  # Broadcasting again here would double-fire (idempotent on cic but adds
  # noise to e2e specs that count archive rows post-PART). A future
  # non-REST entry point (Phase 6 listener-facade self-PART) that reaches
  # this arm WITHOUT passing through the cast handler will need its own
  # broadcast at its boundary.
  defp apply_effects([{:parted, channel} | rest], state) do
    state = %{state | window_state: WindowState.set_parted(state.window_state, channel)}

    apply_effects(rest, state)
  end

  # #116: ChanServ relayed the invite we requested → re-JOIN keyless.
  # The invite bypasses +i AND +k upstream, so no key is needed even for
  # a +k channel. record_in_flight_join/2 flips the window :failed ->
  # :pending + tracks the in-flight JOIN; the self-JOIN echo then lands
  # :joined. awaiting_invite is left populated (monotonic dedupe).
  defp apply_effects([{:rejoin_invited, channel} | rest], state) do
    _ = Client.send_join(state.client, channel, nil)
    state = record_in_flight_join(state, channel)
    apply_effects(rest, state)
  end

  # #78 / folds #128: an inbound INVITE we did NOT request (not a ChanServ
  # relay of our own gated /join) records the invited channel as a
  # not-joined `:invited` window. Broadcast `window_invited` on `Topic.user/1`
  # (same chicken-and-egg user-topic origination as `window_pending`: cic
  # subscribes to the per-channel topic only AFTER seeing the state). The
  # `:persist :server_event` INVITE row alongside (emitted by EventRouter
  # at `channel = #chan`) keeps the invite in the channel's own history —
  # NO auto-focus.
  #
  # #902 — what cic DRAWS off this changed: the greyed sidebar tab is gone,
  # replaced by a dismissable top banner with a [Join] action. The state
  # itself is unchanged (server-owned, per the CLAUDE.md window-state
  # invariant); only the client projection moved. The `inviter` now rides
  # both the broadcast and the stored state so that banner can name who
  # invited you on a cold subscribe as well as live.
  #
  # Which windows an INVITE may move, and whether one may be opened at all,
  # is `apply_invited/3` below.
  defp apply_effects([{:invited, channel, inviter} | rest], state) do
    apply_effects(rest, apply_invited(state, channel, inviter))
  end

  # issue 2089 — an inbound DCC SEND the parser could read. Nothing has
  # been dialled and nothing stored; `admit_dcc_offer/4` decides whether
  # it is held for the operator or turned away with a reason.
  defp apply_effects([{:dcc_offered, channel, from, offer} | rest], state) do
    apply_effects(rest, admit_dcc_offer(state, channel, from, offer))
  end

  # issue 2089 — an offer the parser already refused (passive DCC, a
  # subcommand we do not implement, a line we could not read). It is
  # REPORTED rather than dropped: the operator watched a transfer not
  # happen, and silence would leave them to conclude grappa is broken.
  defp apply_effects([{:dcc_refused, channel, from, refusal} | rest], state) do
    apply_effects(rest, persist_dcc_report(state, channel, Report.render({:refused, refusal}, from)))
  end

  # CP15 B3 + cluster #6: own-target KICK → window transitions to
  # :kicked. Two concerns, one arm:
  #   1. State — `WindowState.set_kicked/4` records :kicked + by +
  #      reason. The window stays in the active sidebar (greyed) so
  #      the operator can /join to retry; archiving on KICK would
  #      punish the victim.
  #   2. Event broadcast — typed `kind: "kicked"` payload on the USER
  #      topic (F1, like its `joined` / `join_failed` siblings — see
  #      `broadcast_window_state/2`) carrying `by` + `reason` so cic can
  #      render the kick reason banner without parsing the scrollback
  #      row. The :persist :kick row alongside is the audit trail.
  #   3. Issue 2657 — the kick is counted for the loop guard and, when the
  #      credential opted in, one rejoin is armed (`arm_kick_rejoin/3`).
  defp apply_effects([{:kicked, channel, by, reason, key} | rest], state) do
    broadcast_window_state(
      state,
      SessionWire.kicked(state.network_slug, channel, by, reason)
    )

    # UX-5 bucket BK (2026-05-19): symmetric with `:join_failed` above
    # — the kick audit row + accumulated channel scrollback land in the
    # archive once the operator dismisses the pseudo-row via the
    # Sidebar × button. Pre-BK the kick row was already archive-
    # eligible (self-KICK drops the channel from state.members so
    # `Session.list_channels` excludes it), but cic's `archivedBySlug`
    # was stale until manual archive-section toggle.
    broadcast_archive_changed(state)

    state = %{
      state
      | window_state: WindowState.set_kicked(state.window_state, channel, by, reason)
    }

    apply_effects(rest, arm_kick_rejoin(state, channel, key))
  end

  # C2 — WHOIS bundle complete (318 RPL_ENDOFWHOIS). Broadcast the
  # aggregated payload on the user-level topic. Per spec #2: ephemeral
  # — NOT persisted in scrollback. cic's `whoisCard.ts` keys by network
  # and replaces on each new bundle.
  defp apply_effects([{:whois_bundle, target, accum, reply_to} | rest], state) do
    # M3b — synchronous cache-hit path: a peer avatar already cached
    # (from an earlier M2/M3b lazy query on this or a prior WHOIS) is
    # available immediately; the async-fetch-completes-later path is
    # `handle_info({:peer_avatar_ready, ...})` above.
    avatar_url = whois_target_avatar_url(state, target)
    {client_ips, client_last_known_ip} = whois_grappa_client(state, target, accum)

    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.whois_bundle(state.network_slug, target, accum, avatar_url, client_ips, client_last_known_ip)
      )

    apply_effects(rest, state)
  end

  # P-0c — WHOWAS bundle ephemeral. Broadcast on the user-level topic
  # (mirrors :whois_bundle — single-entity historical-user data routed
  # via Topic.user/1 because the wire payload carries its own `network`
  # field). cic dispatches in `userTopic.ts`'s `whowas_bundle` arm into
  # the per-network `whowasCard.ts` store (last-write-wins replacement
  # per network). NOT persisted — operator types /whowas to refresh.
  defp apply_effects([{:whowas_bundle, target, accum, reply_to} | rest], state) do
    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.whowas_bundle(state.network_slug, target, accum)
      )

    apply_effects(rest, state)
  end

  # #376/#1251 — channel LIST-MODE bundle ephemeral. Broadcast on the
  # user-level topic (mirrors :whowas_bundle — the wire payload carries its
  # own `network` + `channel` + `mode` fields). cic dispatches in
  # `userTopic.ts`'s `banlist_bundle` arm into the per-network
  # `banlistCard.ts` store (last-write-wins per network+mode). NOT persisted
  # — the operator re-queries to refresh.
  defp apply_effects([{:list_mode_bundle, channel, mode, accum, reply_to} | rest], state) do
    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.banlist_bundle(state.network_slug, channel, mode, accum)
      )

    apply_effects(rest, state)
  end

  # P-0b — standalone 301 RPL_AWAY ephemeral. Broadcast on the
  # user-level topic (mirrors :whois_bundle); cic's dm-listener routes
  # by `peer:` field and renders inline in the peer's DM window. No
  # server-side dedup / rate-limit: display rate is a UI concern.
  defp apply_effects([{:peer_away, peer, message} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.peer_away(state.network_slug, peer, message))

    apply_effects(rest, state)
  end

  # P-0e + P-0f — 341 RPL_INVITING ephemeral. Broadcast on the
  # USER-level topic (NOT the per-channel topic of the channel invited
  # to). Operators usually invite peers to channels they are NOT in
  # (e.g. `/invite grappa #it-opers` from #bofh) — routing on the
  # target channel's per-topic dropped the broadcast on the floor for
  # everyone except the operator who already happened to be in the
  # target channel. P-0f flips the route to user-topic so the always-
  # subscribed $server window is the canonical surface; the wire
  # payload's `channel` field becomes informational ("→ invited
  # <peer> to <channel>") rather than a routing key. Mirrors the
  # LUSERS routing precedent — ephemerals carrying their own `network`
  # field (and now `channel`) route via Topic.user/1.
  defp apply_effects([{:invite_ack, channel, peer} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.invite_ack(state.network_slug, channel, peer))

    apply_effects(rest, state)
  end

  # P-0d — LUSERS bundle ephemeral. Broadcast on the user-level topic
  # (mirrors `:whois_bundle` — ephemerals carrying their own `network`
  # field route via Topic.user/1). cic dispatches in `userTopic.ts`'s
  # `lusers_bundle` arm into the per-network `lusersBundle.ts` store
  # (last-write-wins replacement). NOT persisted — operator types
  # /lusers to refresh.
  #
  # #1088 — the ONE member of the informational family that keeps the
  # per-user fan-out, and it is a boundary, not an oversight. Every sibling
  # accumulator is created by the REQUEST (`prime_pending` in the `:send_*`
  # handler), which is what lets it carry the requesting connection. This one
  # is created by the REPLY: bahamut emits the same 7-numeric sequence on
  # connect-welcome with nobody having asked, and 251 RPL_LUSERCLIENT resets
  # the accumulator on arrival — so a `reply_to` primed by `/lusers` would
  # either be wiped by its own reply or, if preserved across the reset,
  # survive a never-terminated request and address the NEXT auto-emit to a
  # stale socket. Nothing is lost by leaving it: #248 already gates the card
  # on a consume-once client-local latch set when the operator types
  # `/lusers`, so a bystander client drops this bundle. That latch answers
  # "did anyone ask", the axis this issue does not touch; it happens to
  # answer "did I ask" too. Addressing this bundle would trade a working
  # guarantee for a stale-addressing hazard.
  defp apply_effects([{:lusers_bundle, accum} | rest], state) do
    :ok = Broadcaster.to_user(state, SessionWire.lusers_bundle(state.network_slug, accum))

    apply_effects(rest, state)
  end

  # #238 — LINKS topology bundle ephemeral. Broadcast on the user-level
  # topic (mirrors `:lusers_bundle` — ephemerals carrying their own
  # `network` field route via Topic.user/1). cic dispatches in
  # `userTopic.ts`'s `links_bundle` arm into the per-network `linksModal.ts`
  # store (last-write-wins replacement) and renders the interactive
  # topology map. NOT persisted — operator types /links to refresh.
  defp apply_effects([{:links_bundle, accum, reply_to} | rest], state) do
    :ok =
      Broadcaster.to_requester(
        state,
        reply_to,
        SessionWire.links_bundle(state.network_slug, accum)
      )

    apply_effects(rest, state)
  end

  defp apply_effects([{:persist, kind, attrs} | rest], state) do
    full_attrs = Map.put(attrs, :kind, kind)

    # Persist + broadcast + push via the shared Persistor. `push: true` is
    # the inbound-only obligation, folding BOTH the cluster-B4
    # OS-notification dispatch (self-echo-skipped) and the #267
    # window-counts snapshot behind one flag. Keeping them behind a single
    # opt (vs re-listing them at each call site) is what stops a future
    # post-persist hook from landing on this arm while skipping the
    # outbound / join_failed paths — the exact drift #369 A3 flagged.
    case Persistor.persist_and_broadcast(full_attrs, state, push: true) do
      {:ok, _} ->
        # #422 — ordered AFTER the row/message broadcast so the
        # `query_windows_list` broadcast is a truthful "history already
        # landed" barrier (#373). No-op for non-DM rows (dm_with: nil).
        maybe_open_query_window(state, attrs)

      {:error, reason} ->
        log_persist_failure(reason, command: kind, channel: attrs.channel)
    end

    apply_effects(rest, state)
  end

  # An answer emitted on a STRANGER's command (CTCP VERSION / PING), under
  # a ceiling. Whoever sends the query chooses the rate, and each one costs
  # an outbound frame plus a row in the shared sqlite file — two quantities
  # nothing else on this path bounds, since `RateLimit.TokenBucket` and
  # `RequestBudget` both meter the SUBJECT's own sends at the web edge.
  #
  # Allowed ⇒ expand back into the two ordinary effects, so the line still
  # leaves through the one `{:reply, _, _}` door and the row through the one
  # `{:persist, _, _}` door. Denied ⇒ drop BOTH: the pair travels together
  # precisely so the scrollback can never claim an answer that never went
  # out. Not logged per drop — a log line per dropped query would restore
  # the write amplification the ceiling exists to remove.
  # `Map.get`/`Map.put`, not `state.field`/`%{state | field}`: a process
  # hot-reloaded across this field's introduction has no such key, and the
  # #216 contract is that it answers rather than KeyError-crashes. A fresh
  # (full) budget is the honest default — it has emitted nothing this
  # incarnation can account for.
  defp apply_effects([{:auto_reply, line, persist_eff} | rest], state) do
    now_ms = System.monotonic_time(:millisecond)
    budget = Map.get_lazy(state, :auto_reply_budget, fn -> AutoReplyBudget.new(now_ms) end)

    case AutoReplyBudget.take(budget, now_ms) do
      {:ok, spent} ->
        apply_effects(
          [{:reply, line, :event_router_reply}, persist_eff | rest],
          Map.put(state, :auto_reply_budget, spent)
        )

      {:error, :rate_limited, spent} ->
        apply_effects(rest, Map.put(state, :auto_reply_budget, spent))
    end
  end

  # The one outbound arm. #1394 routed it through the outbound door rather
  # than calling the sender directly — it was the one free-form path that
  # reached the wire without the NickServ sniff — and warned that #1390 was
  # about to move the GhostRecovery/RecoverIdentity lines onto this grammar,
  # two of which are lines the sniff captures: GhostRecovery's
  # `GHOST <nick> <pwd>` and RecoverIdentity's `IDENTIFY <nick> <pwd>`.
  # RecoverIdentity's `RECOVER` and `RELEASE` carry the secret too, but
  # `NSInterceptor` has no verb for them, so they cross this arm uncaptured
  # with or without #1394. Slice 6 made that move: it is safe only because
  # #1394 landed first, and the hole would have opened here with no test
  # turning red in the other order.
  #
  # `origin` rides on the effect because the three producers are no longer
  # distinguishable at this arm; the door reports it on the drop warning.
  #
  # The door THREADS state, so the recursion continues with what the sniff
  # staged; the pre-#1394 arm discarded it, which would have made a capture
  # here invisible even once one was possible.
  #
  # REV-E (H11) still holds through the door: a dead socket does not stop the
  # paired `:persist` effect from running on the next recursion, so the
  # user-visible scrollback row lands either way. The pair arrives as
  # `[{:reply, _, _}, {:persist, _, _}]` in ONE list from two producers: the
  # `:auto_reply` arm above, for the VERSION and PING answers, and EventRouter
  # itself, whose `ctcp_userinfo_reply/3` and `ctcp_avatar_reply/3` emit that
  # pair with `:event_router_reply` directly. EventRouter's two peer-profile
  # queries (`take_userinfo_query_token/4`, `take_avatar_query_token/4`) are a
  # bare `{:reply, _, _}` with no paired row, so REV-E has nothing to keep.
  defp apply_effects([{:reply, line, origin} | rest], state) do
    apply_effects(rest, send_outbound(state, line, origin))
  end

  # S3.4: 305 RPL_UNAWAY / 306 RPL_NOWAWAY confirmed by the upstream.
  # Broadcast `{:event, %{kind: "away_confirmed", state: "present" | "away"}}`
  # on the user-level PubSub topic so cicchetto can update its status display.
  # REV-H H3: the atom→string conversion lives at the Wire boundary
  # (`SessionWire.away_confirmed/2` accepts the `:present | :away` atom
  # directly), mirroring `Scrollback.Wire.to_json/1`'s atom-through
  # `kind` (Jason stringifies at the JSON edge; S14).
  defp apply_effects([{:away_confirmed, away_atom} | rest], state)
       when away_atom in [:present, :away] do
    :ok = Broadcaster.to_user(state, SessionWire.away_confirmed(state.network_slug, away_atom))

    apply_effects(rest, state)
  end

  # Task 15 / #561: NickServ-as-IDP confirmed our pending IDENTIFY by
  # setting +r on our nick. Invoke the opaque `visitor_committer` callback
  # (`Grappa.Visitors.commit_identity/4`, injected by
  # `Grappa.Visitors.SessionPlan` into every visitor plan) so the confirmed
  # password AND the nick held at this +r instant land on the credential
  # (#561 — the identified nick is bound here, NOT on a later voluntary NICK
  # echo). Then clear pending state + cancel the
  # fail-safe timer. The function-reference indirection keeps Session
  # free of a static `Grappa.Visitors` alias — Visitors deps Session
  # via `Visitors.Login`, so a literal alias would close a Boundary
  # cycle. User sessions don't carry a committer; if a {:user, _}
  # somehow staged pending_auth (e.g. operator manually issued
  # NickServ IDENTIFY), the +r is logged and dropped.
  defp apply_effects([{:identity_secret_confirmed, password} | rest], state) do
    # #561 — bind the password AND the nick this +r confirms. Normally
    # that is `state.nick`: bahamut clears +r on a genuine nick change
    # (`m_nick.c:594-602`) and services set it only on `sameNick`, so at
    # ANY +r instant the live nick IS the identified account, never a
    # forced Guest. #581 makes that explicit for the recover path — the
    # sequence IDENTIFYs *for* `cred_nick` (and only lands +r once ON it),
    # so bind that IDENTITY, not whatever nick is worn. The two are equal
    # here by the sameNick rule; binding the target expresses intent and
    # is robust if that invariant ever weakens (binding the worn nick
    # instead of the identity is wrong regardless).
    # #229 hot-reload safety — `Map.get`, never `state.recover_identity`
    # dot-access: `identity_secret_confirmed` fires on EVERY visitor +r (whenever
    # `pending_auth` was staged), so a session predating the #581 field
    # (force-hot-reloaded) would KeyError here on the common identify path.
    # Absent key → nil → the `state.nick` fallback (pre-#581 behaviour).
    bind_nick =
      case Map.get(state, :recover_identity) do
        %RecoverIdentity{cred_nick: cred} when is_binary(cred) -> cred
        _ -> state.nick
      end

    case {state.subject, state.deps.visitor_committer} do
      {{:visitor, visitor_id}, committer} when is_function(committer, 3) ->
        case committer.(visitor_id, password, bind_nick) do
          {:ok, _} ->
            # #561 — log ONLY the primary outcome (the password commit) here.
            # The secondary, best-effort nick bind logs its own honest line
            # inside `commit_identity/4` (success or a folded-nick-collision
            # warning), so this line never over-claims a bind that dropped.
            Logger.info("visitor +r observed → password committed",
              visitor_id: visitor_id
            )

          {:error, reason} ->
            Logger.error("visitor +r observed but commit failed",
              visitor_id: visitor_id,
              reason: inspect(reason)
            )
        end

      {{:visitor, visitor_id}, nil} ->
        Logger.error("visitor +r observed but no committer in plan — drop",
          visitor_id: visitor_id
        )

      {{:user, user_id}, _} ->
        commit_user_registration(user_id, password, state)
    end

    :ok = cancel_and_drain(state.pending_auth_timer, :pending_auth_timeout)

    # Clear BOTH capture slots: the +r transition is consumed once. The
    # register slot (#129) is cleared here too whether it carried the
    # committed secret or lost the register-wins tie to `pending_auth` —
    # except when the #2371 gate refused it: that +r confirmed another
    # account, and the registration staged under the configured nick is
    # still waiting for its own.
    registration_left =
      if user_registration_refused?(state), do: state.pending_registration_secret, else: nil

    apply_effects(rest, %{
      state
      | pending_auth: nil,
        pending_auth_timer: nil,
        pending_registration_secret: registration_left
    })
  end

  # V9 (visitor-parity cluster, 2026-05-15) / #561: EventRouter observed our
  # own NICK self-echo (`old_nick == state.nick`) on a visitor session.
  # Persist the new nick onto the credential via the injected
  # `visitor_nick_persister` callback (mirror of `visitor_committer`).
  # #561 — the persister is ANON-GATED: an IDENTIFIED credential's nick is
  # its login key and is HELD (`{:ok, :held_identified}`), NOT overwritten by
  # a services-forced `GuestNNNNN`; the identified nick is bound at +r via
  # `commit_identity/4`. The `(nick, network_slug)` UNIQUE constraint catches the
  # near-zero-probability concurrent-rename race; controller-boundary
  # `Visitors.nick_held_by_identified?/3` is the fast-path 409 for an
  # identified holder (#828 — an ANON holder does not refuse). User sessions
  # don't carry a persister — their nick lives in `Networks.Credential`,
  # which is operator-driven and rotated via the user-side path
  # documented in `nick_controller.ex`.
  defp apply_effects([{:visitor_nick_changed, new_nick} | rest], state) do
    case {state.subject, state.deps.visitor_nick_persister} do
      {{:visitor, visitor_id}, persister} when is_function(persister, 2) ->
        case persister.(visitor_id, new_nick) do
          {:ok, :held_identified} ->
            # #561 — identified credential: the nick is the login key, held
            # against a services-forced Guest. Bound at +r, not on the echo.
            Logger.info("visitor NICK echoed but credential identified — nick held (#561)",
              visitor_id: visitor_id,
              new_nick: new_nick
            )

          {:ok, _} ->
            Logger.info("visitor NICK echoed → row rotated",
              visitor_id: visitor_id,
              new_nick: new_nick
            )

          {:error, reason} ->
            Logger.error("visitor NICK echoed but row update failed",
              visitor_id: visitor_id,
              new_nick: new_nick,
              reason: inspect(reason)
            )
        end

      {{:visitor, visitor_id}, nil} ->
        Logger.error("visitor NICK echoed but no persister in plan — drop",
          visitor_id: visitor_id
        )

      {{:user, _}, _} ->
        Logger.warning("visitor_nick_changed effect on user session — ignored")
    end

    apply_effects(rest, state)
  end

  # A PEER renamed (EventRouter observed a NICK for a tracked peer). Issue
  # 1365 (ruling relayed from vjt): a nick change MOVES nothing in the DB —
  # the query window, DM history, read cursor and mute all stay at the old
  # nick, and the peer's next message under the new nick opens a new window.
  # Its one write, the issue 2368 row in the old query window, arrives as an
  # ordinary `{:persist, …}` effect; what remains here is in-memory session
  # state, which is not a DB update.
  defp apply_effects([{:peer_nick_renamed, old_nick} | rest], state) do
    # #378 — a rename is not a presence transition. The vacated nick draws a
    # 601/605/731 from the ircd, which classifies as a genuine offline flip
    # and would push "<old> went offline" about someone who is still here;
    # whoever grabs the freed nick next then pushes "<old> is online" about a
    # different human. Demote the entry to `:unknown` and both reports become
    # baselines, which never push.
    apply_effects(rest, reset_presence_for(state, old_nick))
  end

  # An inbound INVITE we did not ask for, applied to the window model.
  #
  # Which windows it may flip is the state table's `blocks_invite` axis
  # (`WindowState.invite_blocked?/2`, issue 2693): `:joined` and `:pending`
  # stay as they are, every other state and an absent window flip to
  # `:invited`. A repeat INVITE while already `:invited` re-affirms the state
  # (idempotent value + broadcast); harmless. The persist row still lands in
  # the skipped cases — an invite-while-joined / invite-while-joining is a
  # legitimate in-channel event.
  @spec apply_invited(t(), String.t(), String.t()) :: t()
  defp apply_invited(state, channel, inviter) do
    if WindowState.invite_blocked?(state.window_state, channel) do
      state
    else
      admit_invited(state, channel, inviter)
    end
  end

  # The ceiling (`WindowState.invite_admissible?/2`) sits HERE, on the arm
  # that opens the window, and not in the router: what it bounds is the pair
  # of permanent map entries plus the cold-subscribe payload rebuilt from
  # them, all of which live on this side. The persist row is deliberately
  # untouched — it lands for the skipped states already, an invite is a real
  # thing that happened, and the archive is where a row whose window is not
  # open is meant to be readable.
  #
  # A refusal is logged per occurrence, like a dropped scrollback row: log
  # volume is bounded by whatever rate the upstream lets a sender INVITE at,
  # rotates, and is the only trace the operator gets that invitations are
  # being turned away.
  #
  # issue 2487 — the OS notification rides the SAME branch as the banner, so
  # an invite pushes only when it opens an `:invited` window: never for a
  # channel already joined or mid-JOIN (`apply_invited/3` returns before
  # reaching here), never for one the ceiling turns away.
  @spec admit_invited(t(), String.t(), String.t()) :: t()
  defp admit_invited(state, channel, inviter) do
    if WindowState.invite_admissible?(state.window_state, channel) do
      broadcast_window_state(
        state,
        SessionWire.window_invited(state.network_slug, channel, inviter)
      )

      :ok = maybe_push_invite(state, channel, inviter)

      %{state | window_state: WindowState.set_invited(state.window_state, channel, inviter)}
    else
      Logger.warning("inbound INVITE opened no window: session at its invited-window ceiling",
        network: state.network_slug,
        channel: channel
      )

      state
    end
  end

  # issue 2487 — read BEFORE `set_invited/3`, so it sees the state the INVITE
  # arrived on. A repeat INVITE to a window still `:invited` re-affirms the
  # banner but pushes nothing: the banner is already up and the push carries
  # nothing it did not. Decline clears the state, so the next invite after it
  # pushes again. The mute and the foreground gate live in Triggers, as for
  # every other class.
  @spec maybe_push_invite(t(), String.t(), String.t()) :: :ok
  defp maybe_push_invite(state, channel, inviter) do
    if WindowState.state_of(state.window_state, channel) == :invited do
      :ok
    else
      PushTriggers.dispatch_invite(channel, inviter, %{
        subject: state.subject,
        subject_label: state.subject_label,
        network_slug: state.network_slug,
        own_nick: state.nick
      })
    end
  end

  # #349 — commit-on-+r for USER sessions, scoped to the REGISTER case. A
  # staged `pending_registration_secret` means this +r confirms a wizard-
  # driven REGISTER, so promote the credential (password + auth_method →
  # :nickserv_identify) via the injected `registration_committer`. A +r with
  # only `pending_auth` staged (e.g. an operator's manual NickServ IDENTIFY)
  # is NOT a registration — leave the credential's auth posture untouched
  # (#124's territory), same drop-and-log as before. Multi-clause so the
  # apply_effects +r arm stays flat.
  #
  # #2371 — and only when the nick holding the new `+r` is the configured
  # one. The staging gate already refused a REGISTER of another nick; this
  # arm refuses a `+r` confirming some OTHER account after a rename, which
  # says nothing about the registration staged under the configured nick.
  defp commit_user_registration(
         user_id,
         password,
         %{
           pending_registration_secret: secret,
           deps: %Deps{registration_committer: committer}
         } = state
       )
       when is_binary(secret) and is_function(committer, 1) do
    if configured_nick?(state, state.nick) do
      run_registration_committer(user_id, committer, password)
    else
      Logger.info(
        "user +r on #{state.nick} is not the configured nick — registration not committed (#2371)",
        user_id: user_id
      )
    end
  end

  defp commit_user_registration(user_id, _, %{pending_registration_secret: secret})
       when is_binary(secret) do
    Logger.error("user +r observed with staged registration but no committer — drop",
      user_id: user_id
    )
  end

  defp commit_user_registration(_, _, _) do
    Logger.warning("identity_secret_confirmed effect on user session — ignored")
  end

  @spec user_registration_refused?(t()) :: boolean()
  defp user_registration_refused?(%{subject: {:user, _}, pending_registration_secret: secret} = state)
       when is_binary(secret),
       do: not configured_nick?(state, state.nick)

  defp user_registration_refused?(_), do: false

  defp run_registration_committer(user_id, committer, password) do
    case committer.(password) do
      {:ok, _} ->
        Logger.info("user +r observed → registration password committed", user_id: user_id)

      {:error, reason} ->
        Logger.error("user +r observed but registration commit failed",
          user_id: user_id,
          reason: inspect(reason)
        )
    end
  end

  # #116: on a 473 (+i) / 475 (+k) failure for a channel in the boot
  # autojoin set that we have NOT already attempted this session, send a
  # ChanServ self-INVITE (`PRIVMSG ChanServ :INVITE #chan`, one arg —
  # chanserv.c:6205/6210) and record the channel as awaiting-invite. The
  # inbound INVITE ChanServ relays on success drives the keyless re-JOIN
  # (EventRouter `:invite` clause → {:rejoin_invited, _}). No access /
  # unregistered chan → ChanServ replies a NOTICE, no INVITE arrives,
  # channel stays :failed (the #113 niche). Manual /join never reaches
  # here for a non-autojoin channel, and a re-JOIN after a PART is one: the
  # PART took the channel out of the set (issue 2721). Map.get/Map.put keep
  # it HOT-safe.
  @chanserv_invitable_numerics [473, 475]
  @spec maybe_request_chanserv_invite(t(), String.t(), pos_integer()) :: t()
  defp maybe_request_chanserv_invite(state, channel, numeric)
       when numeric in @chanserv_invitable_numerics do
    key = Identifier.canonical_target(channel)
    awaiting = Map.get(state, :awaiting_invite, MapSet.new())
    in_autojoin? = key in state.autojoin

    if in_autojoin? and not MapSet.member?(awaiting, key) do
      _ = Client.send_privmsg(state.client, "ChanServ", "INVITE #{channel}")
      Map.put(state, :awaiting_invite, MapSet.put(awaiting, key))
    else
      state
    end
  end

  defp maybe_request_chanserv_invite(state, _, _), do: state

  # #347 / #509 — at 001, either fire the autojoin JOINs now or defer them.
  #
  # An identify is sent async at 001 whenever an effective NickServ secret
  # exists, and the upstream sets the self `+r` umode only AFTER 001/end-of-MOTD,
  # so JOINing on 001 races the identify (+R channels 477-reject; ChanServ won't
  # +o an unidentified user). So whenever an identify is EXPECTED
  # (`identify_expected?/1`), arm the fallback timer and defer: the JOINs fire
  # on the EARLIER of the +r self-MODE echo
  # (`fire_deferred_autojoin/1` via `:session_identity_changed, :acquired`) or
  # the `:autojoin_defer` timeout — no NickServ NOTICE-text parsing.
  #
  # #509 widened the trigger from `auth_method == :nickserv_identify` to "an
  # identify is expected at all", to cover a `:server_pass` credential carrying
  # a dedicated `nickserv_pass`. #124 retired that second secret, so the
  # trigger is back to the single `auth_method` test — and with it the #509
  # KNOWN EDGE (a `nickserv_pass` set on a SASL credential took the defer path
  # for no reason, costing a bounded ~0.5s) is gone by construction: there is
  # no field left to set on the wrong method.
  #
  # Everything else fires immediately: SASL identifies BEFORE 001 (so the 001
  # autojoin already sees +r), and `:none`/`:server_pass`/`:auto` have no
  # identify step to wait on.
  #
  # Issue 2744 — the defer is armed whatever the plan holds, EMPTY included.
  # It is not only where the boot set waits: it is the window every JOIN the
  # door accepts after 001 waits in too (`join_channels/3` holds it while
  # `deferring/1`), for the reason the boot set waits. Issue 2114 already
  # tested the plan rather than `state.autojoin`, so a JOIN queued before 001
  # waited; but a credential with an empty autojoin set is the common one at
  # the REST door — the invite link that connects a network and then joins
  # one channel — and with nothing planned at 001 it armed no defer at all,
  # so its JOIN went straight past the identify. An empty plan's defer costs
  # one timer, and its release logs at `info` (`log_deferred_release/3`).
  #
  # The JOINs held from before 001 start waiting for the `+r` here, so their
  # own, shorter ceiling is armed here too (`arm_held_join_ceiling/2`).
  #
  # There is deliberately no "already +r, skip the defer" shortcut: `state.umodes`
  # is empty until the 221 RPL_UMODEIS reply (queried at 001, lands after), so
  # there is no honest signal to test here.
  @spec maybe_autojoin_or_defer(t()) :: t()
  defp maybe_autojoin_or_defer(state) do
    if identify_expected?(state) do
      # Cancel + drain any prior fallback for the defensive re-welcome case (a
      # second 001 without an intervening crash) so we never leak a stale fire —
      # symmetric with the sibling `:connection_stable` timer armed just above in
      # the numeric-1 handler. The latch already makes an orphaned timer a no-op,
      # but re-arming cleanly keeps the two 001 timers on one pattern.
      :ok = cancel_and_drain(state.autojoin_defer_timer, :autojoin_defer)
      timer = Process.send_after(self(), :autojoin_defer, state.autojoin_defer_ms)
      :ok = arm_held_join_ceiling(state, queued_joins(state))
      %{state | autojoin_defer_timer: timer}
    else
      fire_join_plan(state)
    end
  end

  # GH #347 / #509 / #124 / #1044 — an identify is expected at 001 (so autojoin
  # must wait for the +r echo) whenever an effective NickServ secret exists. It
  # subsumes the "perform list consumed `$nickserv_pass`" case — consumption
  # requires an effective secret, and there is only one source of it.
  #
  # We cannot test `pending_password` itself: `run_perform_and_identify/2` has
  # already cleared it one-shot by the time this runs. #124 could therefore
  # test `auth_method`, which WAS the stable origin of that value while
  # exactly one method staged it. Since #1044 two do, and the method alone no
  # longer answers the question — a `:server_pass` row with no NickServ secret
  # (the common gate-only credential) must NOT defer, or every one of them
  # waits out the fallback window for a `+r` that is never coming. That is the
  # #509 KNOWN EDGE, and reintroducing it by widening the method test is the
  # trap this field exists to avoid.
  #
  # So the stable origin is recorded directly: one boolean, derived at init
  # from the SAME `pending_password_from_opts/1` that stages the secret, so it
  # cannot drift from it.
  #
  # `Map.get/3` rather than `state.nickserv_secret_staged?`, and rather than a
  # second function clause: this is the hot-reload shim the file applies to
  # every new state key (`Map.get(state, :isupport, …)`, `Map.get(state,
  # :umodes, [])`). `Deploy.Preflight` does read this module's `@type t` and
  # its `init/1` map literal (`collect_state_blocks/1`), so a normal deploy
  # adding a key is COLD and every live process gets the key at boot; the
  # shim covers a FORCED hot reload, which a module reload does not follow
  # by rewriting live process state. A second clause expresses the same thing
  # but Dialyzer proves it unreachable FROM THE TYPE (`t()` declares the key
  # required) and reports `pattern_match_cov`, so the shim has to be a lookup
  # rather than a pattern. The default is the pre-#1044 rule, which is exactly
  # what such a session's `pending_password` was staged under.
  @spec identify_expected?(t()) :: boolean()
  defp identify_expected?(state) do
    Map.get(state, :nickserv_secret_staged?, state.auth_method == :nickserv_identify)
  end

  # Single funnel for the three deferred-autojoin triggers (#347, issue 2380):
  # the identity echo, a 401 for NickServ, and the `:autojoin_defer` ceiling.
  # `autojoin_defer_timer` is the one-shot latch — a non-nil ref means the
  # JOINs are still pending, so fire them and clear the latch (cancelling +
  # draining the fallback so it can't double-fire). A nil ref means another
  # trigger already fired the loop; no-op. Guarantees exactly-once JOINs.
  #
  # issue 2380 — every release says which signal fired it and how long the
  # JOINs waited; the silent fallback is why a 29s `+r` took a prod log read to
  # find. The wait is read off the timer itself rather than a stored start
  # stamp: `Process.read_timer/1` answers the time LEFT while the timer is
  # live, and `false` once it has fired, which is exactly the ceiling case.
  # The two unidentified releases are warnings: that is the harm this timer
  # exists to bound.
  @typep defer_release :: :identified | :services_unreachable | :ceiling

  @spec fire_deferred_autojoin(t(), defer_release()) :: t()
  defp fire_deferred_autojoin(%{autojoin_defer_timer: nil} = state, _), do: state

  defp fire_deferred_autojoin(%{autojoin_defer_timer: timer} = state, signal)
       when is_reference(timer) do
    elapsed_ms =
      case Process.read_timer(timer) do
        left when is_integer(left) -> state.autojoin_defer_ms - left
        false -> state.autojoin_defer_ms
      end

    :ok = log_deferred_release(signal, elapsed_ms, join_plan(state))
    :ok = cancel_and_drain(timer, :autojoin_defer)
    fire_join_plan(%{state | autojoin_defer_timer: nil})
  end

  # Issue 2744 — a defer with an empty plan released nothing, so its end is
  # not the harm the two warnings name: it says which signal ended it, at
  # `info`. Before 2744 such a session armed no defer and logged nothing.
  @spec log_deferred_release(defer_release(), non_neg_integer(), [{String.t(), String.t() | nil}]) :: :ok
  defp log_deferred_release(signal, elapsed_ms, []),
    do: Logger.info("+r defer ended with no JOIN waiting: #{signal}", elapsed_ms: elapsed_ms)

  defp log_deferred_release(:identified, elapsed_ms, _),
    do: Logger.info("deferred autojoin released: identity acquired", elapsed_ms: elapsed_ms)

  defp log_deferred_release(:services_unreachable, elapsed_ms, _),
    do:
      Logger.warning(
        "deferred autojoin released unidentified: NickServ unreachable (401)",
        elapsed_ms: elapsed_ms
      )

  defp log_deferred_release(:ceiling, elapsed_ms, _),
    do:
      Logger.warning(
        "deferred autojoin released unidentified: no identity before the ceiling",
        elapsed_ms: elapsed_ms
      )

  # issue 2380 — a 401 ERR_NOSUCHNICK naming NickServ is the structured proof
  # (a numeric, never NOTICE text) that the IDENTIFY went nowhere: services are
  # split or absent, so no `+r` is coming and the ceiling would be a pointless
  # wait. Folded compare, like every nick KEY. Reached from the generic numeric
  # clause only, so a 401 that GhostRecovery consumes (its WHOIS probe) never
  # gets here — a NickServ-less network with a ghost armed waits the ceiling,
  # which is the bounded side to err on.
  @spec maybe_release_autojoin_on_401(t(), Message.t()) :: t()
  defp maybe_release_autojoin_on_401(
         %{autojoin_defer_timer: timer} = state,
         %Message{command: {:numeric, 401}, params: [_, target | _]}
       )
       when is_reference(timer) and is_binary(target) do
    if fold_key(state, target) == fold_key(state, "NickServ"),
      do: fire_deferred_autojoin(state, :services_unreachable),
      else: state
  end

  defp maybe_release_autojoin_on_401(state, _), do: state

  # issue 2497 — a 401 ERR_NOSUCHNICK naming a nick: upstream says the nick
  # is not on the network. The row is the routed path's (#640); this pushes
  # the fact typed on the user topic for the window grappa holds no row for,
  # the encrypted query, which otherwise waits 90 s for keys that cannot
  # come, and it ends our live asking of that nick for an encrypted chat,
  # which would otherwise wait out its 24 h deadline (`E2eRequests.absent/2`).
  # A 401 naming a channel scans to {:channel, _} and is not one; a 401 a
  # WHOIS absorbs never reaches the routed path, and its card says it.
  @spec maybe_no_such_nick(t(), 1..999, NumericRouter.routing_decision()) :: :ok
  defp maybe_no_such_nick(state, 401, {:query, nick}) when is_binary(nick) do
    :ok = Broadcaster.to_user(state, SessionWire.no_such_nick(state.network_slug, nick))
    now = DateTime.utc_now()
    plan = E2eRequests.absent(E2eRequests.for_peer(state.subject, state.network_id, nick), now)

    case E2eRequests.commit(state.subject, state.network_id, plan, now) do
      {:ok, outcome} ->
        announce_e2e_request(state, outcome, now)

      {:error, reason} ->
        Logger.warning("e2e request not ended on 401", sender: nick, reason: reason)
    end
  end

  defp maybe_no_such_nick(_, _, _), do: :ok

  # Fires the join plan: called from the 001 handler for identify-before-001
  # methods and from the deferred triggers for `:nickserv_identify` (#347).
  #
  # issue 2114 widened WHAT it fires from `state.autojoin` to `join_plan/1` —
  # the operator set PLUS the JOINs the door held before 001 (issue 2703: no
  # Client yet, or a socket not yet registered, minus any a later PART
  # cancelled). One loop, because the 20% that differs is the +k key and nothing
  # else: same in-flight tracking, same failure numerics.
  #
  # The queue is emptied BEFORE the loop, not after. A transport error inside
  # the loop means the socket we just registered on is already gone, so this
  # process is going down and an in-memory re-queue would go with it; clearing
  # first also makes a re-entry (a second 001) unable to double-fire the same
  # queued JOIN.
  @spec fire_join_plan(t()) :: t()
  defp fire_join_plan(state),
    do: write_planned_joins(Map.put(state, :queued_joins, []), join_plan(state))

  # Issue 2744 — the JOINs of `held` still waiting go out unidentified. An
  # entry is matched by channel AND key, so a JOIN cancelled by a PART, sent
  # by the plan or superseded by a re-issue with another key is not in the
  # queue any more and its timer does nothing; no ref is kept, as for the kick
  # rejoin. The same JOIN typed twice goes out at the FIRST one's ceiling.
  #
  # A boot channel released here stays in the boot set, so the plan JOINs it
  # again at the `+r`: the retry, identified this time, of a JOIN a +R channel
  # refused. `record_in_flight_join/2` leaves a `:joined` window alone.
  #
  # No `elapsed_ms`: the ceiling is a constant, not a measurement (#1960).
  @spec release_held_joins(t(), [{String.t(), String.t() | nil}]) :: t()
  defp release_held_joins(state, held) do
    case Enum.split_with(queued_joins(state), &(&1 in held)) do
      {[], _} ->
        state

      {due, kept} ->
        Logger.warning(
          "held JOIN released unidentified: no identity within #{held_join_ceiling_ms(state)} ms",
          channel: inspect(Enum.map(due, &elem(&1, 0)))
        )

        write_planned_joins(Map.put(state, :queued_joins, kept), Enum.reverse(due))
    end
  end

  @spec arm_held_join_ceiling(t(), [{String.t(), String.t() | nil}]) :: :ok
  defp arm_held_join_ceiling(_, []), do: :ok

  defp arm_held_join_ceiling(state, held) do
    _ = Process.send_after(self(), {:held_join_ceiling, held}, held_join_ceiling_ms(state))
    :ok
  end

  # `Map.get`: the hot-reload shim of `queued_joins/1`, for the same reason.
  @spec held_join_ceiling_ms(t()) :: pos_integer()
  defp held_join_ceiling_ms(state), do: Map.get(state, :held_join_ceiling_ms, @held_join_ceiling_ms)

  # The JOIN loop — records each JOIN in-flight (CP15 window-state tracking)
  # and tolerates transport loss / invalid names. Single source of truth for
  # "put the planned JOINs on the wire", for the whole plan and for the held
  # part of it the door's ceiling releases early.
  @spec write_planned_joins(t(), [{String.t(), String.t() | nil}]) :: t()
  defp write_planned_joins(state, planned) do
    Enum.reduce(planned, state, fn {channel, key}, acc ->
      case Client.send_join(acc.client, channel, key) do
        :ok ->
          record_in_flight_join(acc, channel)

        {:error, :invalid_line} ->
          Logger.warning("planned JOIN skipped: invalid channel name", channel: inspect(channel))
          acc

        # Transport gone between RPL_WELCOME and this iteration — extremely
        # rare (we just received a 001 numeric ON this socket) but possible if
        # upstream tore the connection down. Skip + log; next reconnect's
        # RPL_WELCOME will re-fire the autojoin half of the plan from scratch.
        # The QUEUED half is not re-queued here, deliberately: see above.
        {:error, reason} ->
          Logger.warning("planned JOIN skipped: transport unavailable",
            channel: inspect(channel),
            reason: inspect(reason)
          )

          acc
      end
    end)
  end

  # issue 2114 — what this registration owes the wire, as `{channel, key}`
  # pairs. Two sources, and they carry different keys by nature:
  #
  #   * `state.autojoin` — the boot set (operator-configured plus the
  #     `last_joined_channels` snapshot, minus what a PART took out since —
  #     issue 2721), ALWAYS keyless. Keys are not
  #     persisted; the operator re-joins a +k channel with `/join #chan key`.
  #     UX-4 bucket F: the explicit nil keeps the wire frame `JOIN #chan\r\n`.
  #   * `queued_joins` — held at the REST door (`hold_for_plan/4`), each carrying the
  #     +k key the caller supplied. A queued entry WINS a
  #     collision with the autojoin set precisely because of that key: the
  #     autojoin copy would frame the same channel keyless and earn a 475.
  #
  # Autojoin first, then the queue oldest-first — the operator's set is the
  # older intent and the order is what an observer reads on the wire.
  @spec join_plan(t()) :: [{String.t(), String.t() | nil}]
  defp join_plan(state) do
    queued = Enum.reverse(queued_joins(state))
    queued_keys = MapSet.new(queued, fn {channel, _} -> fold_key(state, channel) end)

    autojoin =
      state.autojoin
      |> Enum.reject(&MapSet.member?(queued_keys, fold_key(state, &1)))
      |> Enum.map(&{&1, nil})

    autojoin ++ queued
  end

  # The one JOIN verb both the `{:send_join, _, _}` call door and the issue
  # 2657 kick rejoin go through. Same in-flight tracking, same
  # `window_pending` broadcast, same hold until the plan fires, whoever asked. So
  # its log lines name the JOIN and never the door: the kick rejoin drops
  # the reply, and a line saying "send_join call" would file a failed
  # automatic rejoin under a /join nobody typed.
  #
  # Code-review CRIT-1 (bucket C): post-irc/S2 `Client.send_join`
  # returns `{:error, :invalid_line}` for malformed channels. The
  # `Session.send_join/4` facade gates `valid_channel?` per element
  # before the call (CRIT-1 fix), so reaching this clause with a
  # malformed channel requires a caller bypassing the facade. Defensive
  # `{:error, :invalid_line}` arm mirrors the autojoin loop pattern
  # at handle_info({:irc, %Message{command: {:numeric, 1}}}, …) so
  # a future bypass-caller logs + drops instead of MatchError-crashing
  # the Session.
  #
  # UX-4 bucket F: `key` is the optional +k channel key (nil for
  # keyless channels). Client.send_join/3 emits the wire frame in
  # the keyed or keyless shape based on key.
  #
  # #382: `Client.send_join/3`'s list clause frames ONE multi-target JOIN
  # line; on `:ok` we `record_in_flight_join/2` PER channel so EACH
  # window flips to `:pending` and broadcasts `window_pending`.
  @spec join_channels(t(), [String.t()], String.t() | nil) ::
          {:ok | {:error, :invalid_line | :timeout | :not_connected}, t()}
  defp join_channels(state, channels, key) do
    case link_phase(state) do
      :ready -> write_join(state, channels, key)
      phase -> hold_for_plan(state, channels, key, phase)
    end
  end

  # issue 2703, widening issue 2114 — THE JOIN PLAN HAS NOT FIRED. An ircd
  # answers a JOIN from an unregistered client with 451, and nothing here
  # handles 451, so a JOIN written before 001 is lost and the window
  # `record_in_flight_join/2` opened stays `:pending` for good. Three
  # phases put a JOIN here, and this one arm answers all of them:
  #
  #   * no Client yet: `handle_continue({:start_client, _})` defers the spawn
  #     by `Backoff.wait_ms/2`, so a live session answers every REST verb
  #     through the whole delay with nothing to write on. The prod journal on
  #     issue 2114 caught ten JOINs there, 1 ms after
  #     `event=backoff delay_ms=3975` and five seconds before
  #     `event=connected`; the door logged all ten and forgot all ten.
  #   * the socket is up but the 001 has not come: a fresh spawn starts its
  #     Client at once, and the Client writes every line as soon as its
  #     socket exists. A JOIN sent right after the spawn's 204 is always
  #     here: that is what an invite link that connects a network and then
  #     joins one of its channels does.
  #   * registered, inside the #347 +r defer (issue 2744): no 451 here, but
  #     the JOIN would beat the identify for exactly the reason the boot set
  #     waits — a +R channel 477s an unidentified user, and ChanServ does not
  #     op one. Written at once, a JOIN of a boot channel also went out a
  #     second time when the plan fired.
  #
  # So keep them: queue, and let `fire_join_plan/1` put them on the wire at
  # the SAME seam the autojoin set rides (001, or the #347 +r defer). Not a
  # retry timer and not a flush at `:irc_connected`: the first duplicates the
  # backoff ladder, and the second is the 451 this arm exists to avoid.
  # Inside the defer the wait has a ceiling of its own, shorter than the boot
  # set's (`@held_join_ceiling_ms`): armed here for a JOIN that arrives there,
  # and at 001 for one that was already held.
  # `record_in_flight_join/2` opens the window `:pending` exactly as the
  # accepted path does, and the reply is `:ok` (202), because "queued, not
  # yet joined" is what `:pending` already means.
  #
  # The list is validated by `Client.join_line/2` first. The held channels go
  # out one per line, so without it a list the wire refuses as ONE line would
  # slip through before 001 and be refused after it.
  #
  # Issue 2114's `:no_socket` arm is gone with its case. The Client is started
  # once per Session.Server, from `init/1`'s continue, and its EXIT stops this
  # process, so a live session without a Client has not registered yet and
  # takes this arm first. A `:no_socket` past the 001 would mean a state
  # nothing produces; it gets the generic `not_connected` in `write_join/3`,
  # not a queue that would hide it.
  #
  # `info`, not `warning`: a handled, expected state, and prod runs at `:info`
  # so the operator still sees it (#1677's argument for its strict-TLS line).
  # The line names the phase it observed: the issue 2114 journal had to be
  # read against the backoff lines to tell "no Client yet" from "no 001 yet".
  @spec hold_for_plan(t(), [String.t()], String.t() | nil, :no_client | :unregistered | :deferring) ::
          {:ok | {:error, :invalid_line}, t()}
  defp hold_for_plan(state, channels, key, phase) do
    case Client.join_line(channels, key) do
      {:ok, _} ->
        Logger.info("JOIN queued: #{why_plan_unfired(phase)}", channel: inspect(channels))

        state =
          Enum.reduce(channels, state, fn channel, acc ->
            acc |> queue_join(channel, key) |> record_in_flight_join(channel)
          end)

        if phase == :deferring, do: :ok = arm_held_join_ceiling(state, Enum.map(channels, &{&1, key}))

        {:ok, state}

      {:error, :invalid_line} ->
        reject_invalid_join(state, channels)
    end
  end

  @spec why_plan_unfired(:no_client | :unregistered | :deferring) :: String.t()
  defp why_plan_unfired(:no_client), do: "no upstream connection yet"
  defp why_plan_unfired(:unregistered), do: "registration still pending"
  defp why_plan_unfired(:deferring), do: "the join plan waits for the +r"

  @spec write_join(t(), [String.t()], String.t() | nil) ::
          {:ok | {:error, :invalid_line | :timeout | :not_connected}, t()}
  defp write_join(state, channels, key) do
    case Client.send_join(state.client, channels, key) do
      :ok ->
        state = Enum.reduce(channels, state, &record_in_flight_join(&2, &1))
        {:ok, state}

      {:error, :invalid_line} ->
        reject_invalid_join(state, channels)

      # issue 2370 — the Client did not answer in time. Neither branch around
      # this one fits: the JOIN is not refused (the frame waits in the
      # Client's mailbox and may still go out, and its echo opens the window
      # as any JOIN echo does), and the link is not known to be down. So
      # nothing is recorded and the caller reads the same `:timeout` (504) a
      # stuck session would give it.
      {:error, :timeout} = err ->
        Logger.warning("JOIN timed out on the Client — delivery unknown",
          channel: inspect(channels)
        )

        {err, state}

      # Any OTHER transport failure (`:closed`, an `:inet.posix()`, and a
      # `:no_socket` past the 001, which nothing produces): the Client is on
      # its way down and this process with it. An in-memory queue would die
      # before it flushed, and replying `:ok` would be the silent drop issue
      # 2114 is about, told to the caller as success. Surface
      # `{:error, :not_connected}` so FallbackController emits the existing 400
      # `not_connected` body instead of a CaseClauseError 500ing the cic /join.
      {:error, reason} ->
        Logger.warning("JOIN rejected: transport unavailable",
          channel: inspect(channels),
          reason: inspect(reason)
        )

        {{:error, :not_connected}, state}
    end
  end

  @spec reject_invalid_join(t(), [String.t()]) :: {{:error, :invalid_line}, t()}
  defp reject_invalid_join(state, channels) do
    Logger.warning("JOIN rejected: invalid channel name", channel: inspect(channels))
    {{:error, :invalid_line}, state}
  end

  # Issue 2657 — a self-KICK just set `channel` `:kicked`. Count it for the
  # loop guard (always, opt-in or not, so switching the opt-in on during a
  # loop does not start the count over), then arm the one rejoin this kick
  # may have. No timer ref is kept: `handle_info({:kick_rejoin, _, _, _})`
  # re-checks everything it depends on when the delay ends, so nothing ever
  # needs cancelling. `channel` is already the network-folded key —
  # `EventRouter` canonicalises the KICK's channel param at ingress, and the
  # window state above is keyed on the same value.
  @spec arm_kick_rejoin(t(), String.t(), String.t() | nil) :: t()
  defp arm_kick_rejoin(state, channel, key) do
    now_ms = System.monotonic_time(:millisecond)
    {verdict, kicks} = KickRejoin.record_kick(state.kicks, channel, now_ms)

    case {state.kick_rejoin, verdict} do
      {:off, _} ->
        :ok

      {{:on, _}, :stay_out} ->
        Logger.info(
          "kick rejoin: #{length(Map.fetch!(kicks, channel))} self-KICKs within " <>
            "#{div(KickRejoin.window_ms(), 1000)} s reach the limit of #{KickRejoin.kick_limit()} — not rejoining",
          channel: channel
        )

      {{:on, delay_seconds}, :rejoin} ->
        _ = Process.send_after(self(), {:kick_rejoin, channel, key, now_ms}, KickRejoin.delay_ms(delay_seconds))
        :ok
    end

    %{state | kicks: kicks}
  end

  # Issue 2657 — the rejoin fires only if, now that the delay is over, the
  # opt-in is still on, the window is still `:kicked` (a manual `/join`
  # moved it to `:pending`, a × to nothing, a JOIN echo to `:joined`), and
  # this timer belongs to the channel's LATEST kick (kick → manual join →
  # kick inside the delay must not have the first timer cut the second
  # kick's delay short). Every input is state the session already keeps.
  @spec kick_rejoin_due?(t(), String.t(), integer()) :: boolean()
  defp kick_rejoin_due?(state, channel, kicked_at_ms) do
    state.kick_rejoin != :off and
      WindowState.state_of(state.window_state, channel) == :kicked and
      KickRejoin.latest_kick?(state.kicks, channel, kicked_at_ms)
  end

  # issue 2114 / issue 2703 — remember a JOIN held for 001, newest-first.
  # Deduped on the network-folded channel KEY with the newest entry winning,
  # so a re-issued JOIN supersedes its predecessor (a corrected +k key is the
  # case that matters) and the list stays bounded by the number of DISTINCT
  # channels the subject asked for during one registration. No separate cap:
  # that is the same bound `window_state` and `in_flight_joins` already grow
  # under from the same door, so this adds no new unbounded axis.
  @spec queue_join(t(), String.t(), String.t() | nil) :: t()
  defp queue_join(state, channel, key) do
    state = dequeue_join(state, fold_key(state, channel))
    Map.put(state, :queued_joins, [{channel, key} | queued_joins(state)])
  end

  # issue 2703 — forget the held JOIN for one network-folded channel KEY, if
  # there is one. The supersede half of `queue_join/3`, and the whole of what a
  # PART owes the queue. The in-flight entry the hold recorded is left to the
  # lazy TTL sweep, as it is for a PART that overtakes a JOIN already on the
  # wire.
  @spec dequeue_join(t(), String.t()) :: t()
  defp dequeue_join(state, chan_key) do
    kept = Enum.reject(queued_joins(state), fn {c, _} -> fold_key(state, c) == chan_key end)
    Map.put(state, :queued_joins, kept)
  end

  # Issue 2721 — take one network-folded channel KEY out of the boot set.
  # `state.autojoin` is this process's copy of `merge_autojoin(autojoin_channels,
  # last_joined_channels)` as `init/1` read it, and a PART takes the channel out
  # of both columns (`ChannelsController.delete/2`, then the cast's own
  # `maybe_persist_last_joined/3`). Keeping the copy in step is the whole cure:
  # before 001, or inside the #347 +r defer, the plan would otherwise JOIN the
  # channel and the echo would write it back into `last_joined_channels`.
  # It also narrows `maybe_request_chanserv_invite/3`'s gate, deliberately: a
  # re-JOIN after the PART is a manual /join, which #116 leaves at `:failed`.
  # Compared through `fold_key/2`, as `join_plan/1` compares the same entries.
  @spec drop_from_autojoin(t(), String.t()) :: t()
  defp drop_from_autojoin(state, chan_key) do
    %{state | autojoin: Enum.reject(state.autojoin, &(fold_key(state, &1) == chan_key))}
  end

  # `Map.get`, not `state.queued_joins`: the hot-reload shim this file applies
  # to every new state key (`Map.get(state, :isupport, …)`, `Map.get(state,
  # :umodes, [])`). `Deploy.Preflight` reads `@type t` and the `init/1` map
  # literal, so adding the key classified the deploy COLD; the lookup covers
  # a pre-2114 process FORCE-reloaded mid-session, which has no such key.
  @spec queued_joins(t()) :: [{String.t(), String.t() | nil}]
  defp queued_joins(state), do: Map.get(state, :queued_joins, [])

  # One-shot send + clear of the synchronous-login readiness signal
  # (Task 8). Pattern-matches both fields populated to avoid
  # half-state misuse — caller MUST set both opts together.
  @spec maybe_fire_notify(t()) :: t()
  defp maybe_fire_notify(%{notify_pid: pid, notify_ref: ref} = state)
       when is_pid(pid) and is_reference(ref) do
    send(pid, {:session_ready, ref})
    %{state | notify_pid: nil, notify_ref: nil}
  end

  defp maybe_fire_notify(state), do: state

  # CP15 B2: record an outbound JOIN as in-flight, keyed by lowercase
  # channel for case-insensitive correlation against failure-numeric
  # echoes (RFC 2812 §2.2). Both `Session.send_join/4` calls and the
  # 001 RPL_WELCOME autojoin loop call through here so the tracking
  # behavior is identical regardless of who initiated the JOIN.
  # Label is `nil` for now — labeled-response correlation lands later.
  #
  # Lazy O(1)-amortized TTL: every insert sweeps entries older than
  # @in_flight_join_ttl_ms first. Bounds the map under upstream silence
  # without a separate Process.send_after timer.
  #
  # CP17 — also flips the per-channel window state to `:pending` and
  # broadcasts `SessionWire.window_pending/2` on the user-level topic.
  # Single producer for both `{:send_join, _}` call and 001 RPL_WELCOME
  # autojoin paths. Broadcast goes on `Topic.user/1` (NOT per-channel)
  # because cic only subscribes to per-channel after seeing `:pending`
  # — chicken-and-egg if we used the channel topic. cic's userTopic.ts
  # createRoot effect joins `Topic.user/1` from boot, so delivery is
  # guaranteed to every connected tab.
  #
  # Idempotency rule: a JOIN issued for a channel ALREADY in `:joined`
  # is a no-op state transition. Skip the `:pending` mutation + the
  # broadcast in that case so connected cic tabs don't briefly flip
  # from `:joined` back to `:pending` (the visual flicker would
  # mid-render the MembersPane "not joined" fallback). The in-flight
  # entry is still recorded — a downstream failure numeric (e.g. 443
  # ERR_USERONCHANNEL) still needs correlation against the in-flight
  # window. The cic-side subscriber is `setPending`-driven; if the
  # broadcast doesn't fire, no spurious state change reaches cic.
  @in_flight_join_ttl_ms 30_000

  @spec record_in_flight_join(t(), String.t()) :: t()
  defp record_in_flight_join(state, channel) when is_binary(channel) do
    now_ms = System.monotonic_time(:millisecond)
    cutoff = now_ms - @in_flight_join_ttl_ms

    swept =
      state.in_flight_joins
      |> Enum.reject(fn {_, {_, at_ms, _}} -> at_ms < cutoff end)
      |> Map.new()

    # #537 — fold the window KEY network-aware HERE (callers pass RAW from
    # the facade, or the ASCII-canonical autojoin set). The `key` is used
    # for the in_flight_joins map, the window_state, AND the window_pending
    # broadcast (channels have no separate display form — option B), so the
    # self-JOIN echo (EventRouter, network-folded) resolves the SAME key.
    key = fold_key(state, channel)
    entry = {key, now_ms, nil}
    in_flight_joins = Map.put(swept, key, entry)

    case WindowState.state_of(state.window_state, key) do
      :joined ->
        # Idempotent re-JOIN: don't downgrade state + don't broadcast.
        %{state | in_flight_joins: in_flight_joins}

      _ ->
        :ok = Broadcaster.to_user(state, SessionWire.window_pending(state.network_slug, key))

        %{
          state
          | in_flight_joins: in_flight_joins,
            window_state: WindowState.set_pending(state.window_state, key)
        }
    end
  end

  # F1 (visitor-parity-and-nickserv cluster, 2026-05-15): emit the
  # typed window-state terminal events (`joined`, `join_failed`,
  # `kicked`) on `Topic.user/1` (NOT the per-channel topic). Closes
  # a structural Phoenix.PubSub no-replay race documented at
  # `cp15-b6-pending-to-failed-invite-only.spec.ts` flake on
  # 2026-05-15.
  #
  # ## The race (cp15-b6-pending → failed shape, pre-F1)
  #
  #   1. cic POST /join → server.send_join (call) →
  #      `record_in_flight_join/2` broadcasts `window_pending` on
  #      `Topic.user/1`. Cic IS subscribed to user-topic at boot →
  #      `setPending(channelKey)` runs.
  #   2. Cic's `subscribe.ts:533` createEffect on
  #      `windowStateByChannel` fires → `joinChannel(...)` opens an
  #      ASYNC phx.join roundtrip on the per-channel topic.
  #   3. Upstream IRC immediately replies 473. EventRouter emits
  #      `{:join_failed, ch, reason, 473}`. Pre-F1 `apply_effects`
  #      broadcast the typed `join_failed` payload on the per-channel
  #      topic — the SAME topic cic was mid-handshake on. Phoenix
  #      PubSub is no-replay; the broadcast lands before the cic-side
  #      `phx.on("event", ...)` registration.
  #   4. Cic's phx.join completes → handler installed → too late.
  #      `setFailed` never runs. State stays at `:pending`. Sidebar
  #      doesn't show `.sidebar-window-greyed`. Cold-start CI has
  #      higher first-handshake latency → race is wider → flake.
  #
  # The persisted notice scrollback row is recovered via the
  # `applyJoinReply` HTTP refresh path (subscribe.ts:502-509), so
  # the failure body appears in the channel — but the typed
  # state-machine event has no equivalent backfill, hence the
  # `pending → terminal` transition never lands client-side.
  #
  # ## The fix
  #
  # Symmetric with how `window_pending` already uses user-topic for
  # the inverse (origination) edge per CP17 design. The user-topic
  # is joined at cic boot via `userTopic.ts` createRoot effect, so
  # delivery cannot race a subscribe — guaranteed delivery.
  # `userTopic.ts` dispatcher fans out to the same
  # `setJoined/setFailed/setKicked` setters cic already uses for the
  # cold-reconnect snapshot path (per-socket `push/3` from
  # `push_window_state_if_known/4`, NOT a broadcast — survives F1).
  # Per-channel topic remains the carrier for messages, topic, modes,
  # members, read_cursor — events that are ALWAYS post-join-handshake
  # by definition.
  @spec broadcast_window_state(t(), map()) :: :ok
  defp broadcast_window_state(state, payload) do
    :ok = Broadcaster.to_user(state, payload)
  end

  # #100 — presentational connection-progress badge. Broadcasts
  # `connection_progress` on the user topic (same carrier as every other
  # network-scoped Session event; cic has no per-network channel). `state`
  # ∈ `:connecting | :connected`. NOT a `connection_state` DB transition —
  # this is an ephemeral overlay cic mirrors into a "reconnecting…" sidebar
  # badge; the durable state stays `:connected` through a transient
  # reconnect. Fire-and-forget; a broadcast failure telemeters via
  # `broadcast_event/2` and must not disturb the connect path.
  @spec broadcast_connection_progress(t(), :connecting | :connected) :: :ok
  defp broadcast_connection_progress(state, progress) do
    _ = Broadcaster.to_user(state, SessionWire.connection_progress(state.network_slug, progress))

    :ok
  end

  # #1675 — report the UPSTREAM LINK's registration state to the
  # credential row through the plan's injected closure. The durable twin
  # of `broadcast_connection_progress/2` above: that one is an ephemeral
  # overlay with no snapshot (a page load during a failing loop sees
  # nothing until the next backoff tick), this one is the row every REST
  # read and every cold client load goes through.
  #
  # Called INLINE, unlike `credential_failer`'s supervised Task: neither
  # verb behind it stops the session, so there is no `stop_session`
  # deadlock to dodge, and the write is one row on a path that runs at
  # most once per connect attempt.
  #
  # The nested `Map.get` is hot-reload safety on TWO axes, both real: a
  # process spawned before #1390 has no `:deps` key at all, and one
  # spawned before #1675 has a `%Deps{}` struct built without this
  # field. Either would be a KeyError on the connect path — i.e. a live
  # session dropped by a deploy. Absent ⇒ no report, which is exactly
  # the pre-#1675 behaviour.
  @spec report_link_state(t(), {:failing, String.t()} | :registered) :: :ok
  defp report_link_state(state, link_state) do
    case Map.get(Map.get(state, :deps, %Deps{}), :link_state_reporter) do
      reporter when is_function(reporter, 1) ->
        _ = reporter.(link_state)
        :ok

      _ ->
        :ok
    end
  end

  # #1675 — the same failure, in the window the operator is looking at.
  # vjt's three networks failed silently as far as the UI was concerned:
  # the TLS hostname mismatch existed only in the server log, and the
  # `$server` window (created by the spawn, like every other window) sat
  # there looking normal.
  #
  # One row per FAILED ATTEMPT, deliberately unlike the row transition
  # above, which is idempotent. This is a log, and the honest granularity
  # for a log is per attempt — "still refusing, 6 tries later" is the
  # fact an operator needs and a single first-cause line cannot carry.
  # Bounded by the backoff ladder itself (5s doubling to a 5min cap), not
  # by a dedup we would have to keep honest.
  #
  # `:server_event` (event-tier, not content) and the anonymous sender
  # sentinel: nobody said this, and it did not come off the wire —
  # `Message.anonymous_sender/0` is the closed-set value the storage
  # layer already accepts for exactly that.
  @spec persist_link_failure(t(), String.t()) :: t()
  defp persist_link_failure(state, described) do
    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          channel: "$server",
          server_time: System.system_time(:millisecond),
          sender: Message.anonymous_sender(),
          body: "upstream connect failed: " <> described,
          meta: %{link_failure: %{reason: described}}
        },
        state.subject
      )

    apply_effects([{:persist, :server_event, attrs}], state)
  end

  # ---------------------------------------------------------------------------
  # issue 2430 — end-to-end encrypted queries: reassembly in, pacing out
  # ---------------------------------------------------------------------------

  # Expiry first, so the caps count only messages that can still complete.
  # The sender is keyed folded, like every nick KEY, and shown raw.
  #
  # Issue 2577: the client never sees a line, so the session tells it what
  # it would otherwise learn only from the last one. A fragment that opens a
  # message the client may show as arriving (`e2e_arriving?/1`) announces it;
  # one that drops a buffered message, and each message that expires, says
  # it will not arrive. `in_flight/3` is asked BEFORE `put/4`: afterwards an
  # opened message and a dropped one both look like nothing buffered.
  @spec receive_e2e_fragment(t(), String.t(), E2e.Fragment.t(), String.t() | nil) :: t()
  defp receive_e2e_fragment(state, from, fragment, channel) do
    now = System.monotonic_time(:millisecond)
    {live, expired} = E2eReassembly.expire(state.e2e_reassembly, now)
    :ok = Enum.each(expired, &lose_e2e_incoming(state, &1, &1.to))
    key = fold_key(state, from)
    before = E2eReassembly.in_flight(live, key, fragment.msgid)

    case E2eReassembly.put(live, key, fragment, now) do
      {:complete, message, buffer} ->
        deliver_e2e(arm_e2e_reassembly_sweep(%{state | e2e_reassembly: buffer}), from, message, channel)

      {:pending, buffer} ->
        :ok = if before == :error, do: announce_e2e_incoming(state, from, fragment), else: :ok
        arm_e2e_reassembly_sweep(%{state | e2e_reassembly: buffer})

      # Debug, not info: the sender decides how often this fires.
      {:dropped, reason, buffer} ->
        Logger.debug("e2e message dropped", sender: from, reason: reason)
        # A fragment refused before its message was ever buffered took
        # nothing announced with it.
        :ok =
          case before do
            {:ok, dropped} -> lose_e2e_incoming(state, dropped, dropped.to)
            :error -> :ok
          end

        arm_e2e_reassembly_sweep(%{state | e2e_reassembly: buffer})
    end
  end

  # issue 2577 — what a client may show as arriving: a message a person
  # wrote (PKMSG or MSG) that spans more than one line. A one-line message
  # completes the instant it arrives; key material, NACKs and consent are
  # the protocol talking to itself. One rule for the announcement and for
  # every way such a message can then fail to arrive, so a loss is never
  # told of a message that was not announced.
  # Open map: a frame, a message part-way in and a whole one all qualify.
  @spec e2e_arriving?(%{:verb => E2e.verb(), :total => pos_integer(), optional(any()) => any()}) :: boolean()
  defp e2e_arriving?(%{verb: verb, total: total}), do: verb in [:pkmsg, :msg] and total > 1

  @spec announce_e2e_incoming(t(), String.t(), E2e.Fragment.t()) :: :ok
  defp announce_e2e_incoming(state, from, fragment) do
    if e2e_arriving?(fragment) do
      :ok =
        Broadcaster.to_user(
          state,
          SessionWire.e2e_incoming(state.network_slug, from, fragment.from, fragment.to, fragment.msgid)
        )
    else
      :ok
    end
  end

  # `to` is the device the message will not reach: the one its frames named
  # for a message that never came whole, a device whose queue refused it for
  # one that did (`queue_e2e_copy/4`).
  @spec lose_e2e_incoming(t(), E2eReassembly.in_flight() | E2eReassembly.message(), E2e.address()) :: :ok
  defp lose_e2e_incoming(state, message, to) do
    if e2e_arriving?(message) do
      :ok =
        Broadcaster.to_user(state, SessionWire.e2e_incoming_lost(state.network_slug, message.from, to, message.msgid))
    else
      :ok
    end
  end

  # A whole message is queued (`Grappa.E2eInbox`), then pushed with the
  # queue's id: the client acknowledges that id, and one that was not
  # connected fetches the queue when it connects.
  #
  # A message the queue refuses is not pushed either: one path, so a client
  # never holds a message it cannot acknowledge. The refusal is counted per
  # sender and told to the recipient on the next sweep.
  #
  # KEYREQ is never delivered: grappa answers it itself, from the bundles
  # the subject's devices uploaded (`Grappa.E2eKeys`), connected client or
  # not — one path. The answer is REACTIVE in the pacer: what a peer draws
  # from us, ahead of text within its budgets (scaled to the KEYS's cost).
  # Consuming the keys is the LAST step, after every check that can
  # refuse — who may have what (`E2eKeyAnswers.admit/3`), the bank budget
  # against the answer's real cost, and the pacer's room
  # (`E2ePacer.enqueue/7` is pure, so its answer is only committed once the
  # keys are spent) — so a refusal never wastes a one-time key. Every refusal is silent to the peer, who asks again
  # later, and logged at debug: the peer decides how often it fires.
  #
  # Wire v2: the KEYS covers every listed device of the subject
  # (`E2eKeys.answer/3`), goes out from `*` (it describes the user) to the
  # device that asked, and is not started while an earlier KEYS to that
  # nick is still going out: one for several devices outlasts the asker's
  # retry, and a second behind it would only double its cost (O2 (a)).
  @spec deliver_e2e(t(), String.t(), E2eReassembly.message(), String.t() | nil) :: t()
  defp deliver_e2e(state, from, %{verb: :keyreq, from: asker}, _) do
    now = System.monotonic_time(:millisecond)
    key = fold_key(state, from)
    msgid = E2e.new_msgid()

    with :ok <- no_keys_waiting(state, key),
         {:ok, kind} <- E2eKeyAnswers.admit(state.e2e_key_answers, key, now),
         {:ok, payload, bundle_keys} <- E2eKeys.answer(state.subject, state.network_id, kind),
         {:ok, lines} <- e2e_lines(state, from, :keys, msgid, {"*", asker}, payload),
         cost = lines |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
         :ok <- afford_keys(state, cost, now),
         message = %{msgid: msgid, verb: :keys, lane: :reactive, deadline_ms: nil},
         {:ok, releases, lost, pacer, wait} <- pace_e2e(state, from, message, lines, now),
         :ok <- E2eKeys.consume(bundle_keys) do
      answers = E2eKeyAnswers.record(state.e2e_key_answers, key, answered_kind(bundle_keys), cost, now)
      commit_paced(%{state | e2e_key_answers: answers}, releases, lost, pacer, wait)
    else
      # Only the consume answers this, and its delete may have landed all
      # the same (a connection lost after the commit). Count the nick as
      # handed a one-time key, sending nothing: without it every retry of
      # this peer could burn another one.
      {:error, :db_unavailable} ->
        Logger.warning("e2e KEYREQ not answered: database unavailable", sender: from)
        %{state | e2e_key_answers: E2eKeyAnswers.record(state.e2e_key_answers, key, :otk, 0, now)}

      # A KEYS is no Olm message, so the refusal left no gap to keep, and
      # the pacer it hands back is let go.
      {:error, reason, _} ->
        Logger.debug("e2e KEYREQ not answered", sender: from, reason: reason)
        state

      {:error, reason} ->
        Logger.debug("e2e KEYREQ not answered", sender: from, reason: reason)
        state
    end
  end

  # issue 2486 — a consent line moves the subject's request with that peer
  # (`Grappa.E2eRequests`), by its verb alone, and is NEVER queued in
  # `E2eInbox`: the inbox is per-device ciphertext, consent belongs to the
  # subject. A line nobody asked for, a payload outside the rule or a side
  # already full changes nothing and is logged at debug (the sender decides
  # how often that fires); a database that does not answer, at warning.
  # A REQUEST that meets our consent is answered ACCEPT once the row is
  # written (`reply_consent/4`): a row that could not be written answers
  # nothing.
  defp deliver_e2e(state, from, %{verb: verb, from: did, payload: payload}, _)
       when verb in [:request, :accept, :refuse, :cancel] do
    now = DateTime.utc_now()

    case receive_consent(state, from, verb, {did, payload}, now) do
      {:ok, reply, {:drop, reason}} ->
        Logger.debug("e2e #{verb} dropped", sender: from, reason: reason)
        reply_consent(state, from, did, reply)

      {:ok, reply, outcome} ->
        :ok = announce_e2e_request(state, outcome, now)
        reply_consent(state, from, did, reply)

      {:error, :db_unavailable} ->
        Logger.warning("e2e #{verb} dropped: database unavailable", sender: from)
        state

      {:error, reason} ->
        Logger.debug("e2e #{verb} dropped", sender: from, reason: reason)
        state
    end
  end

  # Wire v2: a message goes to the queue of the device its `to` names, or of
  # every listed device on `*` (it then carries a body for each). Each
  # queued copy is pushed with its device; the OS notification goes once
  # per message, however many devices got it.
  #
  # issue 2491: a PKMSG or MSG that reaches no listed device is answered
  # with a NACK (`nack_unreadable/3`), where 2430 dropped it without a
  # word: its device was revoked, the user moved to another server and a
  # new device, or the subject has no identity here at all, and in every
  # case the sender would otherwise trust a message nobody can read. A
  # NACK or a KEYS that reaches nobody is dropped at debug: neither is a
  # message a device failed to read, and two grappas answering each
  # other's NACKs would never stop.
  defp deliver_e2e(state, from, %{verb: verb, to: to} = message, channel) do
    case e2e_recipients(state, to) do
      [] when verb in [:pkmsg, :msg] ->
        :ok = lose_e2e_incoming(state, message, to)
        nack_unreadable(state, from, message)

      [] ->
        Logger.debug("e2e message dropped: no listed device", sender: from, e2e_device: to)
        state

      devices ->
        {state, queued?} = Enum.reduce(devices, {state, false}, &queue_e2e_copy(from, message, &1, &2, channel))
        :ok = if queued?, do: maybe_push_e2e(state, verb, from), else: :ok
        state
    end
  end

  # The NACK speaks for the user, so it goes from `*` (`E2e.addressed?/3`)
  # to the device that wrote (`speak_for_user/5`), with irc-olm's NACK
  # payload naming the message. A refusal is logged at debug (the sender
  # decides how often it fires) and the sender is not told, as with any
  # line it draws past a cap.
  @spec nack_unreadable(t(), String.t(), E2eReassembly.message()) :: t()
  defp nack_unreadable(state, from, %{msgid: ref, from: did, to: to}) do
    case speak_for_user(state, from, :nack, did, Jason.encode!(%{v: 2, ref: ref})) do
      {:ok, state} ->
        Logger.debug("e2e message reached no listed device: answered with a NACK", sender: from, e2e_device: to)
        state

      {:error, reason} ->
        Logger.debug("e2e message reached no listed device: NACK refused", sender: from, reason: reason)
        state
    end
  end

  # issue 2486 R1 (vjt's ruling) — a REQUEST that met our consent is
  # answered ACCEPT by grappa, for the user (`speak_for_user/5`), to the
  # device that asked, with the version alone for payload: grappa holds
  # no master key to hint. The peer hears our consent even if our own
  # REQUEST never reached them. Best effort: the row has already moved,
  # and a refusal is logged at debug (the sender decides how often it
  # fires); the peer asks again, or the client's own ACCEPT closes the gap.
  @spec reply_consent(t(), String.t(), E2e.address(), :accept | :none) :: t()
  defp reply_consent(state, _, _, :none), do: state

  defp reply_consent(state, from, did, :accept) do
    case speak_for_user(state, from, :accept, did, Jason.encode!(%{v: 2})) do
      {:ok, state} ->
        state

      {:error, reason} ->
        Logger.debug("e2e REQUEST not answered ACCEPT", sender: from, reason: reason)
        state
    end
  end

  # One line grappa sends for the user, from `*` (`E2e.addressed?/3`) to
  # the device `did` of `nick`: what a peer drew from us, the NACK of a
  # message no listed device could read (issue 2491) or the ACCEPT that
  # answers a REQUEST we consent to (issue 2486). It is REACTIVE
  # (`E2ePacer.lane/2`). Peers draw it at will, client or no client, and
  # the connection's 128 urgent and reactive lines are shared with the
  # user's own orders: a few nicks writing junk would fill them, and every
  # order the user answers would be refused. So it is queued only while
  # those lines fill under half of that room (`E2ePacer.spare_room?/1`),
  # on top of the 32 lines each peer's REACTIVE lane holds; KEYS answers
  # are bounded for the same reason (`E2eKeyAnswers`). Neither line is an
  # Olm message, so a refusal leaves no gap to keep, and the pacer it hands
  # back is let go.
  #
  # Known wart: a line still waiting when the session ends
  # (`drop_e2e_pending/1`), or one that fails to go out
  # (`send_e2e_releases/2`), is announced like any other drop: an
  # `e2e_send_dropped` for a msgid no client sent. A client ignores a drop
  # it holds no send for.
  @spec speak_for_user(t(), String.t(), :nack | :accept, String.t(), String.t()) ::
          {:ok, t()} | {:error, :no_spare_room | :too_large | :queue_full | :too_late}
  defp speak_for_user(state, nick, verb, did, payload) do
    now = System.monotonic_time(:millisecond)
    msgid = E2e.new_msgid()
    message = %{msgid: msgid, verb: verb, lane: E2ePacer.lane(verb, :text), deadline_ms: nil}

    with :ok <- spare_room(state),
         {:ok, lines} <- e2e_lines(state, nick, verb, msgid, {"*", did}, payload),
         {:ok, releases, lost, pacer, wait} <- pace_e2e(state, nick, message, lines, now) do
      {:ok, commit_paced(state, releases, lost, pacer, wait)}
    else
      {:error, reason, _} -> {:error, reason}
      {:error, _} = refused -> refused
    end
  end

  @spec spare_room(t()) :: :ok | {:error, :no_spare_room}
  defp spare_room(state), do: if(E2ePacer.spare_room?(state.e2e_pacer), do: :ok, else: {:error, :no_spare_room})

  @spec e2e_recipients(t(), E2e.address()) :: [E2eKeys.Device.t()]
  defp e2e_recipients(state, to) do
    listed = E2eKeys.listed_devices(state.subject, state.network_id)
    if to == "*", do: listed, else: Enum.filter(listed, &(&1.did == to))
  end

  # Issue 2577: a device whose queue did not take the message gets no
  # `e2e_message` for it, so it is told the message will not arrive.
  # `channel` is the folded channel the message was sent to, or nil for
  # a DM (protocol v63); it rides the row so the client can show the
  # message in the right channel.
  @spec queue_e2e_copy(String.t(), E2eReassembly.message(), E2eKeys.Device.t(), {t(), boolean()}, String.t() | nil) ::
          {t(), boolean()}
  defp queue_e2e_copy(from, message, device, {state, queued?}, channel) do
    attrs = %{
      sender: from,
      from_did: message.from,
      verb: message.verb,
      msgid: message.msgid,
      payload: message.payload,
      channel: channel
    }

    put = put_e2e_entry(state, device, attrs)
    :ok = if match?({:error, _}, put), do: lose_e2e_incoming(state, message, device.did), else: :ok

    case put do
      {:ok, _} ->
        {state, true}

      # Debug: the sender decides how often a full queue refuses.
      {:error, :inbox_full} ->
        Logger.debug("e2e message not queued: queue full", sender: from, e2e_device: device.did)
        {count_unqueued(state, from, device.did, message.verb), queued?}

      {:error, :db_unavailable} ->
        Logger.warning("e2e message not queued: database unavailable", sender: from, e2e_device: device.did)
        {count_unqueued(state, from, device.did, message.verb), queued?}

      # Revoked or dropped since the list was read: nothing is owed to a
      # device that is no longer there.
      {:error, :removed_device} ->
        Logger.debug("e2e message not queued: device gone", sender: from, e2e_device: device.did)
        {state, queued?}
    end
  end

  # One whole message into `device`'s queue, then pushed to the subject's
  # clients with the queue's id: a peer's (`queue_e2e_copy/4`) and an own
  # copy (`{:copy_e2e, …}`) alike, so the two cannot drift in shape. What a
  # refusal means is the caller's. No changeset refusal is caught, because
  # neither path can produce one. A peer's row carries a sender the router
  # already found to be a nick (`route_e2e`) and a parsed frame. An own
  # copy carries the device, verb and payload `Session.copy_e2e/6` checked,
  # and `state.nick`, which nothing validated (a UID forced on collision, a
  # NICKLEN past 30), so `Entry` does not judge an own row's sender as a
  # nick, only bounds it at a size no ircd's nick reaches. One would be a
  # broken invariant, which should crash.
  @spec put_e2e_entry(t(), E2eKeys.Device.t(), E2eInbox.attrs()) ::
          {:ok, E2eInbox.Entry.t()} | {:error, :inbox_full | :removed_device | :db_unavailable}
  defp put_e2e_entry(state, device, attrs) do
    case E2eInbox.put(device, attrs) do
      {:ok, entry} ->
        :ok = Broadcaster.to_user(state, SessionWire.e2e_message(state.network_slug, device.did, entry))
        {:ok, entry}

      {:error, reason} = refused when reason in [:inbox_full, :removed_device, :db_unavailable] ->
        refused
    end
  end

  # Not while a KEYS to that nick is still going out (O2 (a) above).
  @spec no_keys_waiting(t(), String.t()) :: :ok | {:error, :keys_waiting}
  defp no_keys_waiting(state, key),
    do: if(E2ePacer.waiting?(state.e2e_pacer, key, :keys), do: {:error, :keys_waiting}, else: :ok)

  # The OS notification for a queued message that a person wrote — PKMSG or
  # MSG. Key material and NACKs are the protocol talking to itself. The
  # gates (prefs, mute, a device on screen) live in Triggers, as for the
  # other two trigger classes.
  @spec maybe_push_e2e(t(), E2eInbox.Entry.verb(), String.t()) :: :ok
  defp maybe_push_e2e(state, verb, sender) do
    if E2eInbox.message_verb?(verb) do
      PushTriggers.dispatch_e2e(sender, e2e_push_ctx(state))
    else
      :ok
    end
  end

  # The context the push triggers gate on, for every E2E trigger.
  @spec e2e_push_ctx(t()) :: map()
  defp e2e_push_ctx(state),
    do: %{
      subject: state.subject,
      subject_label: state.subject_label,
      network_slug: state.network_slug,
      own_nick: state.nick
    }

  # issue 2486 — plans and commits what an inbound consent line does, and
  # says whether grappa answers it ACCEPT. The payload rule is the send
  # door's (`E2eRequests.payload?/1`).
  @spec receive_consent(t(), String.t(), E2e.consent_verb(), {E2e.address(), String.t()}, DateTime.t()) ::
          {:ok, :accept | :none, E2eRequests.outcome()} | {:error, :bad_payload | :requests_full | :db_unavailable}
  defp receive_consent(state, from, verb, {did, payload}, now) do
    if E2eRequests.payload?(payload) do
      row = E2eRequests.for_peer(state.subject, state.network_id, from)
      {reply, plan} = E2eRequests.inbound(row, verb, from, {did, payload}, now)
      with {:ok, outcome} <- E2eRequests.commit(state.subject, state.network_id, plan, now), do: {:ok, reply, outcome}
    else
      {:error, :bad_payload}
    end
  end

  # issue 2486 — one consent line the user gives (`user_line/1`,
  # `answer_line/2`), and the row it moves. The pacer takes the line first (pure: nothing is sent and
  # the state is untouched), the row is written next, and only then is the
  # pacer committed and the line released. A refusal at either step leaves
  # no state behind, and a row always matches a line the session took. The
  # lane is the verb's (`E2ePacer.lane/2`, REACTIVE: one short line, ahead
  # of text within the budgets), asked with `:text`, what a client that
  # names no priority gets: no client chooses it. A consent line is no Olm message, so a refusal
  # leaves no gap to keep and the pacer it hands back is let go.
  #
  # A payload of at most 1 KiB fits 64 lines at any sane LINELEN, but a
  # network may advertise any positive one, and one too short to frame a
  # byte answers `:too_large` (an upstream must not crash the session). The
  # pacer's `:too_late` is not listed: a consent line has no deadline.
  #
  # Known wart, as for grappa's own NACK (issue 2491): a line still waiting
  # when the session ends, or one that fails to go out, is announced like
  # any other drop, an `e2e_send_dropped` naming a msgid only an answer's
  # 202 carried. The row stays as written; the user cancels or asks again.
  @typep consent_line :: {{E2e.address(), E2e.address()}, String.t()}

  @spec send_consent(t(), String.t(), E2e.consent_verb(), consent_line(), E2eRequests.plan(), DateTime.t()) ::
          {:ok, String.t(), E2eRequests.outcome(), t()}
          | {:error, :too_large | :rate_limited | :requests_full | :db_unavailable}
  defp send_consent(state, target, verb, {addresses, payload}, plan, now) do
    msgid = E2e.new_msgid()
    message = %{msgid: msgid, verb: verb, lane: E2ePacer.lane(verb, :text), deadline_ms: nil}

    with {:ok, lines} <- e2e_lines(state, target, verb, msgid, addresses, payload),
         {:ok, releases, lost, pacer, wait} <-
           pace_e2e(state, target, message, lines, System.monotonic_time(:millisecond)),
         {:ok, outcome} <- E2eRequests.commit(state.subject, state.network_id, plan, now) do
      state = commit_paced(state, releases, lost, pacer, wait)
      :ok = announce_e2e_request(state, outcome, now)
      {:ok, msgid, outcome, state}
    else
      {:error, :queue_full, _} -> {:error, :rate_limited}
      {:error, reason} when reason in [:too_large, :requests_full, :db_unavailable] -> {:error, reason}
    end
  end

  # issue 2486 — a consent line from one of the subject's devices: to `*`,
  # the peer's user, since the asker does not know the peer's devices.
  @spec user_line({E2e.address(), String.t()}) :: consent_line()
  defp user_line({from, payload}), do: {{from, "*"}, payload}

  # issue 2486 R2 (vjt's ruling) — an answer's line: from the device the
  # client named; or, with none (a REFUSE: cicchetto never creates an
  # identity just to say no), from grappa for the user, `*`, to the device
  # the peer's asking came from (`peer_device`: on an incoming request
  # always a did, since only a device sends a REQUEST), with the version
  # alone for payload.
  @spec answer_line(E2eRequest.t(), {E2e.address(), String.t()} | nil) :: consent_line()
  defp answer_line(%E2eRequest{peer_device: device}, nil), do: {{"*", device}, Jason.encode!(%{v: 2})}
  defp answer_line(_, line), do: user_line(line)

  # issue 2486 — what a dismissal sends: nothing for an answer, an expired
  # request or a lapsed one; a CANCEL for a live request we asked, which
  # needs the device's line and a registered link (issue 2728: the same
  # refusal the gate gives the verbs it covers whole).
  @spec dismiss_e2e_request(
          t(),
          E2eRequest.t(),
          :cancel | :none,
          E2eRequests.plan(),
          {E2e.address(), String.t()} | nil,
          DateTime.t()
        ) ::
          {:ok, t()}
          | {:error,
             :bad_request
             | :not_registered
             | :no_socket
             | :too_large
             | :rate_limited
             | :requests_full
             | :db_unavailable}
  defp dismiss_e2e_request(state, _, :none, plan, _, now) do
    with {:ok, outcome} <- E2eRequests.commit(state.subject, state.network_id, plan, now) do
      :ok = announce_e2e_request(state, outcome, now)
      {:ok, state}
    end
  end

  defp dismiss_e2e_request(_, _, :cancel, _, nil, _), do: {:error, :bad_request}
  defp dismiss_e2e_request(state, _, :cancel, _, _, _) when not registered(state), do: {:error, :not_registered}

  defp dismiss_e2e_request(state, row, :cancel, plan, line, now) do
    with {:ok, _, _, state} <- send_consent(state, row.peer, :cancel, user_line(line), plan, now), do: {:ok, state}
  end

  @spec fetch_e2e_request(t(), integer()) :: {:ok, E2eRequest.t()} | {:error, :not_found}
  defp fetch_e2e_request(state, id) do
    case E2eRequests.get(state.subject, state.network_id, id) do
      %E2eRequest{} = row -> {:ok, row}
      nil -> {:error, :not_found}
    end
  end

  # issue 2486 — every change of a request reaches every device of the
  # account on the user topic. A FRESH incoming request (the user has not
  # been told about it yet) first opens the plaintext query, where its
  # banner lives, so every device has the window; it is pushed like a
  # private message, under the same prefs and mute (a muted nick's request
  # is still stored, as a muted DM is). A refusal opens the query as well:
  # that is where it is shown, and the requester may have closed it during
  # a long wait.
  @spec announce_e2e_request(t(), E2eRequests.outcome(), DateTime.t()) :: :ok
  defp announce_e2e_request(state, {:put, request, fresh?}, now) do
    :ok =
      if fresh? or request.state == :refused, do: maybe_open_query_window(state, %{channel: request.peer}), else: :ok

    :ok = Broadcaster.to_user(state, E2eRequestsWire.request_payload(state.network_slug, request, now))
    if fresh?, do: PushTriggers.dispatch_e2e_request(request.peer, e2e_push_ctx(state)), else: :ok
  end

  defp announce_e2e_request(state, {:delete, request}, _),
    do: :ok = Broadcaster.to_user(state, E2eRequestsWire.gone_payload(state.network_slug, request))

  defp announce_e2e_request(_, {:drop, _}, _), do: :ok

  # issue 2486 — on the inbox sweep's tick: deletes the incoming requests
  # past their deadline and tells every device the banner is gone. An
  # outgoing one past its deadline stays (it reads `expired`, with Riprova)
  # until the user retries or dismisses it.
  @spec sweep_e2e_requests(t()) :: t()
  defp sweep_e2e_requests(state) do
    now = DateTime.utc_now()

    case E2eRequests.expire(state.subject, state.network_id, now) do
      {:ok, lapsed} ->
        Enum.each(lapsed, &announce_e2e_request(state, {:delete, &1}, now))

      {:error, :db_unavailable} ->
        Logger.warning("e2e request sweep skipped: database unavailable")
    end

    state
  end

  # A refused PKMSG or MSG is counted for the recipient's notice, per
  # sender and device. Refused key material and NACKs are not, as when they
  # expire: there was no message to tell anyone about.
  @spec count_unqueued(t(), String.t(), String.t(), E2eInbox.Entry.verb()) :: t()
  defp count_unqueued(state, from, did, verb) do
    if E2eInbox.message_verb?(verb) do
      unqueued =
        Map.update(state.e2e_unqueued, {fold_key(state, from), did}, {from, did, 1}, fn {_, _, n} ->
          {from, did, n + 1}
        end)

      %{state | e2e_unqueued: unqueued}
    else
      state
    end
  end

  # Drops what waited past the queue's TTL, then tells the recipient — and
  # only the recipient — who sent messages a device never read: what
  # expired plus what a queue refused since the last sweep, ONE row per
  # sender and device, in that sender's query window. The row is typed, not
  # text (`meta.e2e_undeliverable` = how many, `meta.e2e_device` = the
  # device's did; no body), so the client words it, and tells its own
  # device from another.
  # The `{:persist, …}` arm opens the query window, as it does for every
  # nick-keyed row. A database that does not answer keeps the refused
  # counts for the next sweep.
  @spec sweep_e2e_inbox(t()) :: t()
  defp sweep_e2e_inbox(state) do
    cutoff = DateTime.add(DateTime.utc_now(), -E2eInbox.ttl_seconds(), :second)

    case E2eInbox.expire(state.subject, state.network_id, cutoff) do
      {:ok, expired} ->
        expired
        |> Enum.reduce(state.e2e_unqueued, &add_unread(state, &1, &2))
        |> Map.values()
        |> Enum.reduce(%{state | e2e_unqueued: %{}}, &persist_e2e_undeliverable/2)

      {:error, :db_unavailable} ->
        Logger.warning("e2e inbox sweep skipped: database unavailable")
        state
    end
  end

  # Folds one sender's expired count for one device into the refused
  # counts, keeping the latest spelling.
  @spec add_unread(t(), {String.t(), String.t(), pos_integer()}, %{
          {String.t(), String.t()} => {String.t(), String.t(), pos_integer()}
        }) :: %{{String.t(), String.t()} => {String.t(), String.t(), pos_integer()}}
  defp add_unread(state, {sender, did, n}, acc),
    do: Map.update(acc, {fold_key(state, sender), did}, {sender, did, n}, fn {_, _, m} -> {sender, did, m + n} end)

  @spec persist_e2e_undeliverable({String.t(), String.t(), pos_integer()}, t()) :: t()
  defp persist_e2e_undeliverable({sender, did, count}, state) do
    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          channel: sender,
          server_time: System.system_time(:millisecond),
          sender: sender,
          body: nil,
          meta: %{e2e_undeliverable: count, e2e_device: did}
        },
        state.subject
      )

    apply_effects([{:persist, :server_event, attrs}], state)
  end

  @spec arm_e2e_reassembly_sweep(t()) :: t()
  defp arm_e2e_reassembly_sweep(%{e2e_reassembly_timer: nil} = state) do
    if E2eReassembly.empty?(state.e2e_reassembly) do
      state
    else
      timer = Process.send_after(self(), :e2e_reassembly_sweep, E2eReassembly.timeout_ms())
      %{state | e2e_reassembly_timer: timer}
    end
  end

  defp arm_e2e_reassembly_sweep(state), do: state

  # `{:error, :rate_limited}` when the peer's queue or the connection's
  # cannot take the whole message — the pacer refuses it whole rather than
  # send half, and the caller is told (vjt's ruling, 2430);
  # `{:error, :too_late}` when an order's answer could already no longer
  # be back by `expires_at`. The pacer a refusal hands back is kept: it
  # counts a refused MSG/PKMSG as a gap.
  #
  # A KEYREQ to a nick whose KEYS is part-way through reassembly is refused
  # as `:rate_limited` too: the answer is arriving, and cicchetto, which
  # never sees fragments, cannot hold its retry itself (wire v2, O2 (b)).
  @spec queue_e2e_send(
          t(),
          String.t(),
          E2e.verb(),
          E2ePacer.lane(),
          {E2e.address(), E2e.address()},
          String.t(),
          pos_integer() | nil
        ) :: {{:ok, String.t()} | {:error, :too_large | :rate_limited | :too_late}, t()}
  # Channel E2E (protocol v63): a nick target is always fine here; a
  # channel target must be a `:msg` to `*` for a channel the subject is a
  # member of — membership is the only authorisation channel E2E has. The
  # target arrives in client case and `members` keys are folded, so it is
  # folded first.
  @spec e2e_channel_send_ok?(t(), String.t(), E2e.verb(), E2e.address()) :: boolean()
  defp e2e_channel_send_ok?(state, target, verb, to) do
    not Identifier.valid_channel?(target) or
      (verb == :msg and to == "*" and Map.has_key?(state.members, fold_key(state, target)))
  end

  defp queue_e2e_send(state, target, :keyreq, lane, addresses, payload, expires_at) do
    if E2eReassembly.pending?(
         state.e2e_reassembly,
         fold_key(state, target),
         :keys,
         System.monotonic_time(:millisecond)
       ),
       do: {{:error, :rate_limited}, state},
       else: queue_e2e_message(state, target, :keyreq, lane, addresses, payload, expires_at)
  end

  defp queue_e2e_send(state, target, verb, lane, addresses, payload, expires_at),
    do: queue_e2e_message(state, target, verb, lane, addresses, payload, expires_at)

  @spec queue_e2e_message(
          t(),
          String.t(),
          E2e.verb(),
          E2ePacer.lane(),
          {E2e.address(), E2e.address()},
          String.t(),
          pos_integer() | nil
        ) :: {{:ok, String.t()} | {:error, :too_large | :rate_limited | :too_late}, t()}
  defp queue_e2e_message(state, target, verb, lane, addresses, payload, expires_at) do
    msgid = E2e.new_msgid()
    now = System.monotonic_time(:millisecond)
    message = %{msgid: msgid, verb: verb, lane: lane, deadline_ms: e2e_deadline_ms(expires_at, now)}

    with {:ok, lines} <- e2e_lines(state, target, verb, msgid, addresses, payload),
         {:ok, releases, lost, pacer, wait} <- pace_e2e(state, target, message, lines, now) do
      {{:ok, msgid}, commit_paced(state, releases, lost, pacer, wait)}
    else
      {:error, :too_large} -> {{:error, :too_large}, state}
      {:error, :queue_full, pacer} -> {{:error, :rate_limited}, %{state | e2e_pacer: pacer}}
      {:error, :too_late, pacer} -> {{:error, :too_late}, %{state | e2e_pacer: pacer}}
    end
  end

  # The CHAL's `expires_at` is unix seconds on the bot's clock; the pacer
  # counts on the monotonic one. Converted once, here, against this host's
  # wall clock, with no pad: a skew between the two hosts moves the drop
  # instant, and in either direction the order fails closed (unconfirmed).
  @spec e2e_deadline_ms(pos_integer() | nil, integer()) :: integer() | nil
  defp e2e_deadline_ms(nil, _), do: nil
  defp e2e_deadline_ms(expires_at, now), do: now + expires_at * 1_000 - System.os_time(:millisecond)

  # The lines of one message to `target`, each with what bahamut will
  # charge for it.
  @spec e2e_lines(t(), String.t(), E2e.verb(), String.t(), {E2e.address(), E2e.address()}, String.t()) ::
          {:ok, [E2ePacer.line(), ...]} | {:error, :too_large}
  defp e2e_lines(state, target, verb, msgid, addresses, payload) do
    linelen = ISupport.linelen(Map.get(state, :isupport, ISupport.default()))

    with {:ok, bodies} <- E2e.fragment(verb, msgid, addresses, payload, LineSplit.frame_budget(target, linelen)),
         do: {:ok, Enum.map(bodies, &{&1, Client.privmsg_cost_ms(target, &1)})}
  end

  # Asks the pacer to take the lines. Pure: nothing is sent and the state
  # is untouched until `commit_paced/5`, so a caller can still back out.
  @spec pace_e2e(t(), String.t(), E2ePacer.message(), [E2ePacer.line(), ...], integer()) ::
          {:ok, [E2ePacer.release()], [E2ePacer.lost()], E2ePacer.t(), pos_integer() | nil}
          | {:error, :queue_full | :too_late, E2ePacer.t()}
  defp pace_e2e(state, target, message, lines, now),
    do: E2ePacer.enqueue(state.e2e_pacer, fold_key(state, target), target, message, lines, now, e2e_bank_ms(state))

  # Commits what the pacer decided: its new state, the messages it dropped
  # as too late, the lines it released now, and the wake for the next. A
  # message a failed write dropped may have held a lane the next one waits
  # on, so the pacer is asked again at once rather than at the old wake.
  @spec commit_paced(t(), [E2ePacer.release()], [E2ePacer.lost()], E2ePacer.t(), pos_integer() | nil) :: t()
  defp commit_paced(state, releases, lost, pacer, wait) do
    Enum.each(lost, fn {target, msgid, verb} ->
      Logger.warning("e2e #{verb} dropped unsent: too late to be answered", target: target, msgid: msgid)
      tell_e2e_dropped(state, target, msgid, verb, :late)
    end)

    case send_e2e_releases(%{state | e2e_pacer: pacer}, releases) do
      {state, []} -> arm_e2e_pacer(state, wait)
      {state, _} -> arm_e2e_pacer(state, 0)
    end
  end

  # issue 2430 — whatever still waits in the pacer dies with this process,
  # so each message is announced as any other drop after a 202 is. Best
  # effort: a process killed outright runs no terminate/2 and says nothing.
  @spec drop_e2e_pending(t()) :: :ok
  defp drop_e2e_pending(state) do
    Enum.each(E2ePacer.pending(state.e2e_pacer), fn {target, msgid, verb} ->
      Logger.warning("e2e #{verb} dropped unsent: the session ended", target: target, msgid: msgid)
      tell_e2e_dropped(state, target, msgid, verb, :session_ended)
    end)
  end

  # A message the send door accepted and the session then dropped: the
  # sender is told on the user topic, never left trusting the 202. A KEYS
  # is grappa's own answer, so nobody sent it to be told; the peer asks
  # again.
  @spec tell_e2e_dropped(t(), String.t(), String.t(), E2e.verb(), SessionWire.e2e_drop_reason()) :: :ok
  defp tell_e2e_dropped(_, _, _, :keys, _), do: :ok

  defp tell_e2e_dropped(state, target, msgid, _, reason),
    do: :ok = Broadcaster.to_user(state, SessionWire.e2e_send_dropped(state.network_slug, target, msgid, reason))

  # A KEYS that handed out any one-time key counts as one: that is what the
  # per-nick and per-hour bounds ration.
  @spec answered_kind([E2eKeys.Key.t(), ...]) :: E2eKeyAnswers.kind()
  defp answered_kind(keys), do: if(Enum.any?(keys, &(&1.kind == :otk)), do: :otk, else: :fallback)

  @spec afford_keys(t(), non_neg_integer(), integer()) :: :ok | {:error, :over_budget}
  defp afford_keys(state, cost, now) do
    if E2eKeyAnswers.afford?(state.e2e_key_answers, cost, now), do: :ok, else: {:error, :over_budget}
  end

  # A line the socket refuses is lost, and so is the message it belonged to
  # (the receiver discards it incomplete): the rest of it is dropped from
  # the pacer and skipped in this batch, said in the log, never retried — a
  # retry would land outside the window the pacer just accounted for.
  # Returns the messages so lost.
  @spec send_e2e_releases(t(), [E2ePacer.release()]) :: {t(), [E2ePacer.lost()]}
  defp send_e2e_releases(state, releases) do
    {state, failed} = Enum.reduce(releases, {state, []}, &send_e2e_release/2)
    {state, Enum.reverse(failed)}
  end

  @spec send_e2e_release(E2ePacer.release(), {t(), [E2ePacer.lost()]}) :: {t(), [E2ePacer.lost()]}
  defp send_e2e_release({target, msgid, verb, body}, {state, failed}) do
    if Enum.member?(failed, {target, msgid, verb}) do
      {state, failed}
    else
      case write_e2e_line(state.client, target, body) do
        :ok ->
          {state, failed}

        {:error, reason} ->
          Logger.warning("e2e #{verb} dropped: a line failed to go out",
            target: target,
            msgid: msgid,
            reason: inspect(reason)
          )

          :ok = tell_e2e_dropped(state, target, msgid, verb, :send_failed)
          pacer = E2ePacer.drop(state.e2e_pacer, fold_key(state, target), msgid)
          {%{state | e2e_pacer: pacer}, [{target, msgid, verb} | failed]}
      end
    end
  end

  # No client is no socket: every line fails alike.
  @spec write_e2e_line(pid() | nil, String.t(), binary()) :: :ok | {:error, term()}
  defp write_e2e_line(nil, _, _), do: {:error, :no_socket}

  defp write_e2e_line(client, target, body) do
    case Client.send_privmsg(client, target, body) do
      # Issue 2370: a timeout means the line is still in the client's
      # mailbox and goes out late, not that it was dropped.
      {:error, :timeout} ->
        Logger.warning("e2e line send timed out, delivery unknown", target: target)
        :ok

      result ->
        result
    end
  end

  # The connection's fake-lag bank, read from the client that charges every
  # frame. With no client there is nothing to pace against, and nothing a
  # release could be written to either (`write_e2e_line/3` says so). A
  # client that does not answer (mid-connect, or a stuck write) reads as a
  # FULL bank: nothing is released, and the pacer asks again when a full
  # bank would have room. An order's answer read against that bank may turn
  # too late sooner than it really is: it fails closed, unconfirmed.
  @spec e2e_bank_ms(t()) :: non_neg_integer()
  defp e2e_bank_ms(%{client: nil}), do: 0

  defp e2e_bank_ms(%{client: client}) do
    case Client.fake_lag_bank_ms(client) do
      {:ok, bank_ms} -> bank_ms
      {:error, :timeout} -> Client.fake_lag_ceiling_ms()
    end
  end

  @spec arm_e2e_pacer(t(), non_neg_integer() | nil) :: t()
  defp arm_e2e_pacer(state, wait) do
    _ = if state.e2e_pacer_timer, do: Process.cancel_timer(state.e2e_pacer_timer)

    case wait do
      nil -> %{state | e2e_pacer_timer: nil}
      ms -> %{state | e2e_pacer_timer: Process.send_after(self(), :e2e_pacer_tick, ms)}
    end
  end

  # issue 2089 — the second half of the intake: the policy gate, then the
  # ceiling, then the hold.
  #
  # The two gates run HERE and not in the router because this is the side
  # that owns what they bound. `Policy.admit_offer/1` is pure and could
  # have run in the classifier; it does not, so that the policy's two
  # phases stay together at the doors that own them (`admit_accept/1`
  # cannot move — it reads the quota and the disk). The ceiling could not
  # move: what it bounds is the held set, which lives on this struct.
  #
  # Every refusal — parser, policy, ceiling, or (issue 2143) the quota an
  # auto-accept spends — converges on ONE report row. The operator's
  # question is "why did that file not arrive", and three vocabularies
  # answering it in three places is how the answer comes to disagree with
  # itself. That funnel is the `else` below, and it is why the 2143 fork
  # lives INSIDE `take_dcc_offer/4` rather than beside this clause.
  @spec admit_dcc_offer(t(), String.t(), String.t(), Offer.t()) :: t()
  defp admit_dcc_offer(state, channel, from, offer) do
    with :ok <- Policy.admit_offer(offer),
         {:ok, next} <- take_dcc_offer(state, channel, from, offer) do
      next
    else
      {:error, refusal} ->
        persist_dcc_report(state, channel, Report.render({:refused, refusal}, from))
    end
  end

  # issue 2143 — the fork between the consent ceremony and the auto-accept.
  #
  # An auto-accept skips the CEREMONY, never the GATE: `admit_offer/1` has
  # already run one frame up, and `admit_accept/1` runs here with the same
  # quota and the same disk budget the operator's own accept pays. What it
  # does not do is mint a handle, hold, arm an expiry or raise a banner —
  # so there is nothing to take down afterwards and no
  # `dcc_offer_resolved` to fan out. The scrollback row a refusal produces
  # is byte-identical to the hand-accepted one, because it is rendered by
  # the same funnel in the caller.
  #
  # The ceiling (`@held_cap`) is not consulted on the auto arm and nothing
  # is lost by that: it bounds the BANNER queue, which this arm never
  # joins. The rate guard on accepts was always the daily quota, and it
  # still is.
  @spec take_dcc_offer(t(), String.t(), String.t(), Offer.t()) ::
          {:ok, t()} | {:error, Policy.refusal() | :too_many_offers}
  defp take_dcc_offer(state, channel, from, offer) do
    if auto_accept_dcc?(state, from) do
      with :ok <- Policy.admit_accept(state.subject) do
        :ok = start_dcc_transfer(offer, from)
        {:ok, state}
      end
    else
      with {:ok, offer_id, offers} <- DccOffers.hold(state.dcc_offers, offer, from, channel) do
        {:ok, hold_dcc_offer(%{state | dcc_offers: offers}, offer_id)}
      end
    end
  end

  # issue 2143 — BOTH halves are required, and the second is the one that
  # keeps #546 intact.
  #
  # The opt-in alone is the WIDE variant: auto-accept for any peer, with
  # the quota as the only guard. That is a deliberate relaxation of the
  # consent ruling and it was NOT built here — it would hand whoever sends
  # first an unsolicited window, a notification and ten slots a day on the
  # operator's spool, promoting a backstop into the primary guard. A peer
  # the subject already has a query window with is a relationship the
  # SUBJECT made, which is the thing consent was protecting.
  #
  # The setting is read first because it is off by default, so a session
  # that never armed it short-circuits without touching `query_windows`.
  #
  # `QueryWindows.open?/3` folds the RAW nick off the wire (#121/#537), so
  # `Alice` and `alice` are one relationship — the same fold every other
  # nick KEY compare uses, never a bare downcase.
  @spec auto_accept_dcc?(t(), String.t()) :: boolean()
  defp auto_accept_dcc?(state, from) do
    UserSettings.get_dcc_auto_accept(state.subject, state.network_slug) and
      QueryWindows.open?(state.subject, state.network_id, from)
  end

  # Arms the expiry and announces the banner, in that order: the timer is
  # what guarantees the offer cannot outlive its own socket, and a client
  # that has the banner before the session has the timer would be looking
  # at a prompt nothing will ever take down.
  #
  # The payload comes from `DccOffers.to_wire/3` rather than being built
  # here, so the live event and the cold-subscribe backfill
  # (`held_offers/2`) are the same expression — the CP15 B7 property
  # `WindowState` holds for `:invited`. `Map.fetch!/1`-grade certainty:
  # the handle was minted by the `hold/4` one line up.
  #
  # Nothing keeps the timer reference. See `DccOffers`' moduledoc — a
  # resolved offer's timer fires into a `drop/2` that answers
  # `{:error, :not_held}`, which is cheaper than a ref field whose
  # housekeeping has to stay in step with the map it decorates.
  @spec hold_dcc_offer(t(), String.t()) :: t()
  defp hold_dcc_offer(state, offer_id) do
    _ = Process.send_after(self(), {:dcc_offer_expired, offer_id}, DccOffers.hold_ms())

    {:ok, payload} = DccOffers.to_wire(state.dcc_offers, state.network_slug, offer_id)
    :ok = Broadcaster.to_user(state, payload)

    state
  end

  # The hold ran out with the banner still on screen. Drop it, take the
  # banner down on every device, and leave the one row that records the
  # offer ever existed — a held offer lives in memory alone, so without
  # this the whole episode is invisible in hindsight.
  #
  # `{:error, :not_held}` is the ORDINARY case, not an anomaly: an offer
  # accepted or refused before its hold elapsed leaves a timer nothing
  # cancelled. It is not logged for that reason.
  @spec expire_dcc_offer(t(), String.t()) :: t()
  defp expire_dcc_offer(state, offer_id) do
    case DccOffers.drop(state.dcc_offers, offer_id) do
      {:ok, %{offer: offer, from: from, channel: channel}, offers} ->
        state = %{state | dcc_offers: offers}
        broadcast_dcc_resolved(state, channel, offer_id, :expired)
        persist_dcc_report(state, channel, Report.render({:expired, offer.filename}, from))

      {:error, :not_held} ->
        state
    end
  end

  # The ONE way an offer leaves the held set visibly. All three exits go
  # through it — accept, refuse, expiry — because the banner must come
  # down on every device whichever one happened, and a device that missed
  # the drop re-offers a file that is already resolved.
  #
  # The USER topic, like the offer itself: the held set is per-SESSION, so
  # an accept taken on the phone has to reach the laptop, and the window
  # the offer routes to (`$server`, for a stranger) may be one no client
  # has ever subscribed to.
  @spec broadcast_dcc_resolved(t(), String.t(), String.t(), :accepted | :refused | :expired) :: :ok
  defp broadcast_dcc_resolved(state, channel, offer_id, resolution) do
    :ok =
      Broadcaster.to_user(
        state,
        SessionWire.dcc_offer_resolved(state.network_slug, channel, offer_id, resolution)
      )
  end

  # The accept's second half: spend the quota, then either dispatch the
  # transfer or report why not. The offer has ALREADY left the held set by
  # the time this runs, on both branches — see the caller.
  @spec admit_dcc_accept(t(), String.t(), DccOffers.held()) :: {:reply, term(), t()}
  defp admit_dcc_accept(state, offer_id, %{offer: offer, from: from, channel: channel}) do
    case Policy.admit_accept(state.subject) do
      :ok ->
        # The banner comes down in the window the OFFER rendered in —
        # unchanged, that is where a client is showing it. The TRANSFER
        # takes no channel at all (issue 2127): every row it can still
        # produce belongs to the query with `from`, so there is nothing
        # left to inherit.
        broadcast_dcc_resolved(state, channel, offer_id, :accepted)
        :ok = start_dcc_transfer(offer, from)
        {:reply, :ok, state}

      {:error, refusal} = err ->
        broadcast_dcc_resolved(state, channel, offer_id, :refused)
        state = persist_dcc_report(state, channel, Report.render({:refused, refusal}, from))
        {:reply, err, state}
    end
  end

  # The transfer runs DETACHED, which is why the REST door answers 202 and
  # not 200: the bytes take as long as they take, and the outcome arrives
  # as a scrollback row rather than as an HTTP body.
  #
  # Off `Grappa.TaskSupervisor` and NOT linked to the session — the same
  # call `EventRouter.maybe_query_avatar/2` makes for the peer-avatar
  # fetch, and for the same reason: a peer's socket dying must not widen
  # into the session's crash boundary. The task's whole contract is to
  # send ONE message back, and a task that dies without sending it costs a
  # missing report row, never a dropped session. A report that reaches no
  # one — this session gone before it arrives — strands bytes no row
  # points at; `Grappa.Dcc.Reaper`'s orphan pass collects those (issue
  # 2404), so the task needs no link back here to clean up after itself.
  #
  # The slug is minted BEFORE the dial so the bytes have a home the moment
  # the first packet lands; `Transfer.run/3` opens the file before the
  # socket and unlinks it on every failure branch.
  @spec start_dcc_transfer(Offer.t(), String.t()) :: :ok
  defp start_dcc_transfer(%Offer{} = offer, from) do
    slug = Dcc.mint_slug()
    path = Dcc.storage_path(slug)
    opts = Dcc.transfer_opts()
    session = self()

    {:ok, _} =
      Task.Supervisor.start_child(Grappa.TaskSupervisor, fn ->
        result = Transfer.run(offer, path, opts)
        send(session, {:dcc_transfer_done, slug, from, offer.filename, result})
      end)

    :ok
  end

  # The bytes arrived. File first, THEN the row — the ordering both
  # sibling contexts use, so a racing read sees a live row and ENOENT
  # rather than a dangling reference. `Transfer.run/3` already did the
  # file half.
  #
  # The retention is the subject's own upload TTL, clamped by
  # `Dcc.retention_seconds/1`. A stranger's bytes may not outlive the
  # longest retention this deployment offers a user for their OWN content,
  # and `nil` — the DEFAULT of that setting — means the ceiling here, not
  # "never expires" as it does for uploads.
  @spec store_dcc_delivery(t(), String.t(), String.t(), String.t(), non_neg_integer()) :: t()
  defp store_dcc_delivery(state, slug, from, filename, bytes) do
    display = Report.display_filename(filename)

    meta = %{
      peer_nick: from,
      filename: display,
      bytes: bytes,
      retention_seconds: Dcc.retention_seconds(UserSettings.get_upload_ttl_seconds(state.subject))
    }

    case Dcc.store(state.subject, state.network_id, slug, meta) do
      {:ok, row} ->
        persist_dcc_report(
          state,
          from,
          Report.render({:delivered, filename, Dcc.public_url(row.slug, filename)}, from)
        )

      {:error, changeset} ->
        # Our own attrs, all of them: a minted slug, a neutralised name, an
        # integer count, a derived retention. A rejection here is a bug in
        # this function, not a runtime condition — so it is LOUD, the
        # orphaned bytes are removed at once rather than left an hour for
        # the reaper's orphan pass, and the operator still gets a row
        # saying their file did not survive storage.
        # The errors are folded INTO the message, not passed as metadata:
        # the Logger metadata allowlist (`config/config.exs`) is closed and
        # deliberate, and `errors` is not on it.
        Logger.error(
          "dcc: spool row rejected, transferred bytes discarded - #{inspect(changeset.errors)}",
          network: state.network_slug
        )

        _ = File.rm(Dcc.storage_path(slug))
        persist_dcc_report(state, from, Report.render({:failed, filename, {:fs, :rejected}}, from))
    end
  end

  # One report row. Same shape and same reasoning as
  # `persist_link_failure/2` above — `Grappa.Dcc.Report` has already
  # decided the kind and the sender, and the split it encodes is the whole
  # attribution ruling: a DELIVERED file is the peer speaking (`:privmsg`,
  # their raw nick), everything else is grappa speaking (`:server_event`,
  # the anonymous sentinel), because appending our sentence to a
  # stranger's nick fabricates words they never said.
  #
  # 🔴 `channel` is the SECOND axis and it does NOT follow the kind (issue
  # 2127). It follows CONSENT:
  #
  #   * post-ACCEPT (`:delivered`, `:failed`, and the `{:fs, :rejected}`
  #     storage failure) — the peer's nick, so the row lands in the query
  #     with them. The callers pass `from`. Once the operator has clicked
  #     accept on a stranger's file, the progress and the outcome of their
  #     OWN transfer are a conversation with that nick.
  #   * pre-accept (`:refused`, `:expired`) — whatever
  #     `EventRouter.ctcp_query_channel/3` chose for the OFFER: `$server`
  #     for a stranger, the query if one was already open. Routing those
  #     to a query would mint a window for anyone who sent one malformed
  #     `DCC` line, which is exactly the capability #546 denies.
  #
  # The window is OPENED as a consequence, not by a second call: the
  # `{:persist, …}` arm of `apply_effects/2` already runs
  # `maybe_open_query_window/2` on every row, and a nick-shaped `channel`
  # with no `dm_with` is the orphan shape `numeric_router` already files
  # query-window rows in. `QueryWindows.open/4` broadcasts the list, so
  # cic gets the tab.
  @spec persist_dcc_report(t(), String.t(), Report.t()) :: t()
  defp persist_dcc_report(state, channel, %Report{kind: kind, sender: sender, body: body}) do
    attrs =
      Session.put_subject_id(
        %{
          network_id: state.network_id,
          channel: channel,
          server_time: System.system_time(:millisecond),
          sender: sender,
          body: body,
          meta: %{}
        },
        state.subject
      )

    apply_effects([{:persist, kind, attrs}], state)
  end

  # Channel directory (#84) C3 — per-numeric handling of an in-flight LIST
  # stream. Each clause returns the (possibly updated) session state.
  #
  #   321 RPL_LISTSTART — header only, no data. No-op.
  #   322 RPL_LIST      — one channel row. Parse, accumulate into the
  #                       in-flight buffer, emit a throttled progress ping.
  #                       Writes NOTHING (issue 2046).
  #   323 RPL_LISTEND   — hand the WHOLE buffer to the table in one stamped
  #                       replace, cancel the watchdog, emit
  #                       `directory_complete`, clear the in-flight tracker.
  @spec handle_directory_numeric(321 | 322 | 323, Message.t(), t()) :: t()
  defp handle_directory_numeric(321, _, state), do: state

  defp handle_directory_numeric(322, %Message{params: params}, state) do
    case DirectoryIngest.parse_row(params) do
      {:ok, row} ->
        {ingest, actions} =
          DirectoryIngest.absorb(state.directory, row, System.monotonic_time(:millisecond))

        Enum.reduce(actions, %{state | directory: ingest}, &perform_directory_action/2)

      :error ->
        state
    end
  end

  defp handle_directory_numeric(323, _, state) do
    {ingest, rows, timer} = DirectoryIngest.finish(state.directory)
    finished = %{state | directory: ingest}

    :ok = ChannelDirectory.replace(finished.subject, finished.network_id, rows)
    :ok = cancel_and_drain(timer, :directory_refresh_timeout)

    # The total is re-read from the snapshot just written, NOT taken from the
    # accumulator's running count: the two diverge the moment
    # `ChannelDirectory.replace/3` collapses duplicate names. Not a tidy-up
    # target. `refreshing?: false` is a statement of fact, not a default —
    # the run was cleared above, and this process is the only thing that
    # could start another.
    broadcast_window_state(
      finished,
      SessionWire.directory_complete(
        finished.network_slug,
        ChannelDirectory.list(finished.subject, finished.network_id,
          ttl_ms: 0,
          refreshing?: false
        ).total
      )
    )

    finished
  end

  # `DirectoryIngest` decides; the session performs. One action survives the
  # #2046 deferral — the throttled progress ping — and the split is kept for
  # the reason it was built: the decision is testable without a process, the
  # IO is not.
  @spec perform_directory_action(DirectoryIngest.action(), t()) :: t()
  defp perform_directory_action({:progress, count}, state) do
    broadcast_window_state(state, SessionWire.directory_progress(state.network_slug, count))
    state
  end

  # mIRC sort: highest advertised grade first, plain last. Within tier,
  # alphabetical by nick (caller `Enum.sort_by` does the secondary).
  #
  # issue 1999 — `sigils` is the network's advertised run, highest rank
  # first (`ISupport.sigils/1`), and the tier is that run's INDEX. The
  # hardcoded `cond` this replaces knew `@` and `+` only: it did not rank
  # bahamut's own halfop (a `%` member sorted into the plain tier, which
  # only ever looked right because cic re-sorts with a tier fn of its own),
  # and on a PREFIX-rich network it dropped founder and admin to the BOTTOM
  # of the pane — the exact inversion the issue reports as its third
  # acceptance criterion.
  #
  # A sigil the network never advertised is not a grade: `Enum.find_index`
  # misses and the member falls to the plain tier, the same posture
  # `Identifier.member_prefix/2` takes for an unknown sigil. Plain sorts
  # last by taking `length(sigils)`, which is one past every real index
  # whatever the run's size.
  @spec member_sort_tier([String.t()], [String.t()]) :: non_neg_integer()
  defp member_sort_tier(modes, sigils) do
    case Enum.find_index(sigils, &(&1 in modes)) do
      nil -> length(sigils)
      tier -> tier
    end
  end

  @doc false
  # Cancel `ref` and consume its message from the mailbox if it had already
  # fired. `Process.cancel_timer/1` returns `false` when the timer has
  # already delivered its message — without a follow-up selective receive,
  # that stale message sits in the mailbox and runs the next time the
  # GenServer dispatches, racing whatever fresh state was set up after the
  # cancel call (lifecycle review HIGH S3).
  #
  # Public-with-`@doc false` so unit tests can exercise the primitive
  # directly: every call site (auto-away debounce, pending-auth timeout,
  # ghost-recovery timeout) shares this exact shape and the only way to
  # cover the post-fire branch deterministically is to drive a real timer
  # from the test process.
  # REV-J M8: pre-fix the drain was a single-shot `receive ... after 0`
  # which assumed an invariant — "at most one stale message of each
  # kind in the mailbox at a time" — that was only as strong as the
  # call sites enforcing it. A future handler that armed a fresh timer
  # without canceling the prior ref could queue two `:auto_away_debounce_fire`
  # messages; the single-shot drain would leak one. Constant overhead
  # in the steady state (queue empty), zero correctness obligation on
  # call sites.
  # #348 — the ONE place a debounce timer is armed. `:disabled` arms
  # nothing: the ruling is that off means no timer exists, not that the
  # timer is very long, and a long timer would still flap the user AWAY
  # eventually. The caller cancels-and-drains first either way, so a
  # timer armed before the switch cannot outlive it.
  @spec arm_auto_away_debounce(t()) :: t()
  defp arm_auto_away_debounce(%{auto_away_debounce_ms: :disabled} = state), do: state

  defp arm_auto_away_debounce(state) do
    timer = Process.send_after(self(), :auto_away_debounce_fire, state.auto_away_debounce_ms)
    %{state | auto_away_timer: timer}
  end

  # #348 — adopt a new debounce window on a LIVE session.
  #
  # Switching off cancels whatever is in flight and arms nothing: a
  # switch that let one last timer fire, up to a full window later,
  # would produce exactly the surprise AWAY it exists to prevent.
  #
  # A retune while a timer is in flight RE-ARMS at the new window (vjt's
  # ruling). We do not record when the hide happened, so the honest
  # alternatives were "restart the window" or "ignore the change until
  # the next hide", and a knob that visibly does nothing until you hide
  # again is the worse surprise. The window therefore restarts from the
  # moment of the change.
  @spec apply_auto_away_debounce(t(), pos_integer() | :disabled) :: t()
  defp apply_auto_away_debounce(state, :disabled) do
    :ok = cancel_and_drain(state.auto_away_timer, :auto_away_debounce_fire)
    %{state | auto_away_debounce_ms: :disabled, auto_away_timer: nil}
  end

  defp apply_auto_away_debounce(%{auto_away_timer: nil} = state, debounce_ms)
       when is_integer(debounce_ms),
       do: %{state | auto_away_debounce_ms: debounce_ms}

  defp apply_auto_away_debounce(state, debounce_ms) when is_integer(debounce_ms) do
    :ok = cancel_and_drain(state.auto_away_timer, :auto_away_debounce_fire)
    arm_auto_away_debounce(%{state | auto_away_debounce_ms: debounce_ms, auto_away_timer: nil})
  end

  # issue 2150 — the reason's twin of `apply_auto_away_debounce/2`, and it
  # sits here rather than by its `handle_info` clause so the clauses of
  # that function stay grouped (the compiler says so).
  #
  # The RE-EMIT is the half that is easy to leave out. If this session is
  # already `:away_auto`, the network is holding the OLD text and nothing
  # else will ever correct it — the next AWAY fires only on the next
  # present -> away transition, which for an idle session may be days.
  # That is the "saved but not applied" gap this issue refuses for the
  # QUIT/PART default, refused here too.
  #
  # `:away_explicit` and `:present` are untouched, and for DIFFERENT
  # reasons. Explicit away always wins (`handle_info(:auto_away_debounce_fire, _)`
  # already encodes that precedence), so overwriting the user's own
  # `/away` text with an auto-away string would regress #417. A `:present`
  # session has no AWAY on the wire at all, and sending one would mark a
  # live subject away for editing a text field.
  @spec apply_auto_away_reason(t(), String.t()) :: t()
  defp apply_auto_away_reason(%{away_state: %AwayState{state: :away_auto}} = state, reason) do
    maybe_log_send_failure("retune_auto_away", Client.send_away(state.client, reason))

    %{
      state
      | auto_away_reason: reason,
        # `set_auto_away/2` would re-stamp `started_at` to now, and the
        # away window is what the `/back` mentions bundle aggregates over
        # — retuning the text must not silently shorten it. Only the
        # reason moves.
        away_state: %{state.away_state | reason: reason}
    }
  end

  defp apply_auto_away_reason(state, reason), do: %{state | auto_away_reason: reason}

  @spec cancel_and_drain(reference() | nil, atom()) :: :ok
  def cancel_and_drain(nil, _), do: :ok

  def cancel_and_drain(ref, msg) when is_reference(ref) and is_atom(msg) do
    case Process.cancel_timer(ref) do
      ms_left when is_integer(ms_left) ->
        :ok

      false ->
        drain_all(msg)
    end
  end

  defp drain_all(msg) do
    receive do
      ^msg -> drain_all(msg)
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # S5.2 — ops verb private helpers
  # ---------------------------------------------------------------------------

  # Sends one or more MODE lines for chunked verbs (/op /deop /voice /devoice
  # /ban /unban). Delegates splitting to ModeChunker.chunk/3, then flushes each
  # chunk as a separate MODE line through the Client socket.
  #
  # REV-E (H11): walks chunks one at a time and halts on the first
  # `{:error, _}` from `Client.send_line/2`. Returns the error from the
  # failed chunk so the caller (Session.send_op/4 et al.) can surface it.
  # Pre-fix this strict-bound `:ok =` on each chunk, which post-U-cluster
  # MatchError'd on a dead socket. Idempotency note: a partial chunk flush
  # (chunk 0 succeeded, chunk 1 failed mid-burst) leaves the upstream
  # state ambiguous, but the dead-socket case ends with NO chunks landing
  # on the wire anyway (transport returns `:no_socket` before bytes go
  # out). Per-chunk wire failures (`:closed`, `:einval`) are observable
  # post-fact; the inbound MODE echo via EventRouter is the source of
  # truth for the actual mode state.
  @spec send_chunked_mode(t(), String.t(), String.t(), [String.t()]) ::
          {:reply, :ok | {:error, atom()}, t()}
  defp send_chunked_mode(state, channel, mode_str, params) do
    modes = ISupport.modes(Map.get(state, :isupport, ISupport.default()))
    chunks = ModeChunker.chunk(mode_str, params, modes)
    {:reply, flush_mode_chunks(state.client, channel, chunks), state}
  end

  @spec flush_mode_chunks(pid(), String.t(), [{String.t(), [String.t()]}]) ::
          :ok | {:error, atom()}
  defp flush_mode_chunks(_, _, []), do: :ok

  defp flush_mode_chunks(client, channel, [{modes, chunk_params} | rest]) do
    line =
      case chunk_params do
        [] -> "MODE #{channel} #{modes}\r\n"
        _ -> "MODE #{channel} #{modes} #{Enum.join(chunk_params, " ")}\r\n"
      end

    case Client.send_line(client, line) do
      :ok ->
        flush_mode_chunks(client, channel, rest)

      {:error, _} = err ->
        err
    end
  end

  # Derives a ban mask from a bare nick or passes an explicit mask through.
  # A bare nick (no `!` or `@`) is looked up in the userhost_cache:
  #   - Cache hit → `*!*@host` (host-ban; preferred for stickiness).
  #   - Cache miss → `nick!*@*` (nick-ban fallback).
  # An explicit mask (contains `!` or `@` or `*`) passes through unchanged.
  @spec derive_ban_mask(String.t(), t()) :: String.t()
  defp derive_ban_mask(mask_or_nick, state) do
    if String.contains?(mask_or_nick, ["!", "@", "*"]) do
      # Looks like an explicit mask — pass through verbatim.
      mask_or_nick
    else
      # Bare nick — attempt userhost_cache lookup. #537 — fold network-aware
      # so the read matches EventRouter's network-aware userhost write key.
      nick_key = fold_key(state, mask_or_nick)

      case Map.get(state.userhost_cache, nick_key) do
        %{host: host} when is_binary(host) -> "*!*@#{host}"
        _ -> "#{mask_or_nick}!*@*"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # S3.2 — away state internal helpers
  # ---------------------------------------------------------------------------

  # GH #417 — seed the initial away_state from the plan's restored snapshot.
  # `{reason, since}` (an EXPLICIT away read back from the credential's
  # away_reason/away_since columns) rebuilds `:away_explicit` with the
  # ORIGINAL window; nil (first connect, nothing persisted, or a visitor
  # session whose plan never carries it) boots `:present`. Only explicit
  # away is ever persisted — auto-away re-derives from WSPresence.
  @spec restore_away_state(restored_away()) :: AwayState.t()
  defp restore_away_state({reason, %DateTime{} = since}) when is_binary(reason),
    do: AwayState.restore_explicit(reason, since)

  defp restore_away_state(nil), do: AwayState.new()

  # All-nil profile — the boot default when the plan omits
  # `:restored_profile` (a test seam that doesn't set it; every real
  # plan from `SessionPlan.base_plan/6` always supplies one, even when
  # the credential has no profile configured, since
  # `Credential.profile_snapshot/1` itself returns all-nil in that case).
  @spec empty_profile() :: %{
          age: nil,
          gender: nil,
          location: nil,
          languages: nil,
          custom: nil
        }
  defp empty_profile do
    %{age: nil, gender: nil, location: nil, languages: nil, custom: nil}
  end

  # GH #417 — at 001 RPL_WELCOME, re-assert any active away to the FRESH
  # upstream connection (which starts away-blind — the ircd forgot across
  # the crash/respawn/reconnect). Covers a DB-restored explicit away AND an
  # in-memory away (explicit OR auto) that a same-process reconnect would
  # otherwise silently drop upstream. Pure wire re-emit: it does NOT call an
  # `AwayState` mutator, so `started_at` is preserved (the mentions window
  # must not collapse to reconnect-time). No-op when `:present`. Sibling to
  # `maybe_autojoin_or_defer/1` in the numeric-1 pipeline.
  @spec maybe_resend_away(t()) :: t()
  defp maybe_resend_away(state) do
    case AwayState.state_of(state.away_state) do
      :present ->
        state

      _ ->
        maybe_log_send_failure(
          "resend_away",
          Client.send_away(state.client, AwayState.reason(state.away_state))
        )

        state
    end
  end

  # GH #417 — persist the current EXPLICIT away (reason + original
  # started_at) via the injected closure. Twin of `persist_last_joined/4`:
  # fire-and-forget, `{:error, _}` logged not retried (the next transition
  # overwrites; a lost snapshot only boots the next restart `:present`).
  @spec persist_away_explicit(t()) :: :ok
  defp persist_away_explicit(state) do
    call_away_persister(
      state,
      AwayState.reason(state.away_state),
      AwayState.started_at(state.away_state)
    )
  end

  # GH #417 — clear the persisted away on explicit `/back`. Called only from
  # the `unset_explicit_away` handle_call arms (NOT the shared
  # `unset_away_internal`, which also serves the auto-unset path — auto-away
  # is never persisted, so it must never write here).
  @spec persist_away_clear(t()) :: :ok
  defp persist_away_clear(state), do: call_away_persister(state, nil, nil)

  @spec call_away_persister(t(), String.t() | nil, DateTime.t() | nil) :: :ok
  defp call_away_persister(%{deps: %Deps{away_persister: nil}}, _, _), do: :ok

  defp call_away_persister(%{deps: %Deps{away_persister: fun}}, reason, since)
       when is_function(fun, 2) do
    case fun.(reason, since) do
      :ok ->
        :ok

      {:error, reason_err} ->
        Logger.warning("away persist failed", reason: inspect(reason_err))
        :ok
    end
  end

  # Set explicit away: unconditional, always wins. Issues `AWAY :<reason>`
  # upstream. The `AwayState` mutator records started_at + reason so
  # Mentions aggregation (S3.5) has the precise window.
  #
  # S4.2: `label` is a UUID string when labeled-response cap is active;
  # `nil` otherwise. When non-nil, the AWAY line is prefixed with `@label=<uuid>`
  # so the upstream echoes it back on the 305/306 numeric reply.
  @spec set_explicit_away_internal(t(), String.t(), String.t() | nil) :: t()
  defp set_explicit_away_internal(state, reason, nil) when is_binary(reason) do
    maybe_log_send_failure("set_explicit_away", Client.send_away(state.client, reason))
    next = %{state | away_state: AwayState.set_explicit_away(state.away_state, reason)}
    # GH #417 — persist so the away survives a crash/respawn/reconnect. Runs
    # regardless of the wire send outcome above: a dead-socket send fails but
    # the persisted snapshot still re-emits at the next 001.
    persist_away_explicit(next)
    next
  end

  defp set_explicit_away_internal(state, reason, label)
       when is_binary(reason) and is_binary(label) do
    maybe_log_send_failure(
      "set_explicit_away_labeled",
      Client.send_line(state.client, "@label=#{label} AWAY :#{reason}\r\n")
    )

    next = %{state | away_state: AwayState.set_explicit_away(state.away_state, reason)}
    persist_away_explicit(next)
    next
  end

  # Set auto-away: only when not already `:away_explicit` (caller guards).
  # Issues `AWAY :<state.auto_away_reason>` upstream — the subject's own
  # text since issue 2150, read by `init/1` over
  # `AwayState.auto_away_reason/0` and re-tuned live by
  # `{:auto_away_reason_changed, _}`.
  @spec set_auto_away_internal(t()) :: t()
  defp set_auto_away_internal(state) do
    maybe_log_send_failure(
      "set_auto_away",
      Client.send_away(state.client, state.auto_away_reason)
    )

    state
    |> Map.put(:away_state, AwayState.set_auto_away(state.away_state, state.auto_away_reason))
    |> rename_for_away()
  end

  # #1894 — append the subject's suffix to our nick, if they set one.
  #
  # Only the AUTO path calls this. An explicit `/away` that renamed would
  # surprise people: they typed a status, not a nick change, and the issue
  # settles the scope that way.
  #
  # ## There is no collision pre-check, deliberately
  #
  # The target may be taken. We send anyway and let the ircd answer: on a
  # 433 our nick simply does not change, `away_nick_restore` still holds
  # the nick we are already on, and `restore_away_nick/1`'s equality guard
  # makes the return a no-op. The session can therefore never be stranded
  # on a decorated nick by a collision — which is the acceptance criterion
  # — without borrowing `GhostRecovery`, whose retry half never landed
  # (#1541) and whose failure mode is exactly the stranding forbidden
  # here. "Skip the rename" is the issue's own cheap answer; this gets it
  # from the protocol instead of from a pre-flight WHOIS that would be
  # stale by the time the NICK went out anyway.
  #
  # `Map.get` / `Map.put` (not dot-access and not `%{state | ...}`) per the
  # #229 hot-reload convention: these keys are newer than some live procs.
  @spec rename_for_away(t()) :: t()
  defp rename_for_away(state) do
    case away_nick_target(state) do
      nil ->
        state

      target ->
        maybe_log_send_failure("away_nick_rename", Client.send_nick(state.client, target))
        Map.put(state, :away_nick_restore, state.nick)
    end
  end

  # The nick to rename TO, or `nil` when there is none to send.
  #
  # Two `nil` arms, and they are different facts:
  #
  #   * no suffix — the subject never switched the rename on. This is the
  #     default and the overwhelmingly common case; it is silent because
  #     nothing happened and nothing was skipped.
  #   * the suffix ALONE fills the network's `NICKLEN` — see below. It
  #     LOGS, because a subject who DID switch the rename on and sees
  #     nothing happen is owed the reason.
  #
  # ## Overflow TRIMS THE BASE, reversing what first shipped (#1894)
  #
  # The first cut of this function refused on overflow and left the nick
  # alone, arguing that the suffix is what peers READ and that trimming
  # the base is what stops them recognising the person it describes. vjt
  # ruled the other way on 2026-09-26 — truncate the base, do not refuse
  # the rename — and the ruling is what this code implements. The suffix
  # is the part the subject CHOSE and the part carrying the meaning, so it
  # is the part that survives whole; `Identifier.collision_fallback/3`
  # already builds exactly that shape for #676, now for a second reason.
  #
  # Reusing that builder swallows the fitting case whole: when the target
  # already clears the cap, its `String.slice/3` returns the base
  # untouched and the result is byte-identical to a plain concatenation.
  # A separate "it fits" branch would be dead code, so there is not one.
  #
  # The refusal that REMAINS is a different fact — it is the builder's own
  # precondition, a `cap` with no room for even one base character. Our
  # own ceiling cannot reach it: `Identifier.valid_nick_suffix?/1` caps a
  # stored suffix at `max_nick_length() - 1` (measured — 29 passes, 30
  # does not), so only a network advertising a SMALLER `NICKLEN` can.
  #
  # Its condition is spelled as the guard it protects — `byte_size`, NOT
  # `String.length` — so the two cannot drift into a
  # `FunctionClauseError`. The unit mismatch that buys is inert here
  # rather than merely conservative: the same predicate refuses a
  # non-ASCII suffix outright (measured — `valid_nick_suffix?("é")` is
  # `false`, `@nick_regex` carrying no `u` flag), so every suffix that can
  # reach this function has `byte_size == String.length`.
  #
  # `nicklen` is `nil` before 005; our own ceiling stands in, the same
  # substitution `AuthFSM` makes for the 433 ladder.
  @spec away_nick_target(t()) :: String.t() | nil
  defp away_nick_target(state) do
    case Map.get(state, :away_nick_suffix) do
      nil ->
        nil

      suffix ->
        cap =
          ISupport.nicklen(Map.get(state, :isupport, ISupport.default())) ||
            Identifier.max_nick_length()

        if cap > byte_size(suffix) do
          Identifier.collision_fallback(state.nick, suffix, cap)
        else
          # The suffix and the cap go in the MESSAGE, not in Logger
          # metadata. The allowlist in `config/config.exs` is curated, each
          # key carrying the argument for its own existence, and two more of
          # them for one rare skip line is a mechanism heavier than its
          # problem. The operator still reads both values, which is what log
          # honesty asks for; nothing aggregates on them.
          Logger.info(
            "away nick rename skipped — suffix #{suffix} leaves no room " <>
              "for a base nick under NICKLEN #{cap}",
            nick: state.nick
          )

          nil
        end
    end
  end

  # #1894 — send ourselves back to the nick we were on before the away
  # rename, if one is outstanding.
  #
  # The equality guard is what absorbs a rename that never landed: after a
  # 433 the stored nick IS the current nick, and re-sending it would be a
  # NICK line that asks for nothing. Folded, because a case-only
  # difference is not a drift — the same argument
  # `reclaim_configured_nick/1` makes one screen up.
  #
  # Sent ONCE and not laddered. If the bare nick has been taken while we
  # were idle we stay decorated and the numeric routes to the subject,
  # which is the posture issue 2252 already ruled for the sibling reclaim:
  # asking again cannot change who holds the nick, and the operator needs
  # to READ why it did not come back rather than watch a spin.
  @spec restore_away_nick(t()) :: t()
  defp restore_away_nick(state) do
    case Map.get(state, :away_nick_restore) do
      nil ->
        state

      want ->
        if fold_key(state, want) != fold_key(state, state.nick) do
          maybe_log_send_failure("away_nick_restore", Client.send_nick(state.client, want))
        end

        Map.put(state, :away_nick_restore, nil)
    end
  end

  # Clear any active away state (explicit or auto). Issues bare `AWAY` upstream
  # to clear the status. Resets all away fields to idle defaults via the
  # `AwayState.unset_away/1` mutator.
  #
  # C8: before clearing the away window, aggregate mentions for user sessions
  # (not visitors — they have no persisted scrollback) and broadcast a
  # `mentions_bundle` event on the user-level PubSub topic when matches exist.
  # The broadcast fires on BOTH explicit-away and auto-away cancel paths since
  # both ultimately call this helper. Zero-match result suppresses the broadcast
  # (no empty-window noise per spec #19) unless the bundle is truncated (issue
  # 2419). The broadcast must read away metadata BEFORE the unset mutator
  # clears it.
  #
  # S4.2: `label` is a UUID string when labeled-response cap is active;
  # `nil` otherwise.
  #
  # #1894: BOTH clauses restore the nick, and the gate is the outstanding
  # rename rather than the away kind. A subject who goes auto-away, is
  # renamed, then types `/away lunch` and later `/back` leaves through the
  # explicit door with a decorated nick — gating on `:away_auto` here is
  # exactly how they would keep it.
  @spec unset_away_internal(t(), String.t() | nil) :: t()
  defp unset_away_internal(state, nil) do
    maybe_log_send_failure("unset_away", Client.send_away_unset(state.client))
    maybe_broadcast_mentions_bundle(state)

    state
    |> Map.put(:away_state, AwayState.unset_away(state.away_state))
    |> restore_away_nick()
  end

  defp unset_away_internal(state, label) when is_binary(label) do
    maybe_log_send_failure(
      "unset_away_labeled",
      Client.send_line(state.client, "@label=#{label} AWAY\r\n")
    )

    maybe_broadcast_mentions_bundle(state)

    state
    |> Map.put(:away_state, AwayState.unset_away(state.away_state))
    |> restore_away_nick()
  end

  # REV-E (H11): single fire-and-forget Logger helper for AWAY-internal
  # send paths. Pre-fix each call site strict-bound `:ok =` and
  # MatchError-crashed on dead socket. Local AwayState mutation still
  # happens for the LIVE process (so the cic `away_confirmed` broadcast
  # fires + Mentions aggregation tracks the window), but a Session
  # crash + supervisor restart wipes AwayState (no DB persistence, no
  # Registry handoff at init/1) — the operator's `/away` is effectively
  # lost on the next reconnect.
  #
  # That's acceptable per "Log honesty": the Logger.warning is the
  # honest signal that the wire write didn't land; the operator can
  # observe the failure and re-issue `/away` post-reconnect (a UX-7-ish
  # follow-up could surface a "your AWAY was lost on reconnect" hint
  # via the same channel that posts the bundle-refresh banner, but it's
  # out of REV-E scope). Error narrowed to `atom()` to mirror
  # IRC.Client's success-typed send_result (`:invalid_line | :no_socket
  # | :closed | :inet.posix()` — all atoms; Dialyzer flagged the wider
  # `term()` as supertype).
  @spec maybe_log_send_failure(String.t(), :ok | {:error, atom()}) :: :ok
  defp maybe_log_send_failure(_, :ok), do: :ok

  # issue 2370 — a timeout is not a failure: the frame waits in the Client's
  # mailbox and may still go out, so the line must not say it failed.
  defp maybe_log_send_failure(label, {:error, :timeout}) do
    Logger.warning("#{label}: Client.send timed out — delivery unknown",
      reason: inspect(:timeout)
    )
  end

  defp maybe_log_send_failure(label, {:error, reason}) do
    Logger.warning("#{label}: Client.send failed",
      reason: inspect(reason)
    )
  end

  # ---------------------------------------------------------------------------
  # #247 — /notify presence arm + live sync
  # ---------------------------------------------------------------------------

  # Arms the /notify presence watch at end-of-MOTD: reads the durable
  # list from Grappa.Notify, resolves the mechanism, sends the chunked
  # MONITOR/WATCH burst, and seeds the presence map `:unknown`. The
  # `presence_armed` latch makes a mid-session /motd's second 376 a
  # no-op. All state access via Map.get/Map.put for the standard
  # hot-reload-window safety (a live pre-#247 process state lacks the
  # keys).
  #
  # Mechanism resolution (review 2026-07-19): /notify must work
  # REGARDLESS of 005 — many bahamut forks support the WATCH command
  # but omit the `WATCH=` token. An explicit advertisement wins
  # (MONITOR over WATCH); with NO advertisement we optimistically arm
  # WATCH (the target-family default) and let the 421
  # ERR_UNKNOWNCOMMAND handler fall back to MONITOR, then to `:none`
  # (see `{:presence_command_unknown, _}` in apply_effects). The
  # resolved pick is cached on `state.presence_mechanism` so live
  # syncs don't re-derive it; a reconnect is a fresh process, so an
  # 005-less server costs at most two probe lines per connect.
  @spec arm_presence(t()) :: t()
  defp arm_presence(state) do
    if Map.get(state, :presence_armed, false) do
      state
    else
      # S3 (#364) — degrade-aware read: a saturated SQLite pool at a reconnect
      # storm must NOT crash the session (the slow-DB→disconnect class #336
      # closed for persist). On {:error, :unavailable} leave presence_armed
      # false so a later /notify sync or the next reconnect re-attempts.
      case Grappa.Notify.list_available(state.subject, state.network_id) do
        {:ok, entries} -> arm_presence_with(state, entries)
        {:error, :unavailable} -> state
      end
    end
  end

  # Arm the resolved mechanism for the watch-list entries + seed the presence
  # map. Split out of `arm_presence/1` so the mechanism-resolution `case` stays
  # within the max-2 nesting depth (Credo).
  @spec arm_presence_with(t(), [Grappa.Notify.Entry.t()]) :: t()
  defp arm_presence_with(state, entries) do
    nicks = Enum.map(entries, & &1.nick)

    mechanism =
      case presence_mechanism(state) do
        :none -> {:watch, :unlimited}
        advertised -> advertised
      end

    send_arm_burst(state, mechanism, nicks)

    state
    |> Map.put(:presence, Presence.seed(nicks))
    |> Map.put(:presence_armed, true)
    |> Map.put(:presence_mechanism, mechanism)
  end

  # #1946 — the ISON polling loop. Three small functions rather than one, so
  # each has exactly one reason to exist.
  #
  # ## Why a timer here, and not a process
  #
  # The presence map is already this GenServer's state and the socket is
  # already its own, so a separate process would need both handed to it and
  # would widen the crash boundary for nothing. `Process.send_after/3` into our
  # own mailbox keeps per-session state in the per-session process, which is
  # the alignment rule.
  #
  # ## Why the interval scales
  #
  # A sweep costs roughly 2 penalty-seconds per line on IRCnet (measured in its
  # source; see `Presence.poll_interval_ms/1`), so a longer list must poll less
  # often or it eats its own flood budget.
  #
  # ## Why an empty list arms nothing
  #
  # Most sessions watch nobody. `poll_interval_ms/1` returns `nil` there and no
  # timer exists at all — not a timer that wakes to discover it has no work.
  @spec start_presence_poll(t()) :: t()
  defp start_presence_poll(state) do
    state
    |> cancel_presence_poll()
    |> schedule_presence_poll()
  end

  @spec schedule_presence_poll(t()) :: t()
  defp schedule_presence_poll(state) do
    case state |> Map.get(:presence, %{}) |> map_size() |> Presence.poll_interval_ms() do
      nil ->
        Map.put(state, :presence_poll_ref, nil)

      interval ->
        ref = Process.send_after(self(), :presence_poll, interval)
        Map.put(state, :presence_poll_ref, ref)
    end
  end

  @spec cancel_presence_poll(t()) :: t()
  defp cancel_presence_poll(state) do
    case Map.get(state, :presence_poll_ref) do
      nil ->
        state

      ref ->
        # Discarded, not matched: `cancel_timer/1` answers `false` for a timer
        # that already fired or was already cancelled, and that is a normal
        # race here (a tick in the mailbox while a live /notify re-schedules),
        # not a fault. An earlier spelling returned that `false` AS the state.
        _ = Process.cancel_timer(ref)
        Map.put(state, :presence_poll_ref, nil)
    end
  end

  # One sweep: send every chunk, record how many replies to expect, re-arm.
  #
  # A sweep still in flight when the next tick fires is DISCARDED rather than
  # merged — an incomplete sweep must diff nothing, because ISON's reply
  # carries only the online nicks and IRCnet truncates the tail in silence
  # (`Presence.poll_commands/1` documents the buffer). Deriving offline from a
  # partial answer would invent departures, so the rule is: complete, or
  # nothing.
  @spec run_presence_sweep(t()) :: t()
  defp run_presence_sweep(state) do
    nicks = state |> Map.get(:presence, %{}) |> Map.keys()

    case Presence.poll_commands(nicks) do
      [] ->
        state |> Map.put(:presence_sweep, nil) |> schedule_presence_poll()

      commands ->
        for line <- commands do
          maybe_log_send_failure("presence_poll", Client.send_raw(state.client, line))
        end

        state
        |> Map.put(:presence_sweep, %{
          expected: length(commands),
          received: 0,
          online: []
        })
        |> schedule_presence_poll()
    end
  end

  @spec send_arm_burst(t(), ISupport.presence_mechanism(), [String.t()]) :: :ok
  defp send_arm_burst(_, _, []), do: :ok

  defp send_arm_burst(state, mechanism, nicks) do
    for line <- Presence.arm_commands(mechanism, nicks) do
      maybe_log_send_failure("presence_arm", Client.send_raw(state.client, line))
    end

    :ok
  end

  # Live `/notify add|del|clear` sync while connected (the reconnect
  # path re-arms from the DB instead). Diffs are computed by the caller
  # (the notify controller knows which nicks changed); this just
  # translates them upstream and keeps the map in step. No-op sends
  # when the watch was never armed (pre-MOTD or parked session): the
  # eventual arm reads the DB list, which already carries the change.
  @spec sync_presence(t(), [String.t()], [String.t()]) :: t()
  defp sync_presence(state, added, removed) do
    mechanism = Map.get(state, :presence_mechanism) || presence_mechanism(state)

    :ok =
      if Map.get(state, :presence_armed, false) and mechanism != :none do
        send_sync_lines(state, mechanism, added, removed)
      else
        :ok
      end

    next_map =
      state
      |> Map.get(:presence, %{})
      |> Presence.track(added)
      |> Presence.untrack(removed)

    next_state = Map.put(state, :presence, next_map)

    # #1946 — on ISON the cadence is a function of the LIST SIZE, and the
    # empty list arms no timer at all. So a live add/del must re-schedule:
    # going 0 → N has to create the timer `poll_interval_ms(0)` refused, and
    # crossing a chunk boundary has to slow the sweep down before it starts
    # eating the flood budget. Cheap and idempotent — one cancel, one arm.
    if mechanism == :ison, do: start_presence_poll(next_state), else: next_state
  end

  # #378 — see the `{:peer_nick_renamed, _}` arm. `Map.get` with a default
  # because `:presence` only exists on state once the watch armed; a rename
  # observed before end-of-MOTD has nothing to demote.
  @spec reset_presence_for(t(), String.t()) :: t()
  defp reset_presence_for(state, nick) do
    Map.put(state, :presence, Presence.reset(Map.get(state, :presence, %{}), nick))
  end

  @spec send_sync_lines(t(), ISupport.presence_mechanism(), [String.t()], [String.t()]) :: :ok
  defp send_sync_lines(state, mechanism, added, removed) do
    for line <- Presence.add_commands(mechanism, added) do
      maybe_log_send_failure("presence_sync", Client.send_raw(state.client, line))
    end

    for line <- Presence.remove_commands(mechanism, removed) do
      maybe_log_send_failure("presence_sync", Client.send_raw(state.client, line))
    end

    :ok
  end

  @spec presence_mechanism(t()) :: ISupport.presence_mechanism()
  defp presence_mechanism(state) do
    ISupport.presence_mechanism(Map.get(state, :isupport, ISupport.default()))
  end

  # C8: aggregate mentions during the away interval and broadcast
  # `mentions_bundle` on the user-level PubSub topic when matches exist, or
  # when the window was too large to scan whole (issue 2419).
  # Only runs for user sessions (not visitors); silently skips when
  # `started_at` is nil (present state — should not happen in normal flow
  # but guards against double-unset edge cases).
  #
  # issue 2427 — a muted conversation contributes nothing, through the push
  # path's own `PushTriggers.muted?/3` and the prefs reader that drops elapsed
  # snoozes. The mute is applied HERE, not inside `Mentions.aggregate_mentions/6`:
  # "is this row a mention" is the row rule the per-window badge shares, and
  # that badge deliberately keeps counting a muted window (cic dims it, #1077).
  # The broadcast gate reads the list after the mute, so an away whose only
  # mentions were muted announces nothing unless it is also truncated. Muted
  # rows still count toward the scan cap: they are loaded before they are
  # dropped. The mutes are read ONCE, at the return, not as each row arrived:
  # a snooze that ran out during the away lets its mentions in, and a mute set
  # during the away keeps out mentions push may already have delivered.
  @spec maybe_broadcast_mentions_bundle(t()) :: :ok
  defp maybe_broadcast_mentions_bundle(%{subject: {:user, user_id}} = state)
       when is_binary(user_id) do
    case AwayState.started_at(state.away_state) do
      nil ->
        :ok

      started_at ->
        away_start_ms = DateTime.to_unix(started_at, :millisecond)
        away_end_ms = System.system_time(:millisecond)
        watchlist = UserSettings.get_highlight_patterns({:user, user_id})
        prefs = UserSettings.get_notification_prefs({:user, user_id})

        %{messages: mentions, truncated: truncated} =
          Mentions.aggregate_mentions(
            user_id,
            state.network_id,
            away_start_ms,
            away_end_ms,
            watchlist,
            state.nick
          )

        messages = Enum.reject(mentions, &PushTriggers.muted?(&1, state.network_slug, prefs))

        # issue 2419 — a truncated window broadcasts even with no match in
        # the part that was scanned: its older part may still hold mentions,
        # and staying silent would hide that.
        if messages != [] or truncated do
          away_started_iso = DateTime.to_iso8601(started_at)
          away_ended_iso = DateTime.to_iso8601(DateTime.utc_now())

          :ok =
            Broadcaster.to_user(
              state,
              SessionWire.mentions_bundle(
                state.network_slug,
                away_started_iso,
                away_ended_iso,
                AwayState.reason(state.away_state),
                messages,
                truncated
              )
            )
        end

        :ok
    end
  end

  defp maybe_broadcast_mentions_bundle(_), do: :ok
end
