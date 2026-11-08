defmodule Grappa.Session do
  @moduledoc """
  Public facade for the per-(subject, network) IRC session GenServer
  (`Grappa.Session.Server`). Callers spawn sessions via
  `start_session/3` and look them up by `(subject, network_id)` via
  `whereis/2`.

  ## Subject-tuple identity (Task 6.5)

  A `subject` is a tagged tuple — `{:user, Ecto.UUID.t()}` or
  `{:visitor, Ecto.UUID.t()}` — that identifies who owns the session.
  Both halves of the registry key are internal identifiers (the
  tagged UUID + the integer network FK) that every authn'd request
  handler already has on `conn.assigns`. Sessions for the same
  `network_id` but different subject kinds (a real user and a
  self-service visitor on the same upstream network) coexist on the
  shared `Grappa.SessionRegistry` without key collision — the tag is
  the discriminator.

  Sessions are registered in `Grappa.SessionRegistry` (a `:unique`
  Registry declared in the application supervision tree) under
  `registry_key/2`. They run as `:transient`
  children of `Grappa.SessionSupervisor` (a `DynamicSupervisor`), so
  abnormal exits trigger a restart while clean shutdowns do not.

  This module is intentionally thin — no business logic. It exists to:

    1. Own the registry key and every read of the registry: the key is
       `registry_key/2`, and every scan of `Grappa.SessionRegistry`
       builds its match-spec head with the same private builder.
       `list_live/0`, `count_live/2`, `live_counts_by_network/0` and
       `count_by_user/0` are the shared scans; `registered_holders/3`
       keeps its own head because it filters on the entry value
       (issue 2696).
    2. Hide the `DynamicSupervisor` + `child_spec` plumbing from
       `Grappa.Bootstrap` and from any future REST/WS surface that
       wants to inspect or terminate a session.

  ## Cluster 2 — A2 cycle inversion

  `start_session/3` takes `(subject, network_id, opts)` where `opts`
  is the fully-resolved primitive plan — no `Credential` / `Network`
  / `Server` / `Visitor` struct refs cross the Session boundary.
  `Grappa.Networks.SessionPlan.resolve/1` (user-side) and
  `Grappa.Visitors.SessionPlan.resolve/1` (visitor-side) are the
  canonical producers of that plan; `Bootstrap` threads the resolved
  opts in. That struct-ref ban IS the invariant, and it is what the
  `Boundary` deps below enforce.

  It does NOT mean `init/1` performs no DB reads. Both producers also
  inject a `refresh_plan` closure, and `Server.init/1` invokes it, so
  each spawn AND each `:transient` restart re-resolves the plan from
  the DB inside the Session process. Deliberate on both counts: the
  respawn door needs live truth (the 2026-05-27 zombie class) and the
  #93 endpoint ring reads a failure counter that is authoritative only
  there; and it is SYNCHRONOUS because `init/1`'s `:ignore` is the
  spawn door's only synchronous "subject no longer viable" signal —
  `Grappa.SpawnOrchestrator` maps it to `{:ok, :ignored}` and
  `Bootstrap` counts it, so deferring the re-resolve to
  `handle_continue` would turn a reported failure into a silent death.
  `init/1` reads the subject's settings there too (issue 2463), for the
  first of those reasons: a restart must come back on what is stored,
  not on what the cached child spec froze at spawn.

  Two consequences stay open. On the SPAWN door the re-resolve
  duplicates the resolution its caller performed microseconds earlier
  — measured at nine queries against the caller's six, so Bootstrap
  pays fifteen per credential where six would do — and one closure
  cannot tell the two doors apart. And `Boundary` is
  structurally blind to this class: a closure built in `Networks` or
  `Visitors` and invoked here carries no module reference for a
  compile-time checker to see, which is why the deps list below omits
  `Repo` and `Networks` while those reads happen. `Accounts` IS declared,
  since issue 2597, because `Session.Server` also calls
  `Accounts.last_known_ip/1` directly (see its comment in the list).
  """

  # `Server` is NOT exported (issue 2696): callers go through this facade
  # (`start_session/3`, `send_*`, `whereis/2`), and a test that needs a
  # session-shaped registration uses `registry_key/2`. Plain test `.exs`
  # files are outside every Boundary, so they may still name `Server`.
  use Boundary,
    top_level?: true,
    deps: [
      # Issue 2597 — a WHOIS bundle answered to an IRC operator or a grappa
      # admin names where the grappa user holding the nick connects from:
      # `Session.Server` reads that user's newest login address with
      # `Accounts.last_known_ip/1` when no socket of theirs is live, beside
      # the `Avatars.get/2` read the same drain already makes. Forward edge:
      # Accounts takes no Session dep, so no Boundary cycle.
      Grappa.Accounts,
      # M3b — `EventRouter.maybe_query_avatar/2` dispatches
      # `Avatars.fetch_and_cache/3` inside a detached
      # `Task.Supervisor.start_child`; `Session.Server` reads
      # `Avatars.get/2` to seed `whois_bundle`'s `avatar_url` synchronously.
      Grappa.Avatars,
      Grappa.ChannelDirectory,
      # issue 2089 — `Session.DccOffers` mints its in-memory offer handles
      # with `Dcc.mint_slug/0`, and `Session.Server` spools the drained
      # bytes. `Grappa.Dcc.Report` is a SEPARATE top-level boundary (every
      # `Grappa.Dcc.*` submodule is one), so naming the context does not
      # reach it — the display-name projection needs its own edge.
      Grappa.Dcc,
      Grappa.Dcc.Policy,
      Grappa.Dcc.Report,
      Grappa.Dcc.Transfer,
      # issue 2430 — `Session.Server` queues each whole inbound E2E message
      # and sweeps what expired; `Session.Wire` renders an entry.
      Grappa.E2eInbox,
      # issue 2430 — `Session.Server` answers a KEYREQ from the hosted bundle.
      Grappa.E2eKeys,
      # issue 2486 — `Session.Server` keeps the consent to an encrypted chat
      # (REQUEST/ACCEPT/REFUSE/CANCEL) and sweeps the requests that lapsed.
      Grappa.E2eRequests,
      Grappa.IRC,
      Grappa.Log,
      Grappa.Mentions,
      # #543 INC-6 — Session.Server acquires/releases the derived source alias
      # around the upstream connect. A Session→Net edge (forward): the manager
      # takes NO Session dep (its live-holder source is an injected fn), so no
      # Boundary cycle.
      Grappa.Net.SourceAliasManager,
      Grappa.PubSub,
      Grappa.Push,
      Grappa.QueryWindows,
      # M2 — `TokenBucket.take/4` rate-limits the lazy outbound CTCP
      # USERINFO query (`EventRouter.maybe_query_userinfo/2`), the #340
      # "per-(subject, network) send token bucket" use case the
      # architecture doc already names — this is its first real caller.
      Grappa.RateLimit,
      Grappa.Scrollback,
      # issue 2359 — `Session.Server.resolve_auto_away_debounce/1` resolves
      # "no preference" over the admin-tunable SITE default. Forward edge:
      # ServerSettings takes no Session dep (it owns the boot fallback for
      # exactly that reason), so no Boundary cycle.
      Grappa.ServerSettings,
      # #1398 §7 — `Backoff` was an EXPORT of this boundary; it is now a leaf
      # of its own, so `Session.Server`'s four `Backoff.*` calls need it as a
      # dep like any other sibling. A leaf that leaves `exports:` enters
      # `deps:` — the same trade #1399 made for the identity schemas.
      Grappa.Session.Backoff,
      Grappa.SessionLog,
      Grappa.Subject,
      Grappa.Notify,
      # Issue 2693 — `Server`, `Wire` and `WindowState` build their closed-set
      # types with `Typespec.union/1`, a call made at compile time from the
      # module body.
      Grappa.Typespec,
      Grappa.UserSettings,
      Grappa.Version,
      Grappa.WindowCounts,
      # Issue 2597 — the same drain reads the live sockets' addresses with
      # `WSPresence.client_ips/1`. WSPresence reaches sessions only through
      # PubSub, never a call, so a call from a session cannot deadlock it.
      Grappa.WSPresence
    ],
    # NSInterceptor is exported for its `vet_password/2` ALONE (#124): the
    # per-network password field is a second door onto the same credential
    # secret the on-wire `SET PASSWD` rotates, and both must refuse exactly
    # what Azzurra's services refuse. Sharing the one chain beats a copy that
    # drifts. It is a pure module with no process or state behind it.
    exports: [NSInterceptor, Wire]

  alias Grappa.{E2eInbox, E2eKeys, E2eRequests}
  alias Grappa.IRC.{AuthFSM, CTCP, E2e, Identifier, Ignore}
  alias Grappa.Session.{Deps, E2ePacer, FloodAllowance, ISupport, KickRejoin, Server, Wire}

  require Logger

  # `stop_session/2` synchronisation budgets. The `:DOWN` window is the
  # OTP `terminate_child` round-trip plus a `terminate/2` callback ceiling;
  # the Registry-unregister window is the BEAM scheduler swap to drain the
  # Registry process's own `{:DOWN, ...}` mailbox entry — a CORPSE-only
  # wait since #854. A key held by a *live* pid is not cleanup lag, it is
  # a supervisor restart that refilled the key, and no amount of polling
  # frees it; pre-#854 the poll could not tell the two apart, so it burned
  # its full 500 ms against a restarted session and then returned `:ok`
  # with its post-condition unmet (measured: 63 leaked sessions across a
  # 15-run batch, plateau band tracking this constant).
  @stop_down_timeout_ms 5_000
  @registry_unregister_attempts 100
  @registry_unregister_poll_ms 5

  # How many times a stop re-terminates a key that a restart refilled
  # under it. One round covers the measured case (an abnormal exit
  # restarts the child exactly once); the spares cover a restart that
  # lands after `flush_pending_restarts/0`. Bounded on purpose: a session
  # respawning faster than we can stop it must end in a loud log, not an
  # unbounded chase.
  @stop_chase_rounds 3

  @typedoc """
  Tagged identifier for a session owner — a registered user or a
  self-service visitor. The tag is the discriminator on the shared
  `Grappa.SessionRegistry` so `(user, network_id)` and
  `(visitor, network_id)` for the same `network_id` and even the
  same UUID never collide.
  """
  @type subject :: Grappa.Subject.t()

  # Issue 2696 — the registry key's tag, written once: `key/2` builds every
  # key and every match-spec head from it, and the `registry_key()` type
  # reads it.
  @registry_key_tag :session

  @typedoc """
  A session's key in `Grappa.SessionRegistry`. Build it with
  `registry_key/2`; never spell the tuple at a call site.
  """
  @type registry_key :: {unquote(@registry_key_tag), subject(), integer()}

  @typedoc """
  #1088 — the connection an informational reply is addressed to: the
  `socket_ref` `GrappaWeb.UserSocket.connect/3` minted for the WebSocket
  that issued the command, or `nil` when no live connection owns the
  request.

  Every `send_*` verb whose answer arrives asynchronously as a modal or
  card (`/who`, `/names`, `/whois`, `/whowas`, `/banlist`, `/info`,
  `/version`, `/motd`, `/admin`, `/links`) carries one: it rides the
  session's `*_pending` accumulator, which is the only place that already
  correlates a request with the reply the ircd sends back minutes of
  numerics later. `nil` degrades to the per-user fan-out — see
  `Grappa.Session.Broadcaster.to_requester/3` for both directions.

  NOT a subject, NOT a credential, and NOT `Grappa.ClientId`: it
  identifies one transport, which is precisely the dimension the
  user-rooted topic vocabulary lacks.
  """
  @type reply_to :: String.t() | nil

  @typedoc """
  REV-E (H11): the dead-socket / closed-mid-write error shape that any
  `Session.send_*` wrapper can return once the Session.Server's
  underlying `IRC.Client.send_*` call observes a dead socket. Mirrors
  the transport-error half of `IRC.Client`'s `send_result` type —
  all atoms (`:inet.posix()` per OTP is a set of atom error codes
  like `:einval`). Pre-REV-E this shape was hidden by `:ok =
  Client.send_*` strict-binds that MatchError-crashed Session.Server;
  post-REV-E it propagates cleanly through the wrappers to whichever
  caller surfaces upstream send failures (controllers map to 5xx;
  GrappaChannel's `dispatch_subject_verb` maps to a typed
  `upstream_unavailable` reply).

  `:timeout` here is the Session.Server's own write to its Client not
  answering in time (issue 2370) — the same atom, and the same 504, as
  the REST → Session.Server call timing out: in both cases the outcome
  is unknown, not refused.

  `:not_registered` (issue 2728) is the session refusing BEFORE any write:
  the network has not registered us yet (no Client, or no 001), and an ircd
  drops every non-registration line from an unregistered client with 451.
  Nothing was persisted or sent, so a caller may retry once connected
  (REST 503 / channel `not_registered`).
  """
  @type send_transport_error :: :not_registered | :no_socket | :closed | :timeout | :inet.posix()

  @typedoc """
  issue 2430 — every way `send_e2e/8` refuses a message, named once so
  its REST door states the same set.
  """
  @type e2e_send_error ::
          :no_session
          | :not_registered
          | :no_socket
          | :timeout
          | :invalid_line
          | :bad_request
          | :unknown_device
          | :too_large
          | :rate_limited
          | :too_late

  @typedoc """
  issue 2486 — every way the consent doors (`ask_e2e/5`, `answer_e2e/5`,
  `dismiss_e2e/4`) refuse, named once so their REST door states the same
  set.
  """
  @type e2e_consent_error ::
          :no_session
          | :not_registered
          | :no_socket
          | :timeout
          | :invalid_line
          | :bad_request
          | :unknown_device
          | :not_found
          | :request_state
          | :too_large
          | :rate_limited
          | :requests_full
          | :db_unavailable

  @typedoc """
  issue 2430 S1 — every way `copy_e2e/6` refuses a copy, named once so its
  REST door states the same set.
  """
  @type e2e_copy_error ::
          :no_session
          | :timeout
          | :bad_request
          | :too_large
          | :same_device
          | :unknown_device
          | :not_found
          | :inbox_full
          | :removed_device
          | :db_unavailable

  @typedoc """
  Per-channel member entry as returned by `list_members/3`. The
  per-row shape is the canonical contract that the WS
  `members_seeded` event AND the REST `/members` snapshot both
  surface — `GrappaWeb.MembersJSON` and `Grappa.Session.Wire.members_seeded/3`
  rely on it.

  M2 — `:gender` is optional (absent for a peer whose CTCP USERINFO was
  never queried/answered, e.g. `show_peer_profiles` off): the
  `Session.Server` caller merges it in from `peer_profile_cache` before
  building this map, `Wire.member/1` projects it through unchanged.
  `:male | :female | :nonbinary | nil` is deliberately NOT
  `Grappa.Networks.Credential.gender()` — same Boundary rule
  `Session.Server.profile()` already documents (Session must not
  statically depend on Networks).
  """
  @type member :: %{
          required(:nick) => String.t(),
          required(:modes) => [String.t()],
          optional(:gender) => :male | :female | :nonbinary | nil
        }

  defguardp is_subject(s)
            when is_tuple(s) and tuple_size(s) == 2 and
                   (elem(s, 0) == :user or elem(s, 0) == :visitor) and
                   is_binary(elem(s, 1))

  @typedoc """
  Pre-resolved primitive opts consumed by `start_session/3` and
  `Grappa.Session.Server`'s `init/1` callback.

  Produced canonically by `Grappa.Networks.SessionPlan.resolve/1`
  (user) or `Grappa.Visitors.SessionPlan.resolve/1` (visitor); the
  field set is the single source of truth for what the Session
  boundary needs to start an upstream IRC connection — adding a
  field requires extending this type AND the producing
  `SessionPlan.resolve/1` AND the Server state struct in lockstep.

  `subject_label` is the opaque PubSub topic root — `user.name` for
  users, `"visitor:" <> visitor.id` for visitors. The Topic module
  treats it as an opaque string so the topic shape stays unchanged
  regardless of subject kind.
  """
  @type start_opts :: %{
          required(:subject) => subject(),
          required(:subject_label) => String.t(),
          required(:network_slug) => String.t(),
          # GH #388 — the network's operator-set NickServ services flavour
          # (mirrors `Grappa.Networks.Network.services_flavor/0`; typed as a
          # bare atom to avoid a Session → Networks Boundary cycle). Drives
          # the per-flavour registered-umode letter in
          # `Grappa.Session.IdentityState`. Optional: pure session tests and
          # any plan predating #388 omit it and inherit the lowercase default.
          optional(:services_flavor) => atom() | nil,
          required(:nick) => String.t(),
          required(:ident) => String.t(),
          required(:realname) => String.t(),
          required(:sasl_user) => String.t(),
          required(:auth_method) => AuthFSM.auth_method(),
          required(:password) => String.t() | nil,
          # GH #1044 — the server `PASS`, the credential's second secret.
          # OPTIONAL, like `:tls_verify` below and for the same reason: a plan
          # map built before this slice (a live process across a hot reload, a
          # hand-built test plan) carries no such key, and `client_opts/1`
          # reads it with a nil default — which is what every row meant before
          # the slot was read at all.
          optional(:server_pass) => String.t() | nil,
          required(:autojoin_channels) => [String.t()],
          required(:host) => String.t(),
          required(:port) => :inet.port_number(),
          required(:tls) => boolean(),
          # #1677 — per-server certificate-verification posture, threaded off
          # the SAME `%Server{}` row as `:tls`. REQUIRED here, and that is not
          # the same call as the `optional(:tls_verify)` on
          # `Grappa.Session.Server.init_opts/0`: `base_plan/6` is the single
          # build site for BOTH the user and visitor plans and always sets it,
          # so `required` states what a plan actually IS — while the SERVER
          # tolerates its absence so an opts map in flight across a hot reload
          # cannot park a session. The asymmetry is one-way safe: a required
          # map satisfies the optional one, and the server's fallback is the
          # STRICT posture.
          required(:tls_verify) => boolean(),
          required(:source_address) => String.t() | nil,
          # #543 INC-6 — the derived `::cb` source alias the session acquires/
          # releases for its upstream lifetime (equals `source_address` when
          # derived), or absent/nil for a non-derived source. Set by
          # `Networks.SessionPlan.base_plan/6` via `Vhosts.derived_source?/2`.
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
          # #581 — visitor-only /recover secret reader (the visitor plan injects
          # it; user plans omit it). Twin of the `init_opts` entry in
          # `Grappa.Session.Server` — MUST stay in sync (a build_plan map with a
          # key absent here fails `resolve/2`'s `{:ok, start_opts()}` spec →
          # dialyzer `missing_range` cascade across every resolve consumer).
          optional(:recover_source) => Deps.recover_source(),
          # GH #417 — persist/restore the EXPLICIT away across crash/reconnect
          # (user-only; the visitor plan omits both). Kept in sync with the
          # `Grappa.Session.Server.start_opts/0` twin.
          optional(:away_persister) => Deps.away_persister(),
          optional(:restored_away) => Server.restored_away(),
          # KVIrc-style CTCP USERINFO profile — BOTH subjects (unlike away).
          # Kept in sync with the `Grappa.Session.Server.init_opts/0` twin.
          optional(:restored_profile) => Server.profile(),
          # Issue 2657 — the kick-rejoin opt-in, BOTH subjects. Kept in sync
          # with the `Grappa.Session.Server.init_opts/0` twin.
          optional(:restored_kick_rejoin) => KickRejoin.config(),
          # M3a — the credential's own avatar, absolute URL or nil. Same
          # both-subjects, kept-in-sync-with-the-Server-twin shape as
          # `:restored_profile` above.
          optional(:restored_avatar_url) => String.t() | nil,
          # issue 2137 — REQUIRED, not optional. Both producers inject it and
          # `Grappa.Session.Deps.refresh!/2` refuses a plan without it, so the
          # typespec now says what the door enforces. It is also the one place
          # Dialyzer can see this closure at all: the value is a bare function,
          # invisible to `Boundary` by construction.
          required(:refresh_plan) => Server.refresh_plan_check(),
          # GH #189 — on-connect perform list + its `$oper_pass` secret,
          # decrypted plaintext from the credential (nil when unset). Set by
          # `SessionPlan.base_plan/6` for BOTH subjects; run at 001 by
          # `Session.Server` before the built-in identify and before autojoin.
          # `$nickserv_pass` has no key of its own since #124 — it expands from
          # the credential password, threaded as `:password`.
          optional(:perform_list) => String.t() | nil,
          optional(:oper_pass) => String.t() | nil,
          # issue 2656 — the keepnick switch, set by `SessionPlan.base_plan/6`
          # for BOTH subjects. Kept in sync with the `Grappa.Session.Server`
          # twin; omitted means off.
          optional(:keep_nick) => boolean()
        }

  @doc """
  Spawns a `Grappa.Session.Server` under `Grappa.SessionSupervisor`
  for `(subject, network_id)` with the pre-resolved `opts` plan.

  Returns whatever `DynamicSupervisor.start_child/2` returns —
  `{:ok, pid}` on success, `{:error, {:already_started, pid}}` if a
  session for the same key is already registered, or `{:error,
  reason}` on init failure (upstream connection refused, etc.).

  The positional `subject` argument is validated against
  `opts.subject` — they must match. The redundancy is intentional:
  the second positional keeps signature symmetry with
  `whereis/2` / `stop_session/2` / `send_*`, which don't take an
  opts map and so can't carry the subject inside one.
  """
  @spec start_session(subject(), integer(), start_opts()) ::
          DynamicSupervisor.on_start_child()
  def start_session(subject, network_id, opts)
      when is_subject(subject) and is_integer(network_id) and is_map(opts) do
    ^subject = Map.fetch!(opts, :subject)

    # The subject's settings (auto-away window / reason / nick suffix,
    # `show_peer_profiles`, the `/ignore` list) are NOT resolved here:
    # `Server.init/1` reads them on every start. Resolving them into these
    # opts froze them into the child spec, so a `:transient` restart came
    # back on the spawn-time values (issue 2463).
    full_opts = Map.put(opts, :network_id, network_id)

    DynamicSupervisor.start_child(
      Grappa.SessionSupervisor,
      {Server, full_opts}
    )
  end

  @doc """
  Returns the pid of the session for `(subject, network_id)`, or
  `nil` if no such session is registered.
  """
  @spec whereis(subject(), integer()) :: pid() | nil
  def whereis(subject, network_id) when is_subject(subject) and is_integer(network_id) do
    case Registry.lookup(Grappa.SessionRegistry, registry_key(subject, network_id)) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc """
  Returns the `Grappa.SessionRegistry` key for `(subject, network_id)`.

  The one source of the key (issue 2696): `Session.Server` registers under
  it, `whereis/2` and `current_nick/2` look it up, and the registry scans
  below (`list_live/0`, `count_live/2`, `live_counts_by_network/0`,
  `count_by_user/0`) build their match-spec heads with the same private
  builder. A match spec cannot call a function, but a head is data built at
  run time, so the tuple is written once and every reader moves with it. The
  tagged `subject` keeps a user's and a visitor's session on the same
  `network_id` apart.

  A test that needs a session-shaped registration registers under this key
  rather than a literal tuple, so a key change cannot leave it registering
  something no reader sees.
  """
  @spec registry_key(subject(), integer()) :: registry_key()
  def registry_key(subject, network_id) when is_subject(subject) and is_integer(network_id),
    do: key(subject, network_id)

  # Issue 2696 — the one builder of the key. `registry_key/2` passes values;
  # a match-spec head passes match variables (`:"$1"`) or `:_`.
  defp key(subject, network_id), do: {@registry_key_tag, subject, network_id}

  @doc """
  Every live session on this node, as `{subject, network_id, pid}`.

  One `Registry.select/2` over `Grappa.SessionRegistry`. No session is
  messaged, so a wedged mailbox cannot stall it; a caller that wants a
  session's state asks the pid itself (`Grappa.LiveIntrospection`).
  """
  @spec list_live() :: [{subject(), integer(), pid()}]
  def list_live do
    Registry.select(Grappa.SessionRegistry, [
      {{key(:"$1", :"$2"), :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
  end

  @doc """
  How many live sessions of `subject_kind` run on `network_id`.

  This is the count `Grappa.Admission` holds against a network's per-kind
  session cap. One `Registry.count_select/2`; no session is messaged.
  """
  @spec count_live(integer(), :user | :visitor) :: non_neg_integer()
  def count_live(network_id, subject_kind)
      when is_integer(network_id) and subject_kind in [:user, :visitor] do
    Registry.count_select(Grappa.SessionRegistry, [
      {{key({subject_kind, :_}, network_id), :_, :_}, [], [true]}
    ])
  end

  @doc """
  Live sessions per `{network_id, subject_kind}`, for every network, in one
  `Registry.select/2` scan. A pair with no live session is absent.
  `Grappa.Admission.live_counts_by_network/0` shapes this for the admin wire.
  """
  @spec live_counts_by_network() :: %{{integer(), :user | :visitor} => pos_integer()}
  def live_counts_by_network do
    Grappa.SessionRegistry
    |> Registry.select([{{key({:"$1", :_}, :"$2"), :_, :_}, [], [{{:"$2", :"$1"}}]}])
    |> Enum.frequencies()
  end

  @doc """
  Live user sessions per user id, across networks, in one
  `Registry.select/2` scan. Visitor sessions are not counted. A user with no
  live session is absent.
  """
  @spec count_by_user() :: %{Ecto.UUID.t() => pos_integer()}
  def count_by_user do
    Grappa.SessionRegistry
    |> Registry.select([{{key({:user, :"$1"}, :_), :_, :_}, [], [:"$1"]}])
    |> Enum.frequencies()
  end

  @doc """
  Tells every live `Session.Server` on this node that the admin changed
  the auto-away SITE default (issue 2359, ruling: LIVE).

  Each session re-resolves its own window — its subject's preference over
  the site default — and adopts it only when it differs, so a session
  whose user set their own delay is left exactly as it was, timer
  included. Fire-and-forget: the signal carries no value, because the
  value a session needs depends on a preference only the session's
  subject owns. A session that restarts later reads the stored value in
  `init/1` (issue 2463), so it needs no signal.
  """
  @spec reapply_auto_away_site_default() :: :ok
  def reapply_auto_away_site_default do
    Enum.each(list_live(), fn {_, _, pid} -> send(pid, :auto_away_site_default_changed) end)
  end

  @doc """
  Every derived `::cb` source alias currently held by a live `Session.Server`
  on this node, de-duplicated (#543 INC-6).

  Each session that binds a derived source registers itself under that address
  in the `Grappa.SourceAliasHolders` `:duplicate` Registry (many NAT-collapsed
  sessions sharing one `/64` → many entries under one address key), and the
  BEAM auto-removes the entry when the session dies. This is a PURE ETS read —
  no per-pid `GenServer.call`, so no timeout window and no wedged-mailbox blind
  spot: it cannot mis-report a live holder as gone.

  `Grappa.Net.SourceAliasManager` reads this (via the injected `held_source_fn`)
  at reconcile to rebuild its held set AFTER its own restart, so a manager
  crash never releases an alias out from under a live upstream socket. INC-7's
  prefix-impact scan reuses it as the single live-holder source.
  """
  @spec live_derived_sources() :: [String.t()]
  def live_derived_sources do
    Grappa.SourceAliasHolders
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.uniq()
  end

  @doc """
  Triggers an upstream `LIST` channel-directory refresh on the live
  session for `(subject, network_id)` (#84).

  The Session.Server puts `LIST` on the wire and arms a watchdog timer;
  the streamed 321/322/323 numerics buffer the capture in memory, and the
  323 replaces the `Grappa.ChannelDirectory` snapshot in one write. Nothing
  is nuked when the refresh starts (issue 2046) — the prior snapshot stays
  servable for the whole capture, and a stalled one leaves it untouched.
  Returns `:ok` once the refresh is in flight.

  Distinct from the `call_session/*` facades: a missing session pid maps
  to `{:error, :not_connected}` (not `:no_session`) — the directory
  surface only cares whether there's a live upstream to `LIST`. A session
  the network has not registered yet answers `{:error, :not_registered}`
  (issue 2728), like every verb that writes a line. `{:error, :already_refreshing}`
  guards against a concurrent refresh: the in-flight tracker is single-slot
  per session.
  """
  @spec refresh_directory(subject(), integer()) ::
          :ok | {:error, :not_connected | :not_registered | :already_refreshing}
  def refresh_directory(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case whereis(subject, network_id) do
      nil -> {:error, :not_connected}
      pid -> GenServer.call(pid, :refresh_directory)
    end
  end

  @doc """
  Is a channel-directory `LIST` capture streaming for `(subject,
  network_id)` right now? (issue 2046)

  Sibling of `casemapping/2` and `statusmsg_sigils/2`, and there for the
  same reason: a stateless read at the web edge needs a fact only the live
  session holds. Since the #2046 deferral a running capture writes nothing,
  so the table cannot distinguish "no snapshot, one is on the way" from "no
  snapshot, nobody asked" — this is the distinction, and
  `Grappa.ChannelDirectory.list/3` takes it as `:refreshing?`.

  No live session means no capture: `false`, never an error. The same
  answer covers a dead pid and a timed-out call, and it is the honest one —
  a capture nobody is running is not in flight. The cost of being wrong is
  bounded to a first-visit pane reading `unknown` instead of `loading`,
  which arms a refresh; it is never a stale row.
  """
  @spec directory_refreshing?(subject(), integer()) :: boolean()
  def directory_refreshing?(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :directory_refreshing?) == true
  end

  @doc """
  #581 — starts the visitor "recover my identity" sequence for
  `(subject, network_id)`: `IDENTIFY` the credential nick → wait for the
  `+r` umode → `NICK` to it (with a `RECOVER`/`RELEASE` detour if it's
  held). The ONE action path both `/recover` and the home button ride
  (A3). Acks immediately; the multi-step outcome arrives asynchronously
  as `recover_progress`/`recover_result` events on the user topic (A1) —
  this call never blocks for the sequence.

  Gating (the Server enforces, being the authority on live state):
  visitor subjects only (`:not_visitor` otherwise); a recoverable
  credential must exist (`:nothing_to_recover` — never blind-`IDENTIFY`,
  #561 pt3); an already-`+r` session has nothing to do
  (`:already_identified`); a concurrent attempt is refused
  (`:in_progress`). A missing live pid maps to `:not_connected` (same as
  `refresh_directory/2`: no upstream, nothing to recover against); a
  session the network has not registered yet answers `:not_registered`.
  """
  @spec recover_identity(subject(), integer()) ::
          :ok
          | {:error,
             :not_connected
             | :not_registered
             | :not_visitor
             | :nothing_to_recover
             | :already_identified
             | :in_progress}
  def recover_identity(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case whereis(subject, network_id) do
      nil -> {:error, :not_connected}
      pid -> GenServer.call(pid, :recover_identity)
    end
  end

  @doc """
  Stops the running `Grappa.Session.Server` for `(subject, network_id)`,
  if any. Idempotent: returns `:ok` whether or not a session was
  registered for the key.

  The post-condition is about the KEY, not about one pid: on return no
  session is registered for `(subject, network_id)` — including one a
  `:transient` restart spawned while the stop was running (#854). When
  even that cannot be achieved (something respawns the session faster
  than `@stop_chase_rounds` terminate rounds can remove it) the return
  stays `:ok` — every caller pattern-matches it and none can recover —
  but the unmet post-condition is a `Logger.error`, never silence.

  Used by `Grappa.Networks.Credentials.unbind_credential/2` to tear
  down the GenServer BEFORE the credential row is deleted (S29 H5).
  Without this, an unbind would leave the GenServer running with
  cached `state.network_id` pointing at a deleted FK; the next
  outbound PRIVMSG crashes the server, the `:transient` policy
  restarts it, init fails to load the credential row, and the cycle
  repeats every retry until something else clears the registry.
  """
  @spec stop_session(subject(), integer()) :: :ok
  def stop_session(subject, network_id) when is_subject(subject) and is_integer(network_id) do
    do_stop_session(subject, network_id)
  end

  @doc """
  Same as `stop_session/2`, but sends `QUIT :<quit_reason>` upstream
  BEFORE the supervisor stop so the peer IRC server sees a descriptive
  quit message (`vjt has quit (visitor session expired)`) instead of the
  generic `Session.Server.terminate/2` shutdown fallback
  (`grappa shutting down`, which is reserved for true bouncer-wide
  shutdown — SIGTERM, `Application.stop`).

  `Session.Server.terminate/2` still fires its own QUIT for the no-
  pre-QUIT path (`stop_session/2`), but uses the static `"grappa
  shutting down"` line. Whenever the caller knows WHY the session is
  stopping — visitor TTL reaper, web logout, admin delete-visitor,
  visitor relogin replacing a prior row — use this variant so the
  upstream message reflects intent.

  Best-effort pre-QUIT: a `:no_session` is the happy case (no live pid
  is the whole point of the stop), and a transport error (`:no_socket`,
  `:closed`, an `:inet.posix/0` atom, or `:timeout` from the GenServer
  call) means the socket already broke before we got here — all swallow
  and the supervisor stop still runs.

  `:invalid_line` is NOT swallowed: it means the caller passed bytes
  that fail `Identifier.safe_line_token?/1` (CR/LF/NUL in the reason),
  which is a programming error in the caller, not a runtime condition.
  Mirroring `Operator.best_effort_quit/2`'s loud-fail pattern so a bad
  reason crashes here with a useful match error instead of silently
  reverting to the generic shutdown line.
  """
  @spec stop_session(subject(), integer(), String.t()) :: :ok
  def stop_session(subject, network_id, quit_reason)
      when is_subject(subject) and is_integer(network_id) and is_binary(quit_reason) do
    case send_quit(subject, network_id, quit_reason) do
      :ok -> :ok
      {:error, :no_session} -> :ok
      {:error, transport} when transport != :invalid_line and is_atom(transport) -> :ok
    end

    do_stop_session(subject, network_id)
  end

  defp do_stop_session(subject, network_id) do
    stop_registered(subject, network_id, @stop_chase_rounds)
  end

  # The post-condition is about the KEY ("no session is registered for
  # `(subject, network_id)`"), not about the pid we happened to look up.
  # `Session.Server` is `restart: :transient`, so an abnormal exit — the
  # 433 ladder's `{:client_exit, {:nick_rejected, 433, _}}` is the
  # measured one (#854) — makes `Grappa.SessionSupervisor` restart the
  # child, and the restarted child re-registers the SAME key from inside
  # `GenServer.start_link/3`. Terminating one pid therefore does not free
  # the key: each round re-reads the key and terminates whoever holds it
  # now, and the last round says so out loud if the key is still taken.
  defp stop_registered(subject, network_id, rounds_left) do
    flush_pending_restarts()

    case {whereis(subject, network_id), rounds_left} do
      {nil, _} ->
        :ok

      {pid, 0} ->
        # CLAUDE.md "No silent-swallow at boundaries", and the sibling
        # `:DOWN`-timeout path below already does exactly this. Pre-#854
        # this case returned a bare `:ok`: a session survived its own
        # tear-down and nothing anywhere said so.
        Logger.error(
          "stop_session post-condition FAILED — a session is STILL registered after " <>
            "#{@stop_chase_rounds} terminate rounds; something keeps respawning it " <>
            "(subject=#{inspect(subject)} network_id=#{network_id})",
          pid: inspect(pid)
        )

        :ok

      {pid, rounds} ->
        terminate_and_await_down(pid, subject, network_id)
        wait_until_unregistered(subject, network_id, pid, @registry_unregister_attempts)
        stop_registered(subject, network_id, rounds - 1)
    end
  end

  # A `GenServer.call` into the supervisor is a MAILBOX BARRIER: the
  # supervisor handles its mailbox in order, so any `{:EXIT, child, _}` it
  # has already received — i.e. any `:transient` restart already triggered
  # — is fully applied before this returns, and the restarted child is
  # registered by then (`Session.Server.start_link/1` registers under its
  # `via` name INSIDE `GenServer.start_link/3`, so the supervisor is not
  # done restarting until the key is taken). Without the barrier,
  # `whereis/2` answers `nil` for a key a restart is about to refill
  # microseconds later and the stop returns `:ok` having freed nothing
  # (#854). `count_children/1` is the cheapest such call — the result is
  # deliberately unused, the round-trip IS the point.
  defp flush_pending_restarts do
    _ = DynamicSupervisor.count_children(Grappa.SessionSupervisor)
    :ok
  end

  defp terminate_and_await_down(pid, subject, network_id) do
    # Monitor BEFORE terminate so we never miss the DOWN — even if
    # the child dies between `whereis` and the monitor, the receive
    # below gets an immediate DOWN with reason `:noproc`.
    ref = Process.monitor(pid)

    # `terminate_child` returns `:ok | {:error, :not_found}` for a
    # `DynamicSupervisor` (the `:simple_one_for_one` error tag is
    # impossible here — only plain Supervisor in legacy strategy
    # mode emits it). The `:not_found` branch covers the race where
    # the child died between `whereis` and this call; treat both
    # branches as success since the post-condition (no session for
    # the key) is what we promise. Pattern-match explicitly so an
    # unexpected return shape from a future OTP would crash.
    case DynamicSupervisor.terminate_child(Grappa.SessionSupervisor, pid) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      @stop_down_timeout_ms ->
        # A Session that refuses to die within the budget is a
        # genuine bug (stuck `terminate/2`, runaway loop, link
        # cycle). Surface it via Logger.error — silent timeout
        # would leave the next `start_session/3` racing a zombie
        # `:already_started` against the Registry. CLAUDE.md "Use
        # infrastructure, don't bypass it." `:subject` and
        # `:network_id` are NOT in the Logger metadata allowlist
        # (see `config/config.exs`'s memory-pinned constraint —
        # canonical session context uses `:user` = subject_label
        # and `:network` = network_slug, threaded by
        # `Log.set_session_context/2`). Inline into message body
        # so allowlist stays tight.
        Logger.error(
          "session refused to die within #{@stop_down_timeout_ms}ms stop budget — " <>
            "escalating to Process.exit :kill " <>
            "(subject=#{inspect(subject)} network_id=#{network_id})",
          pid: inspect(pid)
        )

        # spec-audit cascade hunt (2026-05-26): pre-fix the function
        # demonitored and returned :ok WITHOUT killing the pid.
        # CI run 26445436191 traced the AdminEventsTest cascade
        # back here — visitor login_test's stop_session returned
        # :ok despite the Session.Server still alive in
        # reconnect-backoff (Client GenServer.call inside
        # terminate/2 hangs ~5s on a wedged socket). The zombie
        # then poisoned the SessionRegistry that the next
        # singleton-lane test (AdminEventsTest) drains in setup,
        # cascading 10+ unrelated failures.
        #
        # Fix: escalate to Process.exit/2 :kill — bypasses
        # terminate/2, guarantees the pid dies. Re-wait briefly
        # for the :DOWN so the Registry's own monitor cleanup
        # has a chance to fire before we return, then proceed to
        # wait_until_unregistered/3 below (which polls anyway).
        #
        # Note: this changes the post-condition of stop_session/2
        # from "process MAY still be alive (with Logger.error
        # noise) after 5s timeout" to "process WILL be dead". No
        # caller relied on the zombie-alive case as a feature —
        # the prior shape was always a bug.
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          1_000 ->
            # :kill is unmaskable; if we somehow still don't get
            # :DOWN, the monitor itself is wedged (BEAM bug
            # territory). Demonitor + proceed; downstream
            # wait_until_unregistered/3 will surface the leak.
            Process.demonitor(ref, [:flush])
            :ok
        end
    end
  end

  # `Process.monitor` DOWN guarantees `stopped_pid` is dead, but
  # `Grappa.SessionRegistry`'s OWN monitor on it runs in the Registry
  # process — it may not have unregistered the corpse yet. Spin a tiny
  # `Registry.lookup`-poll until the entry is gone or the budget expires;
  # without this, callers chaining `stop_session/2` → `start_session/3`
  # race a transient `:already_started` shape backed by a dead pid.
  #
  # #854: a DIFFERENT pid on the key is NOT that cleanup lag — it is a
  # `:transient` restart that refilled the key while we were stopping its
  # predecessor. Polling can never outlast a live holder, so return at
  # once and let `stop_registered/3` terminate the newcomer. Pre-fix this
  # clause was `_ ->` and the two cases were indistinguishable: the stop
  # slept out its whole budget against a session that was very much alive,
  # then reported success.
  defp wait_until_unregistered(_, _, _, 0), do: :ok

  defp wait_until_unregistered(subject, network_id, stopped_pid, attempts) do
    case whereis(subject, network_id) do
      nil ->
        :ok

      ^stopped_pid ->
        Process.sleep(@registry_unregister_poll_ms)
        wait_until_unregistered(subject, network_id, stopped_pid, attempts - 1)

      _ ->
        :ok
    end
  end

  @doc """
  Sends a PRIVMSG upstream through the session for `(subject,
  network_id)`. For non-services targets, persists a
  `Grappa.Scrollback.Message` row with `sender = session.nick`,
  broadcasts on the per-channel PubSub topic, AND writes to the
  upstream socket — atomic from the caller's view.

  PRIVMSG to a *Serv-suffixed target (NickServ / ChanServ /
  MemoServ / OperServ / BotServ / HostServ / HelpServ — the
  universal IRC services nick convention) is wire-only: the body
  is sent upstream but NOT persisted to scrollback and NOT
  broadcast over PubSub. This avoids leaking passwords (W12) and
  keeps services traffic out of the scrollback DB. The reply for
  this case is `{:ok, :no_persist}`.

  Returns `{:ok, message}` with the persisted row on success for
  channel targets, `{:ok, :no_persist}` for *Serv targets,
  `{:error, :no_session}` if no session is registered,
  `{:error, :invalid_line}` if target/body fail CRLF/NUL safety,
  or `{:error, Ecto.Changeset.t()}` on validation failure of the
  scrollback row insert.

  ## Telemetry (#357 D1)

  Emits `[:grappa, :session, :send_privmsg, :start | :stop | :exception]` via
  `:telemetry.span/3` around the `GenServer.call` round-trip. Because the span
  runs in the CALLER's process and the call blocks until the reply, its `:stop`
  `duration` is the TOTAL send latency INCLUDING the mailbox queue-wait behind
  synchronous inbound inserts (mechanism 1). Paired with the "pure insert"
  `[:grappa, :scrollback, :persist, :stop]` span (see
  `Grappa.Scrollback.Telemetry`), the gap is the head-of-line blocking. Stop
  metadata: `%{network_id, target, subject, outcome}`. The span is skipped for
  a line rejected by the CRLF/NUL guard (no send happened).
  """
  @spec send_privmsg(subject(), integer(), String.t(), String.t()) ::
          {:ok, Grappa.Scrollback.Message.t()}
          | {:ok, :no_persist}
          | {:error, :no_session | :invalid_line | send_transport_error()}
          | {:error, Ecto.Changeset.t()}
  def send_privmsg(subject, network_id, target, body)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and
             is_binary(body) do
    # CRLF/NUL check fires BEFORE the registry lookup so an injection
    # attempt against a non-existent session still surfaces as
    # :invalid_line — input-shape error beats not-found. The Scrollback
    # row is never persisted on rejection (the call_session never runs).
    if Identifier.safe_line_token?(target) and Identifier.safe_line_token?(body) do
      # #537 — the `target` ships RAW (wire stays as-typed); the Session.Server
      # folds the persist/broadcast KEY network-aware (only it knows the
      # network's CASEMAPPING from 005). The telemetry tag reports the raw
      # target as-sent.

      # #357 D1 — the "total send" half of the split-span pair. The span
      # wraps the `GenServer.call` round-trip, so its duration INCLUDES the
      # time the call sat in the `Session.Server` mailbox behind synchronous
      # inbound inserts (mechanism 1, head-of-line blocking) — a gap the
      # "pure insert" scrollback span cannot see. It runs in the CALLER's
      # process (controller / channel), NOT the session hot loop, so it adds
      # zero cost to message handling. Placed AFTER the injection guard so a
      # rejected line never opens a meaningless zero-work span.
      metadata = %{network_id: network_id, target: target, subject: subject_kind(subject)}

      :telemetry.span(
        [:grappa, :session, :send_privmsg],
        metadata,
        fn ->
          result = call_session(subject, network_id, {:send_privmsg, target, body})
          # `:telemetry.span` drops start metadata from `:stop` — repeat the
          # tag map (+ outcome) so the STOP event stays target-tagged.
          {result, Map.put(metadata, :outcome, send_outcome(result))}
        end
      )
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  #640 — sends the operator's own outbound CTCP QUERY (`/ctcp`, `/ping`) and
  self-echoes it into the SOURCE window, NEVER a query window for the wire
  recipient.

  `source` is the display/persist window the command was typed in (cic's URL
  `channel_id`); `ctcp_target` is the wire recipient. The Session.Server relays
  `PRIVMSG <ctcp_target> :<body>` upstream, persists the echo keyed to `source`
  with `dm_with: nil` + `meta.ctcp_target`, and does NOT auto-open a query
  window — that server-side auto-open (`handle_persisting_send`) is exactly the
  phantom target window #640 reports.

  `{:error, :invalid_line}` when `source`/`ctcp_target`/`body` carry CRLF/NUL,
  or when `body` is not a non-ACTION CTCP frame (a plain PRIVMSG must go through
  `send_privmsg/4`; a `/me` ACTION rides its own kind). `{:error, :no_session}`
  when no live session. On success `{:ok, %Scrollback.Message{}}` — always
  persisted (no `:no_persist` arm: the source echo is the whole point, even for
  a services recipient, which never opened a window either).
  """
  @spec send_ctcp(subject(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, Grappa.Scrollback.Message.t()}
          | {:error, :no_session | :invalid_line | send_transport_error()}
          | {:error, Ecto.Changeset.t()}
  def send_ctcp(subject, network_id, source, ctcp_target, body)
      when is_subject(subject) and is_integer(network_id) and is_binary(source) and
             is_binary(ctcp_target) and is_binary(body) do
    # Injection + shape gates fire BEFORE the registry lookup (mirror
    # send_privmsg/4): a malformed line against a non-existent session still
    # surfaces as :invalid_line, and the row is never persisted on rejection.
    # `body` MUST be a non-ACTION CTCP frame — ctcp_target is meaningless for a
    # plain PRIVMSG (use send_privmsg/4) or a /me ACTION (rides its own kind).
    if Identifier.safe_line_token?(source) and Identifier.safe_line_token?(ctcp_target) and
         Identifier.safe_line_token?(body) and ctcp_query?(body) do
      call_session(subject, network_id, {:send_ctcp, source, ctcp_target, body})
    else
      {:error, :invalid_line}
    end
  end

  # #640 — a CTCP QUERY frame: `\x01VERB[ args]\x01` where VERB is not ACTION
  # (/me's ACTION rides its own :action kind, never a ctcp_target send). The
  # discriminant is the shared SSOT `Grappa.IRC.CTCP.verb_args/1`, so this
  # facade gate and the Session.Server meta tag agree on what "is a CTCP query."
  @spec ctcp_query?(binary()) :: boolean()
  defp ctcp_query?(body) do
    case CTCP.verb_args(body) do
      {"ACTION", _} -> false
      {_, _} -> true
      :none -> false
    end
  end

  # issue 2430 — the E2E verbs a client may send. KEYS is absent because
  # grappa answers key requests itself from the bundle it hosts, so a client
  # never answers one; the draft's OFFLINE was dropped by vjt.
  @e2e_send_verbs [:keyreq, :pkmsg, :msg, :nack]

  # grappa cannot see inside MSG/PKMSG, so for those the client says which
  # carry a CHAL or an ACK (`:control`), and which answer the peer's
  # protocol state (`:reactive`, the device list a peer asked for); KEYREQ
  # and NACK have their lane by what they are (`E2ePacer.lane/2`).
  @e2e_priorities [:control, :reactive, :text]

  @doc """
  issue 2430 — the E2E verbs `send_e2e/8` accepts, for the web door to
  map its strings onto. One list, so the controller and the facade cannot
  disagree on the closed set.
  """
  @spec e2e_send_verbs() :: [E2e.verb(), ...]
  def e2e_send_verbs, do: @e2e_send_verbs

  @doc "issue 2430 — the priorities `send_e2e/8` accepts. Same reason as `e2e_send_verbs/0`."
  @spec e2e_priorities() :: [E2ePacer.priority(), ...]
  def e2e_priorities, do: @e2e_priorities

  @doc """
  issue 2430 — sends one end-to-end encrypted message to `target` (a nick,
  or, for `:msg`, a channel the subject is a member of — channel E2E,
  protocol v63: one line to the channel, every member's grappa
  reassembles the same multicast).

  `payload` is what the client built: the compact JSON text of the agreed
  payload (wire v2), which grappa never parses. `{from, to}` are the
  frame's addresses (`Grappa.IRC.E2e.addressed?/3`): `from` is the
  sending device's did, and must name a device of the subject's stored
  list; `to` is the peer's device, or `*`. The session picks the msgid,
  cuts the payload into `\\x01E2E …\\x01` lines sized for the worst-case
  relayed prefix, and hands them to `Grappa.Session.E2ePacer`: at most 3
  lines per 6 s per recipient (bahamut's FLUD), and never past the
  connection's fake-lag ceiling, so a long message drips at about one full
  line per 5 s. Nothing is persisted, echoed or pushed, and no query window
  opens.

  `priority` decides the pacer lane (`Grappa.Session.E2ePacer.lane/2`). A
  `:control` MSG or PKMSG is URGENT: it goes ahead of text within the
  connection's urgent budget, as KEYREQ does whatever `priority` says. A
  `:text` one keeps its order behind earlier text, so a peer never
  displays two messages backwards. A `:reactive` one, and NACK whatever
  `priority` says, is REACTIVE: ahead of text within a per-peer and a
  per-connection budget. Only the client knows that a MSG or PKMSG carries
  a CHAL or an ACK, or the device list a peer asked for.

  `expires_at` is the deadline of the order a `:control` MSG or PKMSG
  answers, in unix seconds (the CHAL's own `expires_at`), or `nil`. The
  message then starts only if its last line can leave
  `E2ePacer.ack_margin_ms/0` before that instant, so the answer can still
  be back in time; one that waits past that point is dropped unsent. The
  deadline is the bot's clock read against this host's: a skew moves the
  drop instant, and either way the order fails closed.

  `{:ok, msgid}` means ACCEPTED, not delivered: lines may still be waiting
  in the pacer, and IRC never confirms delivery anyway. A message the
  session drops after accepting it (too late for its `expires_at`, a line
  that failed to go out, or the session ending first) is announced on the
  user topic (`Grappa.Session.Wire.e2e_send_dropped/4`), never dropped
  silently.

  `{:error, :invalid_line}` for a CR/LF/NUL in `target`;
  `{:error, :bad_request}` for a target that is not a nick (or, for `:msg`,
  a channel), a verb outside `e2e_send_verbs/0`, a priority outside
  `e2e_priorities/0`, addresses the verb may not carry or a `from` that is
  not a did, a payload that is not compact JSON text, or an `expires_at`
  that is not positive or rides anything but a `:control` MSG or PKMSG —
  and, from the session, for a channel target the subject is not a member
  of (membership is the only authorisation channel E2E has); `{:error,
  :unknown_device}` when `from` names no device of the subject's stored
  list;
  `{:error, :too_large}` past `E2e.max_payload_bytes/0` or when the payload
  needs more than 64 lines;
  `{:error, :rate_limited}` when the peer's queue (32 text messages, 32
  lines in each of the urgent and reactive lanes) or the connection's (128
  urgent and reactive lines, 480 s of text) cannot take it whole;
  `{:error, :too_late}` when `expires_at` can already no longer be met.
  """
  @spec send_e2e(
          subject(),
          integer(),
          String.t(),
          E2e.verb(),
          E2ePacer.priority(),
          {E2e.address(), E2e.address()},
          String.t(),
          integer() | nil
        ) :: {:ok, String.t()} | {:error, e2e_send_error()}
  def send_e2e(subject, network_id, target, verb, priority, {from, _} = addresses, payload, expires_at)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and is_atom(verb) and
             is_atom(priority) and is_binary(payload) and (is_nil(expires_at) or is_integer(expires_at)) do
    with :ok <- validate_e2e_send(target, verb, priority, addresses, payload, expires_at),
         :ok <- listed_device(subject, network_id, from) do
      call_session(
        subject,
        network_id,
        {:send_e2e, target, verb, E2ePacer.lane(verb, priority), addresses, payload, expires_at}
      )
    end
  end

  # The size check runs before the session is asked, so a payload no
  # receiver could hold is never copied into its mailbox.
  @spec validate_e2e_send(
          String.t(),
          E2e.verb(),
          E2ePacer.priority(),
          {String.t(), String.t()},
          String.t(),
          integer() | nil
        ) :: :ok | {:error, :invalid_line | :bad_request | :too_large}
  defp validate_e2e_send(target, verb, priority, {from, to}, payload, expires_at) do
    cond do
      not Identifier.safe_line_token?(target) ->
        {:error, :invalid_line}

      byte_size(payload) > E2e.max_payload_bytes() ->
        {:error, :too_large}

      not known_e2e_send?(verb, priority, expires_at) ->
        {:error, :bad_request}

      # Channel E2E (protocol v63): a channel target takes only `:msg`
      # (a PKMSG opens a pairwise session, a KEYREQ or NACK answers one)
      # and only to `*` — the frame has no single recipient device, every
      # member's grappa reassembles the same multicast line. Membership
      # is the session's check (`e2e_channel_send_ok?/4`); this gate is shape.
      e2e_send_target_ok?(target, verb, {from, to}, payload) ->
        :ok

      true ->
        {:error, :bad_request}
    end
  end

  # `addressed?/3` takes any term, so it is also what judges the
  # addresses' type. A client always sends from a device: `*` speaks for
  # the user, and only grappa does (KEYS, and the NACK of a message no
  # listed device could read).
  @spec e2e_send_target_ok?(String.t(), E2e.verb(), {String.t(), String.t()}, String.t()) :: boolean()
  defp e2e_send_target_ok?(target, verb, addresses, payload) do
    e2e_channel_target_ok?(target, verb, addresses, payload) or
      e2e_nick_target_ok?(target, verb, addresses, payload)
  end

  # A channel target takes only `:msg` (a PKMSG opens a pairwise session,
  # a KEYREQ or NACK answers one) and only to `*` — the frame has no
  # single recipient device, every member's grappa reassembles the same
  # multicast line.
  @spec e2e_channel_target_ok?(String.t(), E2e.verb(), {String.t(), String.t()}, String.t()) :: boolean()
  defp e2e_channel_target_ok?(target, verb, {from, to}, payload) do
    Identifier.valid_channel?(target) and verb == :msg and to == "*" and E2e.did?(from) and
      E2e.addressed?(verb, from, to) and E2e.chunk?(payload)
  end

  @spec e2e_nick_target_ok?(String.t(), E2e.verb(), {String.t(), String.t()}, String.t()) :: boolean()
  defp e2e_nick_target_ok?(target, verb, {from, to}, payload) do
    Identifier.wire_nick?(target) and E2e.did?(from) and E2e.addressed?(verb, from, to) and
      E2e.chunk?(payload)
  end

  # A verb and a priority from the closed sets, and a deadline only where
  # one belongs.
  @spec known_e2e_send?(atom(), atom(), integer() | nil) :: boolean()
  defp known_e2e_send?(verb, priority, expires_at),
    do: verb in @e2e_send_verbs and priority in @e2e_priorities and deadline_ok?(verb, priority, expires_at)

  # A device speaks only once the master has listed it: a peer drops
  # anything else, and a device that is not listed gets nothing routed
  # back either.
  @spec listed_device(subject(), integer(), String.t()) :: :ok | {:error, :unknown_device}
  defp listed_device(subject, network_id, did) do
    if Enum.any?(E2eKeys.listed_devices(subject, network_id), &(&1.did == did)),
      do: :ok,
      else: {:error, :unknown_device}
  end

  # Only an order's CHAL or ACK has a deadline, and it is an instant.
  @spec deadline_ok?(E2e.verb(), E2ePacer.priority(), integer() | nil) :: boolean()
  defp deadline_ok?(_, _, nil), do: true
  defp deadline_ok?(verb, priority, expires_at), do: expires_at > 0 and priority == :control and verb in [:pkmsg, :msg]

  @doc """
  issue 2430 S1 — queues a copy of a message this subject just sent, for
  another device of its own (a sibling), so every device of the account
  shows what any of them sent.

  `from_did` is the device that sent the message, `to_did` the sibling the
  copy is for: both must be devices the subject's stored list names, and
  they must differ. `verb` is `:pkmsg` or `:msg` (what a person wrote; the
  client encrypted `payload` to the sibling), and `payload` is compact JSON
  text no longer than `E2e.max_payload_bytes/0`, as on `send_e2e/8`.

  The copy goes into the sibling's queue (`Grappa.E2eInbox`) flagged
  `own`, under our nick at send time and a msgid the session picks, and is
  pushed on the user topic as an `e2e_message` with `own: true`. It never
  goes on IRC. Unlike a peer's message it raises no OS notification (it is
  our own text), shares ONE sender bound with every other own copy, and
  expires silently.

  `{:ok, entry}` once it is queued. `{:error, :bad_request}` for another
  verb or a payload that is not compact JSON text; `{:error, :too_large}`
  past `E2e.max_payload_bytes/0`; `{:error, :same_device}` when both dids
  are the same; `{:error, :unknown_device}` when `from_did` is not listed;
  `{:error, :not_found}` when `to_did` is not; `{:error, :inbox_full}` when
  the sibling's queue, or its share of own copies, cannot take it: the copy
  is then simply missing on that device, and nobody is told later;
  `{:error, :removed_device}` when the sibling was dropped meanwhile;
  `{:error, :db_unavailable}`; `{:error, :no_session}` with no live session.
  """
  @spec copy_e2e(subject(), integer(), String.t(), String.t(), E2e.verb(), String.t()) ::
          {:ok, E2eInbox.Entry.t()} | {:error, e2e_copy_error()}
  def copy_e2e(subject, network_id, from_did, to_did, verb, payload)
      when is_subject(subject) and is_integer(network_id) and is_binary(from_did) and is_binary(to_did) and
             is_atom(verb) and is_binary(payload) do
    with :ok <- validate_e2e_copy(verb, payload),
         {:ok, _, sibling} <- E2eKeys.sibling(subject, network_id, from_did, to_did) do
      call_session(subject, network_id, {:copy_e2e, from_did, sibling, verb, payload})
    end
  end

  # The checks that read nothing, first; the size before the shape, as on
  # the send door. Then the pair, as the claim door judges it.
  @spec validate_e2e_copy(atom(), String.t()) :: :ok | {:error, :bad_request | :too_large}
  defp validate_e2e_copy(verb, payload) do
    cond do
      byte_size(payload) > E2e.max_payload_bytes() -> {:error, :too_large}
      not (E2eInbox.message_verb?(verb) and E2e.chunk?(payload)) -> {:error, :bad_request}
      true -> :ok
    end
  end

  @doc """
  issue 2486 — asks `target` (a nick) to start an end-to-end encrypted
  chat, from the subject's device `from`; or, when `target`'s own request
  is waiting, answers it yes (`Grappa.E2eRequests.ask/3`: our request is
  our consent).

  `payload` is the client's and opaque: compact JSON text of at most
  `Grappa.E2eRequests.Request.max_payload_bytes/0` (the proposal is the
  sender's master key, as a hint), which grappa never parses. The session
  sends REQUEST (or ACCEPT) from `from` to `*` in the pacer's REACTIVE
  lane, and writes the row only once the pacer has taken the line, in the
  same call: a refused send leaves no state behind. Every device of the
  account hears the `e2e_request` push.

  `{:ok, request}` with the row as it now stands: `outgoing` with a fresh
  24 h deadline, or `accepted` on a crossing. `{:error, :invalid_line}`
  for a CR/LF/NUL in `target`; `{:error, :bad_request}` for a target that
  is not a nick, a `from` that is not a did, or a payload outside the rule;
  `{:error, :unknown_device}` when `from` is not a listed device;
  `{:error, :too_large}` when the network's LINELEN cannot frame the line;
  `{:error, :rate_limited}` when the pacer cannot take the line;
  `{:error, :requests_full}` past `Grappa.E2eRequests.max_rows/0`
  requests we started; `{:error, :db_unavailable}`; `{:error, :no_socket}`
  while upstream is down; `{:error, :no_session}` with no live session.
  """
  @spec ask_e2e(subject(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, E2eRequests.Request.t()} | {:error, e2e_consent_error()}
  def ask_e2e(subject, network_id, target, from, payload)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and is_binary(from) and
             is_binary(payload) do
    with :ok <- validate_consent_target(target),
         :ok <- validate_consent_line(from, payload),
         :ok <- listed_device(subject, network_id, from) do
      call_session(subject, network_id, {:e2e_ask, target, from, payload})
    end
  end

  @doc """
  issue 2486 — accepts or refuses the peer's waiting request `id`: ACCEPT
  or REFUSE goes from the subject's device of `line` (`{from, payload}`)
  to `*`, and the row goes (`e2e_request_gone` on the user topic). The
  accepting client then opens the encrypted chat and fetches the peer's
  keys itself: grappa never starts a KEYREQ on anyone's behalf.

  A refusal needs no device (vjt's ruling R2): with `line` `nil` the
  REFUSE goes from `*`, grappa for the user, to the device the peer's
  latest REQUEST came from, with the version alone for payload, so saying
  no never needs an encryption identity. Accepting starts the key
  exchange, so it needs a listed device: `{:error, :bad_request}` without
  one.

  `{:ok, msgid}` once the pacer has taken the line. `{:error, :not_found}`
  for an id that is not this subject's here, or a request past its
  deadline; `{:error, :request_state}` for a request that is not waiting for an
  answer (one we asked, or an answer); the rest as `ask_e2e/5`.
  """
  @spec answer_e2e(subject(), integer(), integer(), :accept | :refuse, {String.t(), String.t()} | nil) ::
          {:ok, String.t()} | {:error, e2e_consent_error()}
  def answer_e2e(subject, network_id, id, :refuse, nil)
      when is_subject(subject) and is_integer(network_id) and is_integer(id),
      do: call_session(subject, network_id, {:e2e_answer, id, :refuse, nil})

  def answer_e2e(subject, network_id, id, :accept, nil)
      when is_subject(subject) and is_integer(network_id) and is_integer(id),
      do: {:error, :bad_request}

  def answer_e2e(subject, network_id, id, answer, {from, payload} = line)
      when is_subject(subject) and is_integer(network_id) and is_integer(id) and answer in [:accept, :refuse] and
             is_binary(from) and is_binary(payload) do
    with :ok <- validate_consent_line(from, payload),
         :ok <- listed_device(subject, network_id, from) do
      call_session(subject, network_id, {:e2e_answer, id, answer, line})
    end
  end

  @doc """
  issue 2486 — dismisses request `id`. A live request we asked is
  CANCELLED: CANCEL goes from the device of `line` (`{from, payload}`) to
  `*`, so the peer's banner goes as well, and the row goes once the pacer
  has taken the line. An expired request, an answer (`accepted`,
  `refused`) or a lapsed incoming one just goes, and `line` may be `nil`.
  Either way every device hears `e2e_request_gone`.

  `:ok`. `{:error, :request_state}` for a live incoming request (it is answered,
  not dismissed); `{:error, :bad_request}` when a CANCEL is due and `line`
  is `nil`, or `line` is outside the rule; `{:error, :not_found}` for an
  id that is not this subject's here; the rest as `ask_e2e/5`.
  """
  @spec dismiss_e2e(subject(), integer(), integer(), {String.t(), String.t()} | nil) ::
          :ok | {:error, e2e_consent_error()}
  def dismiss_e2e(subject, network_id, id, nil) when is_subject(subject) and is_integer(network_id) and is_integer(id),
    do: call_session(subject, network_id, {:e2e_dismiss, id, nil})

  def dismiss_e2e(subject, network_id, id, {from, payload} = line)
      when is_subject(subject) and is_integer(network_id) and is_integer(id) and is_binary(from) and
             is_binary(payload) do
    with :ok <- validate_consent_line(from, payload),
         :ok <- listed_device(subject, network_id, from) do
      call_session(subject, network_id, {:e2e_dismiss, id, line})
    end
  end

  # The peer of a consent line: one IRC token, and a nick as the upstream
  # allows it (issue 2599).
  @spec validate_consent_target(String.t()) :: :ok | {:error, :invalid_line | :bad_request}
  defp validate_consent_target(target) do
    cond do
      not Identifier.safe_line_token?(target) -> {:error, :invalid_line}
      Identifier.wire_nick?(target) -> :ok
      true -> {:error, :bad_request}
    end
  end

  # A consent line goes from a device (`*` speaks for the user, and only
  # grappa does), and carries what `E2eRequests.payload?/1` takes.
  @spec validate_consent_line(String.t(), String.t()) :: :ok | {:error, :bad_request}
  defp validate_consent_line(from, payload),
    do: if(E2e.did?(from) and E2eRequests.payload?(payload), do: :ok, else: {:error, :bad_request})

  @doc """
  #1225 — sends the operator's own outbound NOTICE (`/notice`) and self-echoes
  it into the SOURCE window, NEVER a query window for the recipient.

  `source` is the display/persist window the command was typed in (cic's URL
  `channel_id`); `target` is the wire recipient — a nick OR a channel, both
  legal (`NOTICE #chan` is what an operator reaches for). The Session.Server
  relays `NOTICE <target> :<body>` upstream, persists the echo keyed to
  `source` as a `:notice` row with `dm_with: nil` + `meta.notice_target`, and
  does NOT auto-open a query window — a NOTICE by convention opens no window
  (RFC 2812 §3.3.2: it is the verb that must not be replied to), so echoing it
  where the operator is looking is the least surprising landing.

  Routing shape is #640's (`send_ctcp/5`); what differs is the wire verb and
  the row kind. Unlike a CTCP query the body is plain text, so it is
  line-split like a PRIVMSG — an over-long NOTICE otherwise loses its tail to
  the ircd's 512-byte truncation with no word to the operator.

  Returns `{:ok, %Scrollback.Message{}}` (the LAST persisted fragment),
  `{:ok, :no_persist}` for a *serv recipient (wire-only, mirroring
  `send_privmsg/4`'s W12 carve-out: a mistyped `/notice nickserv identify
  <pass>` must not land in scrollback), `{:error, :invalid_line}` when
  `source`/`target`/`body` carry CRLF/NUL, or `{:error, :no_session}`.
  """
  @spec send_notice(subject(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, Grappa.Scrollback.Message.t()}
          | {:ok, :no_persist}
          | {:error, :no_session | :invalid_line | send_transport_error()}
          | {:error, Ecto.Changeset.t()}
  def send_notice(subject, network_id, source, target, body)
      when is_subject(subject) and is_integer(network_id) and is_binary(source) and
             is_binary(target) and is_binary(body) do
    # Injection gates fire BEFORE the registry lookup (mirror send_privmsg/4 +
    # send_ctcp/5): a malformed line against a non-existent session still
    # surfaces as :invalid_line, and no row is persisted on rejection.
    if Identifier.safe_line_token?(source) and Identifier.safe_line_token?(target) and
         Identifier.safe_line_token?(body) do
      call_session(subject, network_id, {:send_notice, source, target, body})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  issue 2179 — sends the operator's own outbound PRIVMSG to a channel at one or
  more MEMBERSHIP LEVELS (`/msg @#chan`, `/msg @%#chan`) and echoes it into the
  channel behind the sigil.

  `target` is the wire recipient, sigil and all, and it is the ONLY routing
  input: the Session.Server peels it with the network's advertised
  `STATUSMSG=` set — the authority, since only it holds the 005 — and keys the
  echo to the channel that comes out. That is deliberately NOT `send_notice/5`'s
  source-window shape. An inbound `PRIVMSG @#chan` is routed to `#chan` by
  `EventRouter` (#218/#1247), so every other member reads this line there; an
  echo keyed to wherever the operator happened to type it would put one half of
  the conversation in a different window from the other half.

  No query window is opened (a channel is not a conversation with a peer) and
  `dm_with` stays nil — the row is an ordinary channel row that additionally
  carries `meta.statusmsg`, the peeled run, exactly as the ingress tags it. That
  is what makes the operator's own ops-only line render with the same #1247
  badge the others' lines carry.

  There is no `{:ok, :no_persist}` arm and no services carve-out: the recipient
  is a channel by construction (the peel declines unless a channel starts behind
  the run), and a channel is never a `*Serv`.

  `{:error, :invalid_line}` when `target`/`body` carry CRLF/NUL, or when the
  target peels NOTHING on this network's advertised set — see
  `Grappa.Session.Server`'s handler for why that refusal is load-bearing rather
  than defensive. `{:error, :no_session}` when no live session.
  """
  @spec send_statusmsg(subject(), integer(), String.t(), String.t()) ::
          {:ok, Grappa.Scrollback.Message.t()}
          | {:error, :no_session | :invalid_line | send_transport_error()}
          | {:error, Ecto.Changeset.t()}
  def send_statusmsg(subject, network_id, target, body)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and
             is_binary(body) do
    # Injection gates fire BEFORE the registry lookup (mirror send_privmsg/4 +
    # send_ctcp/5 + send_notice/5): a malformed line against a non-existent
    # session still surfaces as :invalid_line, and no row is persisted.
    if Identifier.safe_line_token?(target) and Identifier.safe_line_token?(body) do
      call_session(subject, network_id, {:send_statusmsg, target, body})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Queues a JOIN upstream through the session. **Synchronous call** — the
  Session.Server processes the message inline: writes
  `window_states[ch] = :pending` AND broadcasts `window_pending` on the
  user-level PubSub topic BEFORE returning. cic's setPending dispatch
  fires (and the synthetic sidebar row appears) by the time the REST
  controller returns 202. On a registered session the actual upstream
  socket write (`Client.send_join` → `:gen_tcp.send`) is itself a
  `GenServer.call` that the Session.Server issues inside the same
  handler, but that blocking is what we WANT — backpressure surfaces
  synchronously instead of letting cic see "still pending" while the
  cast sits in the mailbox queue. Before 001 there is no write in that
  handler at all (issue 2703, below).

  Pre-bucket-`post-cr-review-phase1` this was a cast: REST returned 202
  in <30ms and the `window_pending` broadcast was delayed by the
  Session.Server mailbox queue. Under CI load, that queue routinely
  stretched to >5s, which made cp15-b6-kicked.spec.ts time out at line
  71 (`expect(row).toHaveCount(1, { timeout: 5_000 })`) — the synthetic
  pseudo-row never rendered because cic never received `window_pending`
  in the test's polling window. Converting to call makes the broadcast
  observable on the test's wall clock per CLAUDE.md "fix root causes"
  rule and CLAUDE.md "no parallel client-side state machine" — cic
  MUST see the server-driven pending state before the test polls.

  `{:error, :no_session}` if not registered. `{:error, :invalid_line}`
  if the channel name fails IRC-shape gates (CRLF/NUL or non-`#`/`&`
  prefix) OR the key contains CR/LF/NUL/space. Returns `:ok` once the
  broadcast has fired.

  issue 2114 / issue 2703 — `:ok` ALSO covers "the session has not
  registered yet", whether it has no Client yet (the reconnect backoff)
  or a socket that is up before 001: the Session.Server holds
  the JOIN and puts it on the wire at 001 (or at the #347 +r defer),
  opening the window `:pending` in the same breath. A PART that arrives
  in between cancels it. The caller cannot tell a held JOIN from a sent
  one, and should not: `:pending` is the server-owned state for "asked
  for, not joined", and both paths reach it. `{:error, :not_connected}`
  is only a transport error on a registered session's socket (the
  Client is on its way down with the write).

  UX-4 bucket F — `key` is the optional +k channel key. Pass `nil`
  (or `""`, normalised) for keyless channels. The key never reaches
  scrollback or storage; it's only forwarded to the upstream JOIN
  wire frame (a queued JOIN keeps its key for that frame). Server-side
  475 ERR_BADCHANNELKEY (when the key is wrong/missing) flows through
  the existing join-failure numeric pipeline → `:join_failed` event
  with numeric=475.
  """
  @spec send_join(subject(), integer(), String.t(), String.t() | nil) ::
          :ok | {:error, :no_session | :invalid_line | :not_connected | :timeout}
  def send_join(subject, network_id, channel, key)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             (is_nil(key) or is_binary(key)) do
    # #382 — split the RFC1459 comma-separated channel list, validate EACH
    # element's IRC shape, and forward ONE `{:send_join, [channels], key}`
    # message. A name with no comma is a list-of-one. Fail the WHOLE line if
    # ANY element is malformed (no partial JOIN). #537 — the elements ship
    # RAW (wire stays as-typed); the Session.Server folds each window KEY
    # network-aware in `record_in_flight_join/2` (only it knows CASEMAPPING).
    with true <- safe_join_key?(key),
         {:ok, channels} <- validate_join_channels(String.split(channel, ",")) do
      call_session(subject, network_id, {:send_join, channels, normalize_join_key(key)})
    else
      _ -> {:error, :invalid_line}
    end
  end

  # Recursive collect-or-bail traverse (CLAUDE.md pattern) over the split
  # channel list: validate each element's IRC shape and accumulate it RAW,
  # or bail on the first malformed member (#537 — the fold moved server-side).
  @spec validate_join_channels([String.t()]) :: {:ok, [String.t()]} | {:error, :invalid_line}
  defp validate_join_channels(channels), do: validate_join_channels(channels, [])
  defp validate_join_channels([], acc), do: {:ok, Enum.reverse(acc)}

  defp validate_join_channels([channel | rest], acc) do
    if Identifier.safe_line_token?(channel) and Identifier.valid_channel?(channel) do
      validate_join_channels(rest, [channel | acc])
    else
      {:error, :invalid_line}
    end
  end

  # Empty-string key is normalised to nil so the wire shape matches the
  # `nil` clause (no trailing key param). Mirrors `Client.send_join/3`.
  defp normalize_join_key(""), do: nil
  defp normalize_join_key(other), do: other

  defp safe_join_key?(nil), do: true
  defp safe_join_key?(""), do: true

  defp safe_join_key?(key) when is_binary(key) do
    Identifier.safe_line_token?(key) and not String.contains?(key, [" ", "\t"])
  end

  @doc """
  Queues a PART upstream through the session. Cast (see `send_join/4`
  for the rationale): nothing the session does with it reaches the
  caller — the local half cannot fail, and the wire half is best-effort,
  skipped before 001. `{:error, :no_session}` if no session is running.

  `reason` (#1208) is the optional PART message. `nil` — and the empty
  string, which is the same thing — frames the bare `PART <channel>` this
  call has always sent. Rejected with `{:error, :invalid_line}` when it
  carries CR/LF/NUL: the reason is the trailing param, so an embedded CRLF
  would end the PART line early and let the tail parse as its own command.
  """
  @spec send_part(subject(), integer(), String.t(), String.t() | nil) ::
          :ok | {:error, :no_session | :invalid_line}
  def send_part(subject, network_id, channel, reason)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             (is_nil(reason) or is_binary(reason)) do
    if Identifier.safe_line_token?(channel) and Identifier.valid_channel?(channel) and
         safe_part_reason?(reason) do
      cast_session(subject, network_id, {:send_part, channel, reason})
    else
      {:error, :invalid_line}
    end
  end

  defp safe_part_reason?(nil), do: true
  defp safe_part_reason?(reason), do: Identifier.safe_line_token?(reason)

  @doc """
  Declines the inbound invite held on `channel` (#976) — drops the `:invited`
  window for this `(subject, network_id)` and fans the drop out on the user
  topic so every one of the subject's devices loses the banner.

  Sends NOTHING upstream. IRC has no DECLINE verb: the invite exists only as
  session-local window state, so refusing it is a local transaction and the
  peer learns nothing. Call (not cast) — `{:error, :not_invited}` has to reach
  the caller, and the fan-out must precede the reply.

  `{:error, :not_invited}` when the window is in any other state (or unknown):
  the decline door is channel-keyed and REST-reachable, so it must not double
  as a way to erase a `:joined` window.
  """
  @spec decline_invite(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | :not_invited}
  def decline_invite(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    if Identifier.safe_line_token?(channel) and Identifier.valid_channel?(channel) do
      # RAW on the wire-facing side as everywhere post-#537: only the
      # Session.Server knows this network's CASEMAPPING, so it folds the KEY.
      call_session(subject, network_id, {:decline_invite, channel})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Accepts the held DCC offer `offer_id` (issue 2089) — spends the
  subject's daily accept slot and starts the transfer DETACHED.

  `:ok` means ADMITTED and started, never that the file arrived: the
  outcome lands as a scrollback row from `Grappa.Dcc.Report`, which is why
  the REST door answers 202 and not 200.

  The offer leaves the held set on EVERY path out of this call, refusals
  included, and the drop fans out on the user topic — a device still
  showing the banner would re-offer a file nothing will ever deliver.

  Call (not cast): `{:error, :not_held}` must reach the caller as a 404,
  the quota refusal must reach it as a 429, and the fan-out must precede
  the reply so the acting device cannot race its own banner.

  `offer_id` is an opaque handle this session minted. It is NOT validated
  here beyond being a binary — an unknown one is `{:error, :not_held}`,
  which is the same answer a well-formed handle for somebody else's offer
  gets, and deliberately so: the held set is per-session, so there is no
  cross-subject lookup to leak from.
  """
  @spec accept_dcc_offer(subject(), integer(), String.t()) ::
          :ok
          | {:error, :no_session | :timeout | :not_held | :rate_limited | :insufficient_storage}
  def accept_dcc_offer(subject, network_id, offer_id)
      when is_subject(subject) and is_integer(network_id) and is_binary(offer_id) do
    call_session(subject, network_id, {:accept_dcc_offer, offer_id})
  end

  @doc """
  Refuses the held DCC offer `offer_id` (issue 2089) — drops it and fans
  the drop out on the user topic so every device loses the banner.

  Sends NOTHING upstream, and unlike `decline_invite/3` that is a CHOICE
  rather than a limitation: IRC does have a `DCC REJECT`. Emitting one
  would confirm to an unsolicited stranger both that this nick is online
  and that a human read their offer inside the hold window — a free
  presence-and-attention probe. Silence is indistinguishable from away,
  offline, or a client that does no DCC, and the sender's own listening
  socket times itself out.

  `{:error, :not_held}` for an unknown or already-resolved handle: this is
  a REST-reachable door and a handle that names nothing is a 404, not a
  success (CLAUDE.md: no silent-swallow at boundaries).
  """
  @spec refuse_dcc_offer(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :timeout | :not_held}
  def refuse_dcc_offer(subject, network_id, offer_id)
      when is_subject(subject) and is_integer(network_id) and is_binary(offer_id) do
    call_session(subject, network_id, {:refuse_dcc_offer, offer_id})
  end

  @doc """
  Every DCC offer this session is holding (issue 2089), in the wire shape
  the live `dcc_offer` event carried.

  Serves BOTH doors that need it — the cold-subscribe backfill and
  `GET /dcc_offers` — off one projection, so a banner rebuilt after a
  reload cannot disagree with the one the event drew.

  `{:error, :no_session}` rather than an empty list when no session is
  live: "holding nothing" and "nothing is holding" are different facts,
  and collapsing them would let a client render a confident empty state
  for a network that is simply down.
  """
  @spec list_dcc_offers(subject(), integer()) ::
          {:ok, [Wire.dcc_offer_payload()]} | {:error, :no_session | :timeout}
  def list_dcc_offers(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:list_dcc_offers})
  end

  @doc """
  Sets the topic on `channel` for the session's `(subject, network_id)`.
  Writes `TOPIC <chan> :<body>` upstream; the upstream server echoes the
  TOPIC back and `EventRouter` persists the canonical `:topic` scrollback
  row + broadcasts on the per-channel PubSub topic (single-write path —
  closes #22 duplicate-display).

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`.
  """
  @spec send_topic(subject(), integer(), String.t(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_topic(subject, network_id, channel, body)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(body) do
    if Identifier.safe_line_token?(channel) and Identifier.safe_line_token?(body) do
      call_session(subject, network_id, {:send_topic, channel, body})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sends `NICK <new>` upstream for the session's `(subject, network_id)`.
  No scrollback row written here — the upstream replays the NICK back
  and `EventRouter` reconciles `state.nick` + emits per-channel
  `:nick_change` persist effects.

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`.
  """
  @spec send_nick(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_nick(subject, network_id, new_nick)
      when is_subject(subject) and is_integer(network_id) and is_binary(new_nick) do
    if Identifier.safe_line_token?(new_nick) do
      call_session(subject, network_id, {:send_nick, new_nick})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sends `OPER <name> <password>` upstream for the session's
  `(subject, network_id)`. Both fields go through
  `Identifier.safe_oper_token?/1`: non-empty, no whitespace, no
  CR/LF/NUL. Bouncer DOES NOT log the password — the
  `Session.Server` handler emits a static log message body, threading
  only the operator name through the allowlisted `:nick` metadata key.
  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if either field violates the safe-oper-token predicate.

  Bundle C (#20 follow-up): /oper slash-command implementation.
  """
  @spec send_oper(subject(), integer(), String.t(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_oper(subject, network_id, name, password)
      when is_subject(subject) and is_integer(network_id) and is_binary(name) and
             is_binary(password) do
    if Identifier.safe_oper_token?(name) and Identifier.safe_oper_token?(password) do
      call_session(subject, network_id, {:send_oper, name, password})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sends a raw IRC line upstream for the session's `(subject,
  network_id)` — `/quote` escape hatch. The line is shipped verbatim
  with a trailing `\\r\\n`; the IRC server is authoritative on
  whether the verb is valid. Rejects embedded CR/LF/NUL (would let
  callers smuggle additional frames). Returns `:ok`,
  `{:error, :no_session}`, or `{:error, :invalid_line}`.

  Bundle C (#20 follow-up): /quote slash-command implementation.
  """
  @spec send_raw(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_raw(subject, network_id, line)
      when is_subject(subject) and is_integer(network_id) and is_binary(line) do
    if line != "" and Identifier.safe_line_token?(line) do
      call_session(subject, network_id, {:send_raw, line})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sends `QUIT :<reason>` upstream for the session's `(subject,
  network_id)`. Synchronous (`call`) so the QUIT byte is on the wire
  BEFORE callers (notably `Grappa.Networks.disconnect/2`) follow up
  with `stop_session/2` — otherwise the abrupt `:shutdown` exit closes
  the linked Client's socket before `Client.send_quit/2` runs and the
  upstream sees a dropped connection without a QUIT line.

  T32 (channel-client-polish S1.2). Returns `:ok`,
  `{:error, :no_session}`, or `{:error, :invalid_line}` (the reason
  string carrying CR/LF/NUL).
  """
  @spec send_quit(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_quit(subject, network_id, reason)
      when is_subject(subject) and is_integer(network_id) and is_binary(reason) do
    if Identifier.safe_line_token?(reason) do
      call_session(subject, network_id, {:send_quit, reason})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sets explicit away status for the session at `(subject, network_id)`.

  Issues `AWAY :<reason>` upstream and transitions `away_state` to
  `:away_explicit`. Explicit always wins — calling this while in
  `:away_auto` overwrites the auto-away without a no-op check. Returns
  `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}` if the
  reason is empty or contains CR/LF/NUL.

  An **empty** reason is rejected because `AWAY :\r\n` is the bare-AWAY
  un-away line (RFC 2812 §4.6) — accepting it here would silently CLEAR
  the away instead of setting it. `safe_line_token?/1` only screens
  CR/LF/NUL, so the emptiness check is added here (early, before the
  `whereis` lookup) AND mirrored at the `Client.send_away` byte boundary,
  like `send_pong`. A whitespace-only reason is a valid (if blank-looking)
  set and is NOT rejected — only the empty string is the un-away line.
  Clearing away is `unset_explicit_away/2`.

  S3.2 (channel-client-polish). Symmetric with `unset_explicit_away/2`.
  """
  @spec set_explicit_away(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def set_explicit_away(subject, network_id, reason)
      when is_subject(subject) and is_integer(network_id) and is_binary(reason) do
    if reason != "" and Identifier.safe_line_token?(reason) do
      call_session(subject, network_id, {:set_explicit_away, reason})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Sets explicit away with an `origin_window` for numeric routing (S4.3).

  Identical to `set_explicit_away/3` but also records the originating
  cicchetto window in Session.Server state so that 305/306 reply numerics
  can be routed back to the correct window via `NumericRouter`.

  `origin_window` is `%{kind: atom(), target: String.t() | nil}`.
  """
  @spec set_explicit_away(subject(), integer(), String.t(), map()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def set_explicit_away(subject, network_id, reason, origin_window)
      when is_subject(subject) and is_integer(network_id) and is_binary(reason) and
             is_map(origin_window) do
    if reason != "" and Identifier.safe_line_token?(reason) do
      call_session(subject, network_id, {:set_explicit_away, reason, origin_window})
    else
      {:error, :invalid_line}
    end
  end

  @doc """
  Clears explicit away for the session at `(subject, network_id)`.

  Issues bare `AWAY` upstream (RFC 2812 §4.6) and transitions
  `away_state` to `:present`. Returns `{:error, :not_explicit}` if
  the session is not currently in `:away_explicit` (prevents silently
  clearing an auto-away when the user issues `/away` bare from the
  `:away_auto` state).

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :not_explicit}`.

  S3.2 (channel-client-polish). Symmetric with `set_explicit_away/3`.
  """
  @spec unset_explicit_away(subject(), integer()) ::
          :ok | {:error, :no_session | :not_explicit}
  def unset_explicit_away(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:unset_explicit_away})
  end

  @doc """
  Unsets explicit away with an `origin_window` for numeric routing (S4.3).

  Identical to `unset_explicit_away/2` but also records the originating
  cicchetto window in Session.Server state so that 305/306 reply numerics
  route back to the correct window via `NumericRouter`.
  """
  @spec unset_explicit_away(subject(), integer(), map()) ::
          :ok | {:error, :no_session | :not_explicit}
  def unset_explicit_away(subject, network_id, origin_window)
      when is_subject(subject) and is_integer(network_id) and is_map(origin_window) do
    call_session(subject, network_id, {:unset_explicit_away, origin_window})
  end

  @doc """
  Triggers auto-away for the session at `(subject, network_id)`.

  Issues `AWAY :<auto-away reason>` upstream and transitions
  `away_state` to `:away_auto`, UNLESS the current state is
  `:away_explicit` (in which case this is a no-op).

  Driven internally by the WSPresence debounce timer
  (`auto_away_debounce_fire`). Exposed on the facade for test
  observability — production callers are the Session.Server's own
  `handle_info` callbacks, not external modules.

  Returns `:ok` or `{:error, :no_session}`.
  """
  @spec set_auto_away(subject(), integer()) :: :ok | {:error, :no_session}
  def set_auto_away(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:set_auto_away})
  end

  @doc """
  Clears auto-away for the session at `(subject, network_id)`.

  Issues bare `AWAY` upstream and transitions `away_state` to `:present`,
  UNLESS the current state is `:away_explicit` (don't touch an explicit
  away on reconnect) or `:present` (no-op).

  Driven internally by the WSPresence `:ws_visible` event. Exposed on
  the facade for test observability — production callers are the
  Session.Server's own `handle_info` callbacks.

  Returns `:ok` or `{:error, :no_session}`.
  """
  @spec unset_auto_away(subject(), integer()) :: :ok | {:error, :no_session}
  def unset_auto_away(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:unset_auto_away})
  end

  @doc """
  Returns a snapshot of currently-joined channels for the session at
  `(subject, network_id)`, sorted alphabetically.

  Source-of-truth: `Map.keys(Session.Server.state.members)`. The
  self-JOIN wipe + self-PART/KICK delete in `Grappa.Session.EventRouter`
  keeps the keys aligned with live membership (Q1 of P4-1 cluster).

  Returns `{:error, :no_session}` if no session is registered for
  `(subject, network_id)`, and `{:error, :timeout}` when the registered
  `Session.Server` does not answer within `call_session/3`'s 5s budget —
  see the timeout note on `list_channels/3` below, which differs only in
  who chooses the budget.
  """
  @spec list_channels(subject(), integer()) ::
          {:ok, [String.t()]} | {:error, :no_session | :timeout}
  def list_channels(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:list_channels})
  end

  @doc """
  Variant of `list_channels/2` accepting an explicit per-call
  receive `timeout_ms`. Returns `{:error, :timeout}` instead of
  exiting when the target Session.Server's mailbox is too deep to
  respond within budget — the operator surface
  (`Grappa.LiveIntrospection`) needs an honest signal for stuck
  pids rather than the default 5s exit cascade.

  `:infinity` is allowed (delegates to the underlying GenServer.call).
  """
  @spec list_channels(subject(), integer(), timeout()) ::
          {:ok, [String.t()]} | {:error, :no_session | :timeout}
  def list_channels(subject, network_id, timeout_ms)
      when is_subject(subject) and is_integer(network_id) and
             (is_integer(timeout_ms) or timeout_ms == :infinity) do
    call_session(subject, network_id, {:list_channels}, timeout_ms)
  end

  @typedoc """
  #474 B — the live upstream connection facts for a session: which box the
  socket dialled (`server` = peer IP string), the transport TLS posture,
  and whether the nick is identified to services (`registered`, from the
  +r umode). Present only while connected; the accessors below degrade to
  `{:error, :no_peer}` otherwise.

  #897 — `connected_at` is the instant THIS link came up (stamped at
  `:irc_connected`, per-process, so it resets with the socket). `nil` only
  on a session whose state predates the field (#216 hot-reload contract).
  """
  @type connection_info :: %{
          server: String.t(),
          port: :inet.port_number(),
          tls: boolean(),
          registered: boolean(),
          connected_at: DateTime.t() | nil
        }

  @doc """
  Returns the live upstream connection facts for the session at
  `(subject, network_id)` — `%{server, port, tls, registered, connected_at}`
  (#474 B, the server-window rail card).

  `server` is the peer IP as a string (`:inet.ntoa/1` of the v6/v4 tuple),
  captured once at connect and cached (immutable for the connection), so
  this is an instant state read; `registered` is derived from the live
  umode set (the same +r identity signal #561 keys on); `connected_at` is
  the connect instant of THIS link (#897 — the honest uptime anchor, since
  the credential's `connection_state_changed_at` survives bouncer restarts
  the link does not).

  Returns `{:error, :no_peer}` in every not-connected window (pre-connect,
  mid-reconnect, socket just closed) — the honest "unknown", never
  fabricated facts — and `{:error, :no_session}` when no session is
  registered for `(subject, network_id)`.
  """
  @spec connection_info(subject(), integer()) ::
          {:ok, connection_info()} | {:error, :no_session | :no_peer}
  def connection_info(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, {:connection_info})
  end

  @doc """
  Variant of `connection_info/2` accepting an explicit per-call receive
  `timeout_ms` — `{:error, :timeout}` instead of the default 5s exit
  cascade for a mailbox-bloated pid. `:infinity` delegates to the
  underlying GenServer.call.
  """
  @spec connection_info(subject(), integer(), timeout()) ::
          {:ok, connection_info()} | {:error, :no_session | :no_peer | :timeout}
  def connection_info(subject, network_id, timeout_ms)
      when is_subject(subject) and is_integer(network_id) and
             (is_integer(timeout_ms) or timeout_ms == :infinity) do
    call_session(subject, network_id, {:connection_info}, timeout_ms)
  end

  @doc """
  Returns the upstream peer (`{address, port}`) the session at
  `(subject, network_id)` is connected to — the destination the IRC
  socket actually landed on (#550, netsplit triage).

  The `{server, port}` projection of `connection_info/2` — ONE underlying
  accessor, no second overlapping handler. `address` is the peer IP as a
  string. Same `{:error, :no_peer}` / `{:error, :no_session}` degraded
  signals.
  """
  @spec peer_address(subject(), integer()) ::
          {:ok, {String.t(), :inet.port_number()}} | {:error, :no_session | :no_peer}
  def peer_address(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    subject |> connection_info(network_id) |> project_peer_address()
  end

  @doc """
  Variant of `peer_address/2` accepting an explicit per-call receive
  `timeout_ms`. Returns `{:error, :timeout}` instead of exiting when the
  target Session.Server's mailbox is too deep to respond within budget —
  the operator surface (`Grappa.LiveIntrospection`) needs an honest signal
  for stuck pids rather than the default 5s exit cascade.

  `:infinity` is allowed (delegates to the underlying GenServer.call).
  """
  @spec peer_address(subject(), integer(), timeout()) ::
          {:ok, {String.t(), :inet.port_number()}}
          | {:error, :no_session | :no_peer | :timeout}
  def peer_address(subject, network_id, timeout_ms)
      when is_subject(subject) and is_integer(network_id) and
             (is_integer(timeout_ms) or timeout_ms == :infinity) do
    subject |> connection_info(network_id, timeout_ms) |> project_peer_address()
  end

  @spec project_peer_address({:ok, connection_info()} | {:error, atom()}) ::
          {:ok, {String.t(), :inet.port_number()}} | {:error, atom()}
  defp project_peer_address({:ok, %{server: server, port: port}}), do: {:ok, {server, port}}
  defp project_peer_address({:error, _} = err), do: err

  @doc """
  Returns the network's IRC `CASEMAPPING` as observed by the LIVE session at
  `(subject, network_id)` — `:ascii | :rfc1459 | :rfc1459_strict`.

  #537 — the stateless web-edge (controllers, `GrappaChannel` topic join) has
  no `state.isupport` to read the network's casemapping from, yet it must fold
  a USER-TYPED channel/nick KEY the SAME way the Server did at write time so
  `#Foo[1]` on an rfc1459 network resolves to the one window the Server already
  keyed folded. This is the ingress source those no-state sites feed into
  `Identifier.canonical_target/2` (the Server + EventRouter read `state.isupport`
  directly instead).

  Returns `:ascii` — the safe, prod-invariant default — whenever there is no
  live session (parked/failed/not-bootstrapped) or the call cannot complete:
  on ASCII the fold is byte-identical to the pure-ASCII `canonical_target/1`, so
  a missing session degrades an rfc1459 web read to the same key the row was
  written under before the network's 005 was seen (pre-connect autojoin is
  ASCII-planned too — DESIGN_NOTES 2026-07-30).
  """
  @spec casemapping(subject(), integer()) :: Identifier.casemapping()
  def casemapping(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case call_session(subject, network_id, :casemapping) do
      mapping when mapping in [:ascii, :rfc1459, :rfc1459_strict] -> mapping
      _ -> :ascii
    end
  end

  @doc """
  Returns the network's IRC `STATUSMSG` sigil set as observed by the LIVE
  session at `(subject, network_id)` — e.g. `["@", "+"]`, `["@", "%", "+"]`.

  #1301 — sibling of `casemapping/2`, and there for the same reason: the
  stateless POST boundary has to decide whether `@#chan` is a channel
  addressed at a membership level or a malformed name, and only the live
  session has seen the 005 that says which sigils this network has. This is
  the ingress source `GrappaWeb.Validation.validate_wire_recipient_name/2`
  feeds into `Identifier.peel_statusmsg/2`.

  Returns the bahamut default (`ISupport.default_statusmsg/0`) whenever there
  is no live session or the call cannot complete. That is the SAME value a
  live session reports before its 005 arrives, so a parked network answers
  what every prod network has always advertised rather than refusing every
  sigil — and a refusal is the failure mode that matters here, since it is
  what #1301 reported.
  """
  @spec statusmsg(subject(), integer()) :: [String.t()]
  def statusmsg(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case call_session(subject, network_id, :statusmsg) do
      sigils when is_list(sigils) -> sigils
      _ -> ISupport.default_statusmsg()
    end
  end

  @doc """
  Returns the live IRC nick for the session at `(subject, network_id)`.

  The live nick may differ from the credential's configured nick after
  NickServ ghost recovery, nick collision suffixing, or an explicit /nick
  change. Returns `{:error, :no_session}` when the session is parked,
  failed, or not yet bootstrapped — callers should fall back to the
  credential's configured nick in that case.

  #498 — a CHEAP `Registry.lookup/2` read of the session's own registry
  entry VALUE, NOT a `GenServer.call`. `Session.Server` mirrors `state.nick`
  into its own SessionRegistry entry value on init + every reconcile/rename
  (`publish_live_nick/5`), so this reader carries no per-call round-trip.
  That is what lets the badge / `/me` unread seed / read-cursor settle
  resolve own_nick through the ONE live-nick source on their hot path
  without the per-network GenServer round-trip the old off-Session
  configured-nick shortcut existed to avoid (DESIGN_NOTES 2026-07-28).
  A live session always carries a `{nick, label, registered?}` value
  (seeded at init); an entry not yet seeded is treated as no live nick →
  fall back. The nick is answered whether or not the session has seen 001
  — before it, that is the configured seed, which is the fallback these
  callers want. "Does this session hold the nick upstream" is a different
  question: `registered_holders/3`.

  Exposed on the facade so `GrappaWeb.NetworksController.index` can
  advertise the real IRC nick to cicchetto without coupling the controller
  directly to Session.Server internals.
  """
  @spec current_nick(subject(), integer()) :: {:ok, String.t()} | {:error, :no_session}
  def current_nick(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case Registry.lookup(Grappa.SessionRegistry, registry_key(subject, network_id)) do
      [{_, {nick, _, _}}] when is_binary(nick) -> {:ok, nick}
      _ -> {:error, :no_session}
    end
  end

  @doc """
  Issue 2597 — the live sessions on `network_id` that HOLD a nick folding
  to `nick_key` upstream, as `{subject, subject_label}` pairs.

  `nick_key` is already folded; each session's nick is folded with
  `casemapping` (the caller's network casemapping) before the compare.
  Only a session that has seen 001 RPL_WELCOME counts: before it, the
  registry carries the CONFIGURED nick (the `current_nick/2` seed), which
  a session in backoff or in a 433 loop does not hold — somebody else may.

  One `Registry.select/2` over the entry values; no session is messaged.
  On a single ircd a nick has one holder, so more than one entry is a
  transient the caller must not resolve by picking.
  """
  @spec registered_holders(integer(), String.t(), Identifier.casemapping()) :: [{subject(), String.t()}]
  def registered_holders(network_id, nick_key, casemapping)
      when is_integer(network_id) and is_binary(nick_key) and is_atom(casemapping) do
    Grappa.SessionRegistry
    |> Registry.select([
      {{key(:"$1", network_id), :_, {:"$2", :"$3", true}}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
    |> Enum.filter(fn {_, nick, _} -> Identifier.canonical_target(nick, casemapping) == nick_key end)
    |> Enum.map(fn {subject, _, label} -> {subject, label} end)
  end

  @doc """
  Returns a snapshot of the channel's member list in mIRC sort order
  (`@` ops alphabetical → `+` voiced alphabetical → plain alphabetical).
  Each entry: `%{nick: String.t(), modes: [String.t()]}`.

  CP24 bucket E web/S8 — discriminates two states the pre-bucket-E
  shape conflated under `{:ok, []}`:

    * `{:ok, :uninitialized}` — channel has not yet observed a 366
      RPL_ENDOFNAMES (joined but pre-NAMES burst, OR not joined at
      all). REST `/members` maps to HTTP 204; cic shows "loading…".
    * `{:ok, [member()]}` (possibly empty list) — channel has
      received NAMES at least once. REST returns HTTP 200; cic
      renders the list (empty list = "no members" empty state).
    * `{:error, :no_session}` — no `Session.Server` registered for
      `(subject, network_id)`.
  """
  @spec list_members(subject(), integer(), String.t()) ::
          {:ok, :uninitialized | [member()]}
          | {:error, :no_session}
  def list_members(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    call_session(subject, network_id, {:list_members, channel})
  end

  @doc """
  Returns `%{channel => member_count}` for every channel in this session
  whose NAMES burst has landed — the bulk twin of `list_members/3`.

  #505: the `/me` cold-load resolves the presence-hiding size default for
  EVERY window at once. Doing that through `list_members/3` would be one
  GenServer call per channel at logon, which is precisely the per-window
  fan-out #396 collapsed. One call returns the whole map.

  Carries the SAME seeded discrimination as `list_members/3`, because the
  distinction is load-bearing for the caller: a channel that has not yet
  observed its 366 RPL_ENDOFNAMES has an UNKNOWABLE count, not a count of
  zero, so it is OMITTED from the map rather than reported as `0`. A
  consumer reading `0` would conclude "small channel, show presence" for a
  channel that is about to turn out to have 900 members.

  Channel keys are the members-map keys, i.e. already network-folded at
  ingress (#537) — the same keys `read_cursors.channel` carries.
  """
  @spec list_member_counts(subject(), integer()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, :no_session}
  def list_member_counts(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :list_member_counts)
  end

  @doc """
  Returns the sorted list of channels the caller shares with `nick` in
  the given session — the in-memory read behind issue 2449.

  No IRC round trip and no DB write: the answer is read off the live
  `Session.Server.state.members` map (maintained from JOIN/PART/KICK/
  QUIT/NICK + the 353/366 seed burst). Only channels whose NAMES burst
  has landed count — a channel joined but pre-366 is EXCLUDED, not
  reported as "not shared", because its member list is unknowable yet
  (same seeded discrimination as `list_members/3`).

  The query nick is folded with the network casemapping server-side
  (`fold_key/2` in `Session.Server`), and the comparison folds each
  member key the same way at read time — member keys carry wire case
  (the JOIN handler stores the raw sender, the 353 handler the raw
  token), so a folded query against raw keys would miss. The facade
  passes the nick RAW, the way `list_members/3` passes the channel.
  Any nick is queryable: the answer is the caller's own observed
  membership, not a lookup of the peer. Returns `{:error, :no_session}`
  if no session is registered for `(subject, network_id)`.
  """
  @spec common_channels(subject(), integer(), String.t()) ::
          {:ok, [String.t()]} | {:error, :no_session}
  def common_channels(subject, network_id, nick)
      when is_subject(subject) and is_integer(network_id) and is_binary(nick) do
    call_session(subject, network_id, {:common_channels, nick})
  end

  @doc """
  Returns the cached topic for `channel` in the given session.

  Serves from the in-memory topic cache — no upstream TOPIC query is
  issued. Returns `{:ok, entry}` where `entry` is a
  `Grappa.Session.EventRouter.topic_entry()` map, `{:error, :no_topic}`
  if the channel is joined but no TOPIC has been received yet, or
  `{:error, :no_session}` if no session is registered for
  `(subject, network_id)`.
  """
  @spec get_topic(subject(), integer(), String.t()) ::
          {:ok, Grappa.Session.EventRouter.topic_entry()}
          | {:error, :no_topic | :no_session}
  def get_topic(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    call_session(subject, network_id, {:get_topic, channel})
  end

  @doc """
  Returns the cached channel modes for `channel` in the given session.

  Serves from the in-memory channel-modes cache — no upstream MODE
  query is issued. Returns `{:ok, entry}` where `entry` is a
  `Grappa.Session.EventRouter.channel_mode_entry()` map,
  `{:error, :no_modes}` if the channel is joined but no MODE snapshot
  has been received yet, or `{:error, :no_session}` if no session is
  registered for `(subject, network_id)`.
  """
  @spec get_channel_modes(subject(), integer(), String.t()) ::
          {:ok, Grappa.Session.EventRouter.channel_mode_entry()}
          | {:error, :no_modes | :no_session}
  def get_channel_modes(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    call_session(subject, network_id, {:get_channel_modes, channel})
  end

  @doc """
  Returns the per-network ISUPPORT channel-mode capability table (#216).

  Serves the in-memory `Grappa.Session.ISupport.t()` — the CHANMODES +
  PREFIX capability set parsed from 005 RPL_ISUPPORT (or the bahamut
  default when the upstream omitted the tokens). Returns `{:ok, isupport}`
  or `{:error, :no_session}` when no session is registered for
  `(subject, network_id)`. Used by the channel's cold-WS-subscribe
  snapshot to seed the cic `/mode` modal's available toggles.
  """
  @spec get_isupport(subject(), integer()) ::
          {:ok, Grappa.Session.ISupport.t()} | {:error, :no_session}
  def get_isupport(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :get_isupport)
  end

  @doc """
  Returns the session's live wire line length (#1108).

  The `LINELEN=` the network advertised in 005, or the RFC 2812 default of
  512 before/without one. Bounds the WHOLE relayed frame, so it is a raw
  IRC fact, not a body budget — `Grappa.IRC.LineSplit` owns that projection.
  Returns `{:error, :no_session}` when no session is registered for
  `(subject, network_id)`.
  """
  @spec get_linelen(subject(), integer()) :: {:ok, pos_integer()} | {:error, :no_session}
  def get_linelen(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :get_linelen)
  end

  @doc """
  Returns the per-session USER-mode set (#229).

  Serves the in-memory `umodes` list — the operator's own umodes on this
  network, seeded by the 221 RPL_UMODEIS reply to the bare `MODE <nick>`
  query grappa issues at 001 (or `[]` before it arrives). Returns
  `{:ok, modes}` or `{:error, :no_session}` when no session is registered
  for `(subject, network_id)`. Used by the user-topic cold-WS-subscribe
  snapshot to seed the cic `/mode <nick>` modal from connect.
  """
  @spec get_umodes(subject(), integer()) ::
          {:ok, [String.t()]} | {:error, :no_session}
  def get_umodes(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :get_umodes)
  end

  @doc """
  Returns the UPSTREAM flood allowance this session's connection has (#480).

  The inbound send throttle (#340) is a mirror of what the ircd itself
  allows, so it asks the session — the only party holding the upstream's
  own answer — rather than keying on a grappa-side identity tier. The
  classes and the umode letters behind them are
  `Grappa.Session.FloodAllowance`'s contract; a caller picks bucket
  parameters from the class and never reads a mode letter.

  Always succeeds for a live session (`:ordinary` before the 221 arrives);
  `{:error, :no_session}` when none is registered for
  `(subject, network_id)`.
  """
  @spec get_flood_allowance(subject(), integer()) ::
          {:ok, FloodAllowance.t()} | {:error, :no_session}
  def get_flood_allowance(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :get_flood_allowance)
  end

  @doc """
  Returns the per-session SUPPORTED USER-mode set (#249).

  Serves the in-memory `supported_umodes` list — the umode letters the server
  advertised in 004 RPL_MYINFO (or `[]` before it arrives). Returns
  `{:ok, modes}` or `{:error, :no_session}` when no session is registered for
  `(subject, network_id)`. Used by the user-topic cold-WS-subscribe snapshot
  to seed the cic `/umode` modal's AVAILABLE toggles from connect.
  """
  @spec get_supported_umodes(subject(), integer()) ::
          {:ok, [String.t()]} | {:error, :no_session}
  def get_supported_umodes(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :get_supported_umodes)
  end

  @typedoc """
  CP15 B3 — snapshot-ready window-state payload returned by
  `get_window_state/3`. Byte-identical to the event-time broadcast cic
  receives via Phoenix.PubSub for the same transition. One shape per
  window state; cic's event handler does NOT discriminate on
  snapshot-vs-event.
  """
  @type window_state_snapshot ::
          %{
            required(:kind) => :joined | :join_failed | :kicked,
            required(:network) => String.t(),
            required(:channel) => String.t(),
            required(:state) => :joined | :failed | :kicked,
            optional(:reason) => String.t() | nil,
            optional(:numeric) => pos_integer(),
            optional(:by) => String.t()
          }

  @doc """
  Returns the snapshot-ready window-state payload for `channel` in the
  given session.

  Single source of truth for the cold-WS-subscribe push: cic reconnects
  → channel after_join calls this → if the window has a known state,
  push the returned payload as `event` on the socket. Payload shape is
  byte-identical to the event-time broadcast for the same kind so
  cic's renderer doesn't branch on origin.

  Returns `{:error, :not_tracked}` for channels with no recorded
  window state (operator never joined, or the channel is in transient
  `:pending` while an autojoin is in flight).
  """
  @spec get_window_state(subject(), integer(), String.t()) ::
          {:ok, window_state_snapshot()}
          | {:error, :not_tracked | :no_session}
  def get_window_state(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    call_session(subject, network_id, {:get_window_state, channel})
  end

  @doc """
  Returns the per-session cold-WS-subscribe bundle for the user-topic
  after-join snapshot — the umode set (#229), the server-advertised
  supported umodes (#249), the `window_invited` payloads for EVERY
  `:invited` window (#482), the `kicked` / `join_failed` payloads for every
  `:kicked` / `:failed` window (issue 2323), the `dcc_offer` payloads for
  every HELD DCC offer (issue 2089), and the ISUPPORT table + LINELEN
  (#1255) — in ONE round-trip.

  Folded into a single call so `GrappaWeb.GrappaChannel.push_user_snapshot`
  makes ONE per-network `Session.Server` round-trip on the login hot path
  rather than three serial blocking calls (the #482 latency regression:
  a separate `:invited` call deepened the shared-session mailbox under
  concurrent WS load and slowed user-topic broadcasts). `:invited` is a
  user-topic state (cic subscribes per-channel only AFTER seeing it), so
  it rides this snapshot; re-emitting `window_invited` on cold subscribe is
  what keeps the greyed tab from evaporating on reload (the #482 symptom).
  `{:error, :no_session}` when no live `Session.Server` backs the
  `(subject, network)`.
  """
  @spec session_snapshot(subject(), integer()) ::
          {:ok,
           %{
             umodes: [String.t()],
             supported_umodes: [String.t()],
             identified: boolean(),
             account: String.t() | nil,
             invited_windows: [Grappa.Session.Wire.window_invited_payload()],
             rejected_windows: [window_state_snapshot()],
             isupport: Grappa.Session.ISupport.t(),
             linelen: pos_integer()
           }}
          | {:error, :no_session}
  def session_snapshot(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    call_session(subject, network_id, :session_snapshot)
  end

  @doc """
  Returns the cached userhost entry for `nick` in the given session.

  Serves from the in-memory WHOIS-userhost cache — no upstream WHOIS query
  is issued. The cache is populated from JOIN's `nick!user@host` prefix,
  311 RPL_WHOISUSER, and 352 RPL_WHOREPLY. Returns `{:ok, entry}` where
  `entry` is a `Grappa.Session.EventRouter.userhost_entry()` map,
  `{:error, :not_cached}` if the nick is not in the cache (no JOIN/WHOIS/WHO
  data seen for this nick since the session started), `{:error, :no_session}`
  if no session is registered for `(subject, network_id)`, or `{:error,
  :timeout}` if the session's mailbox is saturated past the call deadline
  (`call_session/4`) — callers must handle it, not enumerate only the first
  two (#386: an un-handled `:timeout` crashed the channel `with`/`else`).

  Nick lookup is case-insensitive (ASCII, #121/#525) — callers may pass the
  nick in any case. This cache is consumed by S5's `/ban` mask derivation
  and the #386 `/kb` + BanlistModal mask builder (via the `resolve_userhost`
  channel verb), and is NOT broadcast over PubSub (the data goes stale and
  WHOIS remains the authoritative fallback when the cache misses).
  """
  @spec lookup_userhost(subject(), integer(), String.t()) ::
          {:ok, Grappa.Session.EventRouter.userhost_entry()}
          | {:error, :not_cached | :no_session | :timeout}
  def lookup_userhost(subject, network_id, nick)
      when is_subject(subject) and is_integer(network_id) and is_binary(nick) do
    call_session(subject, network_id, {:lookup_userhost, nick})
  end

  # ---------------------------------------------------------------------------
  # S5.2 — Channel-ops facade functions
  # ---------------------------------------------------------------------------

  @doc """
  Sends `MODE <channel> +ooo... <nicks>` upstream, chunked per ISUPPORT MODES=.
  Multi-nick: the Session.Server fans out to N `MODE` lines if the nick list
  exceeds the server's MODES= limit. Returns `:ok` or `{:error, :no_session}`.
  """
  @spec send_op(subject(), integer(), String.t(), [String.t()]) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_op(subject, network_id, channel, nicks)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_list(nicks) do
    call_session(subject, network_id, {:send_op, channel, nicks})
  end

  @doc "Sends `MODE <channel> -ooo... <nicks>` upstream, chunked per ISUPPORT MODES=."
  @spec send_deop(subject(), integer(), String.t(), [String.t()]) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_deop(subject, network_id, channel, nicks)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_list(nicks) do
    call_session(subject, network_id, {:send_deop, channel, nicks})
  end

  @doc "Sends `MODE <channel> +vvv... <nicks>` upstream, chunked per ISUPPORT MODES=."
  @spec send_voice(subject(), integer(), String.t(), [String.t()]) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_voice(subject, network_id, channel, nicks)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_list(nicks) do
    call_session(subject, network_id, {:send_voice, channel, nicks})
  end

  @doc "Sends `MODE <channel> -vvv... <nicks>` upstream, chunked per ISUPPORT MODES=."
  @spec send_devoice(subject(), integer(), String.t(), [String.t()]) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_devoice(subject, network_id, channel, nicks)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_list(nicks) do
    call_session(subject, network_id, {:send_devoice, channel, nicks})
  end

  @doc """
  Sends `KICK <channel> <nick> :<reason>` upstream.
  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the channel/nick syntax or reason bytes are rejected by
  `Grappa.IRC.Client.send_kick/4`.
  """
  @spec send_kick(subject(), integer(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_kick(subject, network_id, channel, nick, reason)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(nick) and is_binary(reason) do
    call_session(subject, network_id, {:send_kick, channel, nick, reason})
  end

  @doc """
  Sends `MODE <channel> +b <mask>` upstream. If `mask_or_nick` is a bare nick
  (no `!` or `@`), the Session.Server derives the mask from the WHOIS cache:
  `*!*@host` on cache hit, `nick!*@*` on miss. An explicit mask (containing
  `!` or `@`) passes through unchanged.
  Returns `:ok` or `{:error, :no_session}`.
  """
  @spec send_ban(subject(), integer(), String.t(), String.t()) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_ban(subject, network_id, channel, mask_or_nick)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(mask_or_nick) do
    call_session(subject, network_id, {:send_ban, channel, mask_or_nick})
  end

  @doc """
  Sends `MODE <channel> -b <mask>` upstream.
  Returns `:ok` or `{:error, :no_session}`.
  """
  @spec send_unban(subject(), integer(), String.t(), String.t()) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_unban(subject, network_id, channel, mask)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(mask) do
    call_session(subject, network_id, {:send_unban, channel, mask})
  end

  @doc """
  Sends `INVITE <nick> <channel>` upstream (RFC 2812 order: nick first, then channel).
  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the channel/nick syntax is rejected by `Grappa.IRC.Client.send_invite/3`.
  """
  @spec send_invite(subject(), integer(), String.t(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_invite(subject, network_id, channel, nick)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(nick) do
    call_session(subject, network_id, {:send_invite, channel, nick})
  end

  @doc """
  #571 — sends `LUSERS [<mask> [<server>]]` upstream (RFC 2812 §3.4.2). `nil`
  mask + `nil` server = the current server's cached figures; a `mask` filters
  the reply AND (on bahamut, when non-`*`) forces a live recount past the
  180s cache; a `mask` + `server` routes the query to a named remote server.
  Server replies with the 7-numeric bundle (251/252/253?/254/255/265/266)
  which `EventRouter` folds and emits as a typed `:lusers_bundle` wire event
  on `Topic.user/1`.

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}` if a
  non-nil mask/server's syntax is rejected by `Grappa.IRC.Client.send_lusers/3`
  (mirror of `send_motd/3` + `send_links/3`; the channel door validates first,
  but the context contract stays honest for every door). A `server` with no
  `mask` is `{:error, :invalid_line}` (positional framing, RFC 2812 §3.4.2).
  """
  @spec send_lusers(subject(), integer(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_lusers(subject, network_id, mask, server)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(mask) or is_nil(mask)) and (is_binary(server) or is_nil(server)) do
    call_session(subject, network_id, {:send_lusers, mask, server})
  end

  @doc """
  #127 — sends bare `INFO` upstream (primes `info_pending`). Server replies
  with 371 RPL_INFO lines + 374 RPL_ENDOFINFO, which `EventRouter` drains as
  a typed `:server_reply` (source `:info`) wire event on `Topic.user/1` —
  cic renders a dismissable modal. Returns `:ok` or `{:error, :no_session}`.
  """
  @spec send_info(subject(), integer(), reply_to()) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_info(subject, network_id, reply_to)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_info, reply_to})
  end

  @doc """
  #127 — sends bare `VERSION` upstream (primes `version_pending`). Server
  replies with 351 RPL_VERSION, drained as a typed `:server_reply` (source
  `:version`) wire event on `Topic.user/1`. Returns `:ok` or
  `{:error, :no_session}`.
  """
  @spec send_version(subject(), integer(), reply_to()) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_version(subject, network_id, reply_to)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_version, reply_to})
  end

  @doc """
  #127/#374 — sends `MOTD [<target>]` upstream (primes `motd_pending`). `nil`
  = the current server's MOTD; a `target` routes the query through that server
  (RFC 2812 §3.4.1). The 375/372/376 (or 422 ERR_NOMOTD, or 402
  ERR_NOSUCHSERVER for an unknown target) burst is drained as a typed
  `:server_reply` (source `:motd`) wire event on `Topic.user/1` — cic renders
  a dismissable modal. Connect-time MOTD is NOT affected (no pending flag →
  stays on `$server`). Returns `:ok`, `{:error, :no_session}`, or
  `{:error, :invalid_line}` if a non-nil target's syntax is rejected by
  `Grappa.IRC.Client.send_motd/2` (mirror of `send_who/3`; the channel door
  validates first, but the context contract stays honest for every door).
  """
  @spec send_motd(subject(), integer(), String.t() | nil, reply_to()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_motd(subject, network_id, target, reply_to)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(target) or is_nil(target)) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_motd, target, reply_to})
  end

  @doc """
  #992 — sends `ADMIN [<target>]` upstream (primes `admin_pending`). `nil`
  = the connected server's A-line; a `target` routes the query through that
  server (RFC 2812 §3.4.4). The 256/257/258/259 burst — or any of the three
  error terminators, 423 ERR_NOADMININFO / 402 ERR_NOSUCHSERVER / 447
  ERR_RESTRICTED — is drained as a typed `:server_reply` (source `:admin`)
  wire event on `Topic.user/1`, into the same modal /motd uses.

  Read-only server query, so visitors are entitled to it (mirror of /motd
  + /lusers). Returns `:ok`, `{:error, :no_session}`, or
  `{:error, :invalid_line}` if a non-nil target's syntax is rejected by
  `Grappa.IRC.Client.send_admin/2`.
  """
  @spec send_admin(subject(), integer(), String.t() | nil, reply_to()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_admin(subject, network_id, target, reply_to)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(target) or is_nil(target)) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_admin, target, reply_to})
  end

  @doc """
  #238 — sends `LINKS [<mask>]` upstream (primes `links_pending`). `nil`
  = the full server mesh; a `mask` filters the reply to matching server
  names (RFC 2812 §3.4.5). The 364 RPL_LINKS burst + 365 RPL_ENDOFLINKS
  terminator are folded by `EventRouter` into `state.links_pending` and
  drained as a typed `:links_bundle` wire event on `Topic.user/1` — cic
  renders an interactive topology map. A restricted/oper-only network
  answers with a bare 365 (empty bundle → cic shows "hides topology") or
  481 ERR_NOPRIVILEGES (a red `$server` :notice, not a bundle).

  Returns `:ok`, `{:error, :no_session}`, `{:error, :invalid_line}` if a
  non-nil mask's syntax is rejected by `Grappa.IRC.Client.send_links/2`
  (mirror of `send_motd/3`; the channel door validates first, but the
  context contract stays honest for every door), or `{:error,
  :links_in_flight}` (#513b) when a still-pending /links is in flight — the
  caller surfaces "network map already loading" rather than clobbering the
  in-flight request's bundle. A stuck request (withheld 365 / 481 denial)
  self-heals: past the staleness window a fresh /links clobbers + re-sends.
  """
  @spec send_links(subject(), integer(), String.t() | nil, reply_to()) ::
          :ok
          | {:error, :no_session | :invalid_line | :links_in_flight | send_transport_error()}
  def send_links(subject, network_id, mask, reply_to)
      when is_subject(subject) and is_integer(network_id) and
             (is_binary(mask) or is_nil(mask)) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_links, mask, reply_to})
  end

  @doc """
  #247 — the live /notify presence map for `(subject, network_id)`:
  `%{folded_nick => :online | :offline | :unknown}`. `{:error,
  :no_session}` when no session is running — callers surface the DB
  watch list with unknown presence in that case (DB state and live
  state are separate sources of truth; never fake one from the other).
  """
  @spec presence_snapshot(subject(), integer()) ::
          {:ok, %{String.t() => :online | :offline | :unknown}} | {:error, :no_session | :timeout}
  def presence_snapshot(subject, network_id)
      when is_subject(subject) and is_integer(network_id) do
    case call_session(subject, network_id, :presence_snapshot) do
      {:error, _} = err -> err
      map when is_map(map) -> {:ok, map}
    end
  end

  @doc """
  #162 — pushes the current `/ignore` entry list to the live session for
  `(subject, network_id)` so the delivery filter picks it up immediately.
  No live session is a normal `:ok`: every session start, `:transient`
  restarts included, reads the list from `UserSettings` in `init/1`.
  """
  @spec ignores_changed(subject(), integer(), [Ignore.t()]) :: :ok
  def ignores_changed(subject, network_id, entries)
      when is_subject(subject) and is_integer(network_id) and is_list(entries) do
    case call_session(subject, network_id, {:ignores_changed, entries}) do
      :ok ->
        :ok

      {:error, :no_session} ->
        :ok

      {:error, reason} ->
        Logger.warning("ignores_changed sync failed", reason: inspect(reason))
        :ok
    end
  end

  @doc """
  #247 — live watch-list sync after a `Grappa.Notify` mutation while a
  session is up: sends the MONITOR/WATCH add/remove lines and updates
  the session's presence map. `added`/`removed` are display-form nick
  lists (the caller computed the diff). `:ok` on a no-session miss —
  the next (re)connect's end-of-MOTD arm reads the DB list, which
  already carries the mutation, so a missing live session is the
  expected parked/disconnected case, not an error.
  """
  @spec notify_changed(subject(), integer(), [String.t()], [String.t()]) :: :ok
  def notify_changed(subject, network_id, added, removed)
      when is_subject(subject) and is_integer(network_id) and is_list(added) and
             is_list(removed) do
    case call_session(subject, network_id, {:notify_changed, added, removed}) do
      :ok ->
        :ok

      {:error, :no_session} ->
        :ok

      {:error, reason} ->
        Logger.warning("notify_changed sync failed", reason: inspect(reason))
        :ok
    end
  end

  @doc """
  Sends `MODE <channel> <mode>` upstream — the type-A list QUERY form (no
  sign) — and primes the `{channel, mode}` accumulator in
  `state.list_mode_pending` so EventRouter folds that list's row numerics
  into it. On the end numeric the bundle is broadcast on `Topic.user/1` as a
  `banlist_bundle` event (#376/#1251). The accumulator keys on the
  ASCII-folded channel (#364/#525) so the rows drain regardless of upstream
  casing.

  `mode` is a single type-A letter (`b` bans, `e` exempts, `I` invex, `z`
  bahamut restrict, `q` solanum quiet). It is validated against THIS
  network's 005 (`ISupport.chanmodes.a` ∩ `Grappa.Session.ListModes`), so a
  letter the network doesn't advertise — or one grappa has no numeric pair
  for — is refused with `{:error, :unsupported_list_mode}` instead of
  becoming a query that can never terminate.

  Ephemeral — NOT persisted in scrollback. Bundle replaces any prior
  bundle for the same channel + mode.

  Returns `:ok`, `{:error, :no_session}`, `{:error, :unsupported_list_mode}`,
  or `{:error, :invalid_line}` if the syntax is rejected by
  `Grappa.IRC.Client.send_list_mode/3`.
  """
  @spec send_list_mode(subject(), integer(), String.t(), String.t(), reply_to()) ::
          :ok
          | {:error, :no_session | :invalid_line | :unsupported_list_mode | send_transport_error()}
  def send_list_mode(subject, network_id, channel, mode, reply_to)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             is_binary(mode) and (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_list_mode, channel, mode, reply_to})
  end

  @doc """
  Sends `WHOIS [<server>] <nick>` upstream and primes the per-target
  accumulator in `state.whois_pending` so EventRouter folds the
  311/312/313/317/319 numerics into a bundle. The bundle is broadcast on
  `Topic.user/1` as a `whois_bundle` event when 318 RPL_ENDOFWHOIS arrives.

  `server` is the optional RFC 2812 §3.6.2 target-server the query routes
  through (`/whois <server> <nick>`, #198): when non-nil the frame is
  `WHOIS <server> <nick>`, when nil it is the byte-identical single-arg
  `WHOIS <nick>`. The accumulator keys on `nick` either way — the routing
  server only changes which server answers, not the bundle's target.

  Per spec #2: ephemeral — NOT persisted in scrollback. Bundle replaces
  any prior bundle for the same target.

  `origin` (#606) marks who asked: `:user` for an operator-issued `/whois`
  (the single-slot scrollback card), `:rail` for the query-rail
  auto-fetch. It rides in the per-target accumulator and re-emerges on the
  `whois_bundle` wire event as `source`, so each cic store consumes only
  what is addressed to it (a rail auto-fetch never forges the /whois card).
  The channel boundary normalizes an unknown/absent client token to
  `:user`, so the atom reaching here is always one of the two.

  `origin` and `reply_to` (#1088) are orthogonal axes and both survive:
  `origin` says WHICH STORE inside a client consumes the bundle,
  `reply_to` says WHICH CLIENT receives it at all. #606's rule (a `:rail`
  bundle never forges the `/whois` card; a `:user` bundle also refreshes
  the rail when it is showing that nick) is a client-local rule and is
  untouched — it now applies on the requesting client only, which is
  where both stores live. The one behaviour that goes away is the
  cross-device free refresh: a `/whois` typed on the phone no longer
  refreshes the laptop's rail. That is the fan-out this issue removes,
  not a #606 regression.

  `requester_admin?` (issue 2597) says the asking client speaks for a
  grappa admin. It rides in the accumulator beside `reply_to`, and with
  the session's own umode `o`/`O` it decides whether the bundle names
  where the grappa user holding the nick connects from.

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the nick or server syntax is rejected by
  `Grappa.IRC.Client.send_whois/3`.
  """
  @spec send_whois(
          subject(),
          integer(),
          String.t(),
          String.t() | nil,
          :user | :rail,
          reply_to(),
          boolean()
        ) :: :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_whois(subject, network_id, nick, server, origin, reply_to, requester_admin?)
      when is_subject(subject) and is_integer(network_id) and is_binary(nick) and
             (is_binary(server) or is_nil(server)) and origin in [:user, :rail] and
             (is_binary(reply_to) or is_nil(reply_to)) and is_boolean(requester_admin?) do
    call_session(subject, network_id, {:send_whois, nick, server, origin, reply_to, requester_admin?})
  end

  @doc """
  Sends `WHOWAS <nick>` upstream and primes the per-target accumulator
  in `state.whowas_pending` so EventRouter appends 314 entries + folds
  the 312 reuse (logoff_time) into the last entry. The bundle is
  broadcast on `Topic.user/1` as a `whowas_bundle` event when 369
  RPL_ENDOFWHOWAS arrives, or with `not_found: true` on 406
  ERR_WASNOSUCHNICK.

  Per spec #2: ephemeral — NOT persisted in scrollback. Bundle replaces
  any prior bundle for the same target.

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the nick syntax is rejected by `Grappa.IRC.Client.send_whowas/2`.
  """
  @spec send_whowas(subject(), integer(), String.t(), reply_to()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_whowas(subject, network_id, nick, reply_to)
      when is_subject(subject) and is_integer(network_id) and is_binary(nick) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_whowas, nick, reply_to})
  end

  @doc """
  Sends `WHO <target>` upstream and primes the per-target accumulator in
  `state.who_pending` so EventRouter folds 352 RPL_WHOREPLY rows into a
  bundle, drained into ONE ephemeral `{:who_reply, target, users, reply_to}` event
  when 315 RPL_ENDOFWHO arrives. `<target>` is a channel OR a host/nick
  mask (#221, RFC 2812 §3.6.1).

  The target ships upstream RAW (#540 A2 / #537): it may be a channel, a
  mask (#221), or bahamut's extended-WHO flag args (`+s <server>`), and
  folding it as a channel would corrupt a case-sensitive arg. The Server
  derives the accumulator KEY network-aware (`fold_key/2` — normalise the
  network's CASEMAPPING national chars, then ASCII-fold, so `#Chan`/`#chan`
  share one key for concurrent channel-WHO separation) WITHOUT touching the
  wire form. Reply correlation is robust to a key that never matches the
  echoed 315/352 (mask, flag, unsolicited): EventRouter falls back to the
  single-in-flight-WHO rule (WHO is mailbox-serialized).

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the target syntax is rejected by `Grappa.IRC.Client.send_who/2`.
  """
  @spec send_who(subject(), integer(), String.t(), reply_to()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_who(subject, network_id, target, reply_to)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    # #540 A2 / #537 — the target is NOT necessarily a channel: it may be a
    # mask (#221) or bahamut's extended-WHO flag args (`+s <server>`). Folding
    # it corrupts a case-sensitive arg — the `+`-sigil token `+A HelloWorld`
    # (away-message match) would lowercase to `+a helloworld` before it left
    # the bouncer. The raw target ships upstream; the Server derives the
    # accumulator KEY network-aware (`fold_key/2`, for concurrent channel-WHO
    # separation) separately in its handler.
    call_session(subject, network_id, {:send_who, target, reply_to})
  end

  @doc """
  Sends `NAMES <channel>` upstream and primes the per-target accumulator
  in `state.names_pending` so EventRouter folds 353 RPL_NAMREPLY rows
  into a roster. On 366 RPL_ENDOFNAMES (gated on this pending request)
  the roster drains into ONE ephemeral `names_reply` event broadcast on
  the user-level topic — NOT persisted to scrollback (mirror of the
  `whois_bundle` accumulator). cic renders it as a grouped, dismissable
  modal; the authoritative member set still flows via `members_seeded`
  on the channel topic. Joined and non-joined targets behave uniformly
  (#140) — the roster is whatever upstream returns.

  Nicks arrive in the 353 trailing param as a space-separated
  `[prefix]nick` list, `prefix ∈ {@, %, +}` (ops/halfops/voice). The
  prefixes are split into `{nick, modes}` at the drain so cic never
  parses IRC; it buckets by mode into modal sections.

  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the channel syntax is rejected by `Grappa.IRC.Client.send_names/2`.
  """
  @spec send_names(subject(), integer(), String.t(), reply_to()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_names(subject, network_id, channel, reply_to)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) and
             (is_binary(reply_to) or is_nil(reply_to)) do
    call_session(subject, network_id, {:send_names, channel, reply_to})
  end

  @doc """
  Sends `MODE <own_nick> <modes>` upstream — user-mode change on own nick.
  The own nick is read from Session.Server state (populated at 001).
  Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the modes bytes are rejected by `Grappa.IRC.Client.send_umode/3`.
  """
  @spec send_umode(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_umode(subject, network_id, modes)
      when is_subject(subject) and is_integer(network_id) and is_binary(modes) do
    call_session(subject, network_id, {:send_umode, modes})
  end

  @doc """
  Sends `MODE <target> <modes> [params...]` verbatim, with NO chunking.
  This is the raw power-user escape hatch — `/mode #chan +o-v vjt rofl`
  passes the full mixed mode string through as-is. The server is authoritative.
  Returns `:ok` or `{:error, :no_session}`.
  """
  @spec send_mode(subject(), integer(), String.t(), String.t(), [String.t()]) ::
          :ok | {:error, :no_session | send_transport_error()}
  def send_mode(subject, network_id, target, modes, params)
      when is_subject(subject) and is_integer(network_id) and is_binary(target) and
             is_binary(modes) and is_list(params) do
    call_session(subject, network_id, {:send_mode, target, modes, params})
  end

  @doc """
  Sends `TOPIC <channel> :` upstream — empty trailing parameter clears the channel
  topic per RFC 2812 §3.2.4. This is the irssi `/topic -delete` convention.
  The inbound TOPIC event echoed back by the server will update the topic cache
  via EventRouter. Returns `:ok`, `{:error, :no_session}`, or `{:error, :invalid_line}`
  if the channel syntax is rejected by `Grappa.IRC.Client.send_topic_clear/2`.
  """
  @spec send_topic_clear(subject(), integer(), String.t()) ::
          :ok | {:error, :no_session | :invalid_line | send_transport_error()}
  def send_topic_clear(subject, network_id, channel)
      when is_subject(subject) and is_integer(network_id) and is_binary(channel) do
    call_session(subject, network_id, {:send_topic_clear, channel})
  end

  @doc """
  Adds the correct subject FK column to a `Grappa.Scrollback` /
  `Accounts` attrs map — `:user_id` for `{:user, _}` subjects,
  `:visitor_id` for `{:visitor, _}` subjects. Mirror of the
  `messages.user_id` / `messages.visitor_id` XOR check
  (Task 4 migration) and `sessions.user_id` / `sessions.visitor_id`
  XOR check (Task 5 migration).

  Delegates to `Grappa.Subject.put_subject_id/2` (visitor-parity V1
  promotion) so non-Session callers don't need a Boundary dep on
  `Grappa.Session` just to thread a subject FK onto a changeset
  attrs map. Existing in-Session callers (`event_router.ex`,
  `server.ex`) keep using this entry point for delegation
  symmetry — no churn.
  """
  @spec put_subject_id(map(), subject()) :: map()
  def put_subject_id(attrs, subject), do: Grappa.Subject.put_subject_id(attrs, subject)

  # REV-J M14: call_session/3 used to do a bare `GenServer.call/2` with
  # the implicit 5s timeout, surfacing `{:exit, {:timeout, _}}` as a
  # Phoenix 500 with no typed envelope. The sibling call_session/4
  # already had the `try/catch :exit, {:timeout, _} -> {:error, :timeout}`
  # wrapper; pre-fix the two sibling functions created inconsistent
  # caller behaviour. Now /3 delegates to /4 with the GenServer default
  # 5_000ms so every REST verb gets the same `{:error, :timeout}` shape
  # for FallbackController to render.
  defp call_session(subject, network_id, request),
    do: call_session(subject, network_id, request, 5_000)

  defp call_session(subject, network_id, request, timeout_ms) do
    case whereis(subject, network_id) do
      nil ->
        {:error, :no_session}

      pid ->
        try do
          GenServer.call(pid, request, timeout_ms)
        catch
          :exit, {:timeout, _} ->
            {:error, :timeout}

          # #211 phase 6 — the callee Session.Server died DURING the call
          # (crash / `:normal` shutdown / already-gone between `whereis`
          # and `GenServer.call`). Without this clause the callee's exit
          # reason propagated to the CALLER — a visitor whose 2nd-network
          # session is mid-crash (e.g. a 433 nick collision on a shared
          # test leaf) 500'd `GET /networks` via `resolve_network_nick`'s
          # `current_nick` call. A dead session looks like "no session" to
          # callers, not a crash. `:noproc` (registry slot freed),
          # `:normal`/`:shutdown` (clean stop), and any wrapped crash
          # reason (`{:client_exit, _}`, etc.) all collapse to no_session.
          :exit, _ ->
            {:error, :no_session}
        end
    end
  end

  defp cast_session(subject, network_id, request) do
    case whereis(subject, network_id) do
      nil -> {:error, :no_session}
      pid -> GenServer.cast(pid, request)
    end
  end

  # #357 D1 — send-path span helpers.
  @spec subject_kind(subject()) :: :user | :visitor
  defp subject_kind({:user, _}), do: :user
  defp subject_kind({:visitor, _}), do: :visitor

  # Collapse the full `send_privmsg/4` return set to a closed outcome atom for
  # the span stop-metadata. `:no_persist` (services target) and `:ok` (channel
  # send) are the success shapes; every atom error (`:no_session`, `:timeout`,
  # `:persist_unavailable`, …) passes through verbatim; a changeset error
  # collapses to `:error` (nothing dashboard-useful to inspect in a tag).
  @spec send_outcome(
          {:ok, Grappa.Scrollback.Message.t()}
          | {:ok, :no_persist}
          | {:error, atom() | Ecto.Changeset.t()}
        ) :: atom()
  defp send_outcome({:ok, :no_persist}), do: :no_persist
  defp send_outcome({:ok, _}), do: :ok
  defp send_outcome({:error, reason}) when is_atom(reason), do: reason
  defp send_outcome({:error, _}), do: :error
end
