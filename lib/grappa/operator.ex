defmodule Grappa.Operator do
  @moduledoc """
  Host-side operator verbs invoked via `bin/grappa` against the live BEAM.

  Each public function is the target of a `bin/grappa <verb>` dispatch
  through `iex --rpc-eval grappa@grappa "Grappa.Operator.<verb>(...)"`
  (T-2's Erlang-dist + `--rpc-eval` shape). The bash wrapper is a thin
  shell; the operator-facing logic + text formatting live here so that
  one feature = one code path, every door (CLAUDE.md "One feature, one
  code path, every door"):

    * `delete_visitor!/1` — synchronously terminate the visitor's
      `Session.Server` BEFORE deleting the DB row. Frees the
      `SessionRegistry` cap slot in the same call.
    * `reap_visitors!/0` — force `Grappa.Visitors.Reaper` sweep on demand
      instead of waiting up to 60s for the next tick.
    * `reap_visitors/0` (typed sibling) + `reset_circuit/1` —
      M-cluster M-5 HTTP-facing verbs (operator admin console).
      Same orchestration as the bang-variants where they exist; no
      stdout side-effect so the controller can render the result
      into the JSON response.
    * `list_visitors_text!/0`, `list_credentials_text!/0`,
      `list_sessions_text!/0` — print tab-separated operator tables
      (header + rows) for grep / awk pipelines.

  ## Why a dedicated module, not per-context helpers

  Operator UX is a NEW domain — not a property of `Visitors`, `Networks`,
  or `Session` (CLAUDE.md "Reuse the verbs, not the nouns"). Co-locating
  the verbs keeps the rpc-eval surface auditable: any new `bin/grappa`
  verb that touches live state lands here, with the same Boundary deps
  + the same test file.

  ## Output

  Functions print to stdout via `IO.puts/1` then return `:ok`. The
  `:ok` is echoed by `--rpc-eval`'s built-in `inspect/1` of the
  evaluated expression result — same precedent as the T-2 remote-shell
  `--batch` examples.

  Errors propagate as exceptions (e.g. `Ecto.NoResultsError` on unknown
  visitor id) so `bin/grappa` exits non-zero on operator misuse. The
  Operator boundary deliberately does NOT wrap errors in
  `{:ok, _} | {:error, _}` tuples — `bin/grappa` is interactive; a
  crash + stderr line is the right operator UX (clarity over silence).

  ## Boundary

  Deps cover the three lib/ contexts whose live state the verbs read or
  mutate. The `Reaper` module sits in its own top-level boundary
  (`Grappa.Visitors.Reaper`) so it shows up explicitly in the dep list;
  the `Visitor` schema likewise sits in its own top-level boundary
  (`Grappa.Visitors.Visitor`, #415) — the verbs match `%Visitor{}` and
  spec `Visitor.t()`. `Registry` is Erlang stdlib — no boundary entry
  needed.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Grappa.Accounts,
      Grappa.Accounts.User,
      Grappa.Admission,
      Grappa.AdminEvents,
      # #357 — the `db-latency` / `db-latency-reset` verbs render the
      # write-latency aggregate (same snapshot the admin GET renders).
      Grappa.DbLatency,
      Grappa.LiveIntrospection,
      Grappa.Networks,
      Grappa.Networks.Credential,
      Grappa.Networks.Network,
      Grappa.Session,
      # #269 — the admin Visitors-tab Reconnect verb reuses the connect
      # core (admission → backoff-reset → spawn) through the shared
      # orchestrator, same as Bootstrap + NetworksController.
      Grappa.SpawnOrchestrator,
      Grappa.Visitors,
      Grappa.Visitors.Reaper,
      Grappa.Visitors.Visitor
    ]

  alias Grappa.{
    Accounts,
    AdminEvents,
    Admission,
    DbLatency,
    LiveIntrospection,
    Networks,
    Session,
    SpawnOrchestrator,
    Visitors
  }

  alias Grappa.Accounts.User
  alias Grappa.AdminEvents.Wire, as: AdminWire
  alias Grappa.Admission.NetworkCircuit
  alias Grappa.LiveIntrospection.SessionEntry
  alias Grappa.Networks.{Credential, Credentials}
  alias Grappa.Visitors.Visitor

  require Logger

  @disconnect_reason "disconnected by admin"
  @terminate_reason "terminated by admin"
  @user_deleted_reason "account deleted by admin"

  @typedoc """
  Optional admin actor attribution for M-11 admin-event emission.
  `nil` for system / `bin/grappa` invocations; `{user_id, user_name}`
  for admin REST surfaces (controllers thread `conn.assigns.current_subject`).
  """
  @type actor :: nil | {String.t(), String.t()}

  @typedoc """
  Why an admin door could not bring a user session up:
  `connect_credential/1` (the bind) and `update_credential/3` (the restart)
  share it, because they share the spawn core. Each arm is documented on
  `connect_credential/1`.
  """
  @type spawn_error :: :resolve_failed | restart_error()

  @typedoc """
  Why `update_credential/3`'s restart did not come back. `spawn_error/0`
  minus `:resolve_failed`: with no plan to restart INTO, the running session
  is left alone rather than stopped.
  """
  @type restart_error :: :not_found | Admission.capacity_error() | {:start_failed, term()}

  @doc """
  Synchronously terminate the visitor's `Session.Server` (if any) and
  delete the DB row. CASCADE wipes `messages`,
  `accounts_sessions`, `query_windows`, `push_subscriptions`,
  `user_settings`, `read_cursors` in the same transaction (V CP32
  visitor-parity invariant).

  Synchronous: `Session.stop_session/2` waits for the `:DOWN` AND the
  registry-unregister before returning, so the cap slot is free by the
  time `delete_visitor!/1` returns. Operator dashboards reading
  `Admission.check_capacity/1` see the slot back immediately.

  Unknown id: raises `Ecto.NoResultsError` after a stderr line.
  Operator clarity > silence; `bin/grappa` exits non-zero.
  """
  @spec delete_visitor!(Ecto.UUID.t()) :: :ok | no_return()
  def delete_visitor!(id) when is_binary(id) do
    case delete_visitor(id, nil) do
      :ok ->
        :ok

      {:error, :not_found} ->
        IO.puts(:stderr, "visitor #{id} not found")
        raise Ecto.NoResultsError, queryable: Visitor

      # #590 — the pool stayed saturated past the retry budget. A `bin/grappa`
      # operator must see it and exit non-zero (retryable, not a silent no-op).
      {:error, :db_unavailable} ->
        IO.puts(:stderr, "visitor #{id} delete failed — database busy, retry")
        raise "visitor delete deferred: database busy"
    end
  end

  @doc """
  Typed-error sibling of `delete_visitor!/1` for HTTP / programmatic
  callers (M-cluster M-3 admin endpoint `DELETE /admin/visitors/:id`).
  Same orchestration — Session.stop_session BEFORE Visitors.delete so
  the cap slot frees synchronously — but returns
  `{:error, :not_found}` on unknown id instead of raising.

  Side-effect parity with `delete_visitor!/1`: prints the same
  human-readable lines (deleted / orphaned-network / concurrent-reaper).
  The HTTP path captures the return shape for FallbackController; the
  bin/grappa path captures stdout for operator UX. One feature, one
  code path, every door.

  `actor` (M-11) is `nil` for `bin/grappa` invocations + the
  3-arity HTTP wrapper without admin attribution; `{user_id,
  user_name}` for admin REST callers. Threaded into the
  `:visitor_deleted` admin event so the operator console shows
  who triggered the delete.
  """
  @spec delete_visitor(Ecto.UUID.t()) :: :ok | {:error, :not_found | :db_unavailable}
  def delete_visitor(id) when is_binary(id), do: delete_visitor(id, nil)

  @spec delete_visitor(Ecto.UUID.t(), actor()) :: :ok | {:error, :not_found | :db_unavailable}
  def delete_visitor(id, actor) when is_binary(id) do
    case Visitors.get(id) do
      nil ->
        {:error, :not_found}

      visitor ->
        :ok = stop_visitor_session(visitor)

        # #590 — `Visitors.delete/1` degrades a sustained SQLITE_BUSY to
        # `{:error, :db_unavailable}`. This is a client-facing door (admin REST
        # `DELETE /admin/visitors/:id` + `bin/grappa`), so PROPAGATE it: the
        # HTTP path routes through FallbackController to a clean 503, the CLI
        # path raises via `delete_visitor!/1`. Only on a real delete (or a
        # concurrent-reaper `:not_found`) do we emit the `:visitor_deleted`
        # event — a deferred-because-busy delete never fires a misleading
        # "reaped" signal.
        case Visitors.delete(id) do
          {:error, :db_unavailable} = err ->
            :ok = log_delete_outcome(id, visitor, err)
            err

          outcome ->
            :ok = log_delete_outcome(id, visitor, outcome)
            :ok = emit_visitor_deleted(visitor, actor)
            :ok
        end
    end
  end

  @doc """
  Admin-attributed user deletion (`DELETE /admin/users/:id`). Mirrors
  `delete_visitor/2`: stop the user's live `Session.Server`(s) — one per
  bound network — then delete the DB row and emit `:user_deleted`.

  Order is delete-first (guarded) THEN teardown, unlike
  `delete_visitor/2`'s stop-before-delete: `Accounts.delete_user/1`
  carries the last-admin lockout guard (A-4), so stopping sessions first
  would kill the live upstream connections of an admin whose delete we
  then REFUSE. Capturing the bound network ids before the delete lets us
  still stop each live pid after the cascade wipes the credential rows —
  the registered `Session.Server`s outlive their DB rows until we
  terminate them (that outliving IS the leak this fixes: a deleted user
  otherwise keeps a live upstream IRC connection + a live WS receiving
  PubSub pushes until the socket happens to close).

  Socket teardown is the CONTROLLER's job (`UsersController.delete/2` →
  `UserSocket.disconnect_subject/1`); this boundary carries no web deps,
  same split as `AccountDeletion` + `MeController`.

  Returns `{:error, :last_admin}` (target is the sole admin — nothing
  torn down) or `{:error, :not_found}` (row vanished concurrently).

  `actor` is REQUIRED (`{user_id, user_name}`, never `nil`): user
  deletion is admin-REST-only — there is no `bin/grappa` / system door
  the way visitor deletion has — so the `:user_deleted` event always
  carries a real operator. `AdminEvents.Wire.user_deleted/4` rejects a
  nil actor at the boundary; this guard is the same fail-loud contract,
  one call earlier.
  """
  @spec delete_user(User.t(), {String.t(), String.t()}) ::
          :ok | {:error, :not_found | :last_admin}
  def delete_user(%User{} = user, {actor_id, actor_name} = actor)
      when is_binary(actor_id) and is_binary(actor_name) do
    network_ids =
      user |> Credentials.list_credentials_for_user() |> Enum.map(& &1.network_id)

    case Accounts.delete_user(user) do
      :ok ->
        :ok = stop_user_sessions(user, network_ids)
        :ok = emit_user_deleted(user, actor)
        :ok

      {:error, _} = err ->
        err
    end
  end

  @spec emit_user_deleted(User.t(), {String.t(), String.t()}) :: :ok
  defp emit_user_deleted(%User{} = user, {actor_id, actor_name}) do
    AdminEvents.record(AdminWire.user_deleted(user.id, user.name, actor_id, actor_name))
  end

  # Stop every live Session.Server the user owned (one per bound network),
  # captured before the cascade delete dropped the credential rows.
  # Idempotent per network: `stop_session/3` returns `:ok` whether or not
  # a pid is registered, so parked/failed credentials (no live pid) are
  # harmless no-ops. `@user_deleted_reason` is a static literal (no
  # CR/LF/NUL) so the pre-QUIT never returns `:invalid_line`.
  @spec stop_user_sessions(User.t(), [integer()]) :: :ok
  defp stop_user_sessions(%User{id: user_id}, network_ids) do
    Enum.each(network_ids, fn network_id ->
      :ok = Session.stop_session({:user, user_id}, network_id, @user_deleted_reason)
    end)
  end

  @spec emit_visitor_deleted(Visitor.t(), actor()) :: :ok
  defp emit_visitor_deleted(%Visitor{} = v, actor) do
    {actor_id, actor_name} = unpack_actor(actor)
    nick = Credentials.representative_visitor_nick(v.id)
    AdminEvents.record(AdminWire.visitor_deleted(v.id, nick, actor_id, actor_name))
  end

  # #211 phase 7 — a visitor is multi-network; its nick lives per-network on
  # the credential. Stop EVERY attached network's session (the retired
  # `visitors.network_slug` scalar only ever resolved the primary one).
  # Idempotent per network (`stop_session/3` no-ops without a live pid).
  defp stop_visitor_session(%Visitor{id: id}) do
    for %Credential{network_id: network_id} <- Credentials.list_visitor_credentials(id) do
      :ok = Session.stop_session({:visitor, id}, network_id, "visitor deleted by admin")
    end

    :ok
  end

  defp log_delete_outcome(id, %Visitor{id: visitor_id}, :ok) do
    IO.puts("deleted visitor #{id} (#{Credentials.representative_visitor_nick(visitor_id)})")
    :ok
  end

  # Reaper / concurrent operator raced; the post-condition we promised
  # (row gone) is reached but a sibling did the work. Honest log so the
  # operator dashboard distinguishes "I freed the slot" from "someone
  # else already had".
  defp log_delete_outcome(id, _, {:error, :not_found}) do
    IO.puts("visitor #{id} already deleted (concurrent reaper or operator)")
    :ok
  end

  # #590 — a sustained SQLITE_BUSY degraded the delete. Operator-visible line
  # (stderr, mirroring the not-found clause) so a `bin/grappa` invocation and
  # the server log both show the deferral; the caller then propagates
  # `:db_unavailable` (HTTP 503 / CLI raise).
  defp log_delete_outcome(id, _, {:error, :db_unavailable}) do
    IO.puts(:stderr, "visitor #{id} delete deferred — database busy (retry)")
    :ok
  end

  @doc """
  Operator recovery: disarm TOTP for a locked-out account and kill its
  live bearers.

  ## Why this is an rpc verb and not a mix task

  It used to be `mix grappa.reset_totp`, which runs under
  `Mix.Tasks.Grappa.Boot.start_app_silent/0` — a SECOND `:grappa`
  instance in a separate OS process, with its own PubSub and no
  Endpoint. Its DB writes land; anything it signals in-node reaches only
  itself. Recovery is precisely the verb whose in-node effects have to
  take, so the lane was the bug.

  A verb that mutates live-node state belongs in the live node. That is
  what the `rpc` lane is (`bin/grappa reset-totp`, via
  `elixir --rpc-eval`) and what `delete-visitor` already does.

  Unknown account: raises after a stderr line, so `bin/grappa` exits
  non-zero — same contract as `delete_visitor!/1`.
  """
  @spec reset_totp!(String.t()) :: :ok | no_return()
  def reset_totp!(name) when is_binary(name) do
    case Accounts.reset_totp(name) do
      {:ok, _} -> report_reset("disarmed TOTP and revoked sessions for", name)
      {:error, reason} -> fail_reset(reason, name)
    end
  end

  @doc """
  Operator recovery: remove every passkey for a locked-out account,
  restore password login and kill its live bearers.

  Sibling of `reset_totp!/1` — same lane, same reason. See that
  function's note on why neither belongs in a mix task.
  """
  @spec reset_passkeys!(String.t()) :: :ok | no_return()
  def reset_passkeys!(name) when is_binary(name) do
    case Accounts.reset_passkeys(name) do
      {:ok, _} -> report_reset("reset passkeys and sessions for", name)
      {:error, reason} -> fail_reset(reason, name)
    end
  end

  # Reporting and aborting are separate functions on purpose. Folded into one
  # multi-clause helper, the clauses that raise contribute nothing to the
  # success typing, so any honest `@spec` covering the whole input union is a
  # supertype of it and Dialyzer says so. Splitting gives each half a spec
  # that is exactly true: this one always returns, `fail_reset/2` never does.
  @spec report_reset(String.t(), String.t()) :: :ok
  defp report_reset(verb, name), do: IO.puts("#{verb} #{name}")

  # Operator-visible stderr line, then a raise so `bin/grappa` exits non-zero
  # — the `delete_visitor!/1` contract. Silence would read as success.
  @spec fail_reset(:not_found | :db_unavailable, String.t()) :: no_return()
  defp fail_reset(:not_found, name) do
    IO.puts(:stderr, "account not found: #{name}")
    raise Ecto.NoResultsError, queryable: User
  end

  defp fail_reset(:db_unavailable, name) do
    IO.puts(:stderr, "account #{name} reset failed — database busy, retry")
    raise "account reset deferred: database busy"
  end

  @doc """
  Force-run `Grappa.Visitors.Reaper.sweep/0` on demand. Returns `:ok`
  after printing the swept count. The Reaper runs its scheduled tick
  every 60s; this verb is the operator-on-demand variant.
  """
  @spec reap_visitors!() :: :ok
  def reap_visitors! do
    {:ok, n} = Grappa.Visitors.Reaper.sweep()
    IO.puts("reaped #{n} expired visitor(s)")
    :ok
  end

  @doc """
  Typed-error sibling of `reap_visitors!/0` for HTTP / programmatic
  callers (M-cluster M-5 `POST /admin/reaper/run`). Same delegation
  to `Visitors.Reaper.sweep/0`; returns the swept count instead of
  printing it so the HTTP path can render it into the JSON response.
  One feature, one code path, every door.
  """
  @spec reap_visitors() :: {:ok, non_neg_integer()}
  def reap_visitors, do: reap_visitors(nil)

  @doc """
  M-11 admin-event aware variant. Emits the `:reaper_swept` summary
  unconditionally (even on count=0) — operator clicked the button,
  the events tab should confirm. Scheduled-tick path
  (`Reaper.handle_info(:tick, ...)`) suppresses count=0 to avoid
  flooding the ring buffer. Per-row `:visitor_reaped` events fire
  inside `Reaper.sweep/0` regardless of trigger source.
  """
  @spec reap_visitors(actor()) :: {:ok, non_neg_integer()}
  def reap_visitors(actor) do
    {:ok, n} = Grappa.Visitors.Reaper.sweep()
    {actor_id, actor_name} = unpack_actor(actor)

    # actor_id/name not yet threaded into reaper_swept wire shape (the
    # event is :reaper_swept count, not :reaper_swept actor) — but the
    # un-suppressed emit on count=0 IS the operator-attribution
    # signal: scheduled ticks suppress, so any count=0 row in the
    # events tab provably came from a manual reap click. Future
    # cluster may extend the wire shape with actor; today the
    # presence-of-event-on-count-zero is the audit signal.
    _ = {actor_id, actor_name}
    :ok = AdminEvents.record(AdminWire.reaper_swept(n))

    {:ok, n}
  end

  @doc """
  Operator-driven clear of the per-network admission circuit-breaker
  (M-cluster M-5 `POST /admin/circuit/:network_id/reset`). Verifies
  the network row exists first so an unknown id surfaces as
  `{:error, :not_found}` instead of a silent ETS delete on a stale
  FK.

  Returns the post-reset ETS snapshot (`nil` after a successful
  reset — the row is gone). Synchronous: the cast is followed by a
  `:sys.get_state/1` mailbox drain so the caller observes the
  cleared state.
  """
  @spec reset_circuit(integer()) ::
          {:ok, NetworkCircuit.entry() | nil} | {:error, :not_found}
  def reset_circuit(network_id), do: reset_circuit(network_id, nil)

  @doc """
  M-11 admin-event aware variant. Emits a synthetic `:circuit_reset`
  event with actor attribution. The telemetry-side `:circuit, :close,
  reason: :operator_reset` is intentionally `:skip`-ed in
  `Wire.from_telemetry/3` so this synthetic emit is the single
  source for the operator-reset surface.
  """
  @spec reset_circuit(integer(), actor()) ::
          {:ok, NetworkCircuit.entry() | nil} | {:error, :not_found}
  def reset_circuit(network_id, actor) when is_integer(network_id) do
    case Networks.get_network(network_id) do
      nil ->
        {:error, :not_found}

      network ->
        # REV-J M10: synchronous reset via the public verb. Pre-fix this
        # used `NetworkCircuit.reset/1` (cast) + `:sys.get_state/1` to
        # drain the mailbox — a debug primitive that coupled Operator
        # to NetworkCircuit's GenServer-backed-by-ETS internals. The
        # snapshot below now reflects the operator verb because
        # `reset_sync/1` only returns after the ETS delete + telemetry
        # have fired.
        :ok = NetworkCircuit.reset_sync(network_id)

        post = Enum.find(NetworkCircuit.entries(), &match?({^network_id, _, _, _, _}, &1))

        {actor_id, actor_name} = unpack_actor(actor)
        :ok = AdminEvents.record(AdminWire.circuit_reset(network_id, network.slug, actor_id, actor_name))

        {:ok, post}
    end
  end

  @doc """
  M-cluster M-9a: T32 disconnect a live session by `(subject, network_id)`.

  ## Branches

    * `{:user, _} == subject` AND `actor_user_id` matches → reject
      `{:error, :cannot_disconnect_self}`. Server-side gate so an
      operator hitting the URL via curl can't lock themselves out
      either. Visitor subjects never collide with `actor_user_id`
      (admin is always a user), so the check is skipped there.
    * `{:user, user_id}` with a credential row in `:connected` → delegate
      to `Networks.disconnect/2` (sends QUIT upstream, stops the
      Session.Server, transitions `connection_state` to `:parked`,
      broadcasts state change).
    * `{:user, user_id}` with a credential in `:parked | :failed` →
      `:ok` (post-condition met; `Logger.info` records the no-op).
      Operator boundary absorbs `:not_connected` here so the
      controller can stay uniform on 204.
    * `{:user, user_id}` with no credential row → `{:error, :not_found}`.
    * `{:visitor, visitor_id}` → collapse to `terminate_session/3`
      semantics. Visitors carry no `connection_state` to park; the
      uniform-surface choice is "Disconnect == Terminate" for
      visitor pids so cic doesn't grow a subject-discriminated
      parallel state machine.

  `actor_user_id == nil` disables the self-check — reserved for
  future `bin/grappa disconnect-session` operator overrides where
  the rpc-eval path runs as root.

  Logger context: `subject`, `network_id`, and `actor_user_id` are
  inlined into the message body (NOT passed as metadata) to keep the
  global allowlist tight — same pattern as `Session.stop_session/2`'s
  budget-exhaustion line (see `session.ex:230-238`).
  """
  @spec disconnect_session(Session.subject(), integer(), Ecto.UUID.t() | nil) ::
          :ok | {:error, :not_found | :cannot_disconnect_self | :db_unavailable}
  def disconnect_session(subject, network_id, actor_user_id) do
    disconnect_session(subject, network_id, actor_user_id, nil)
  end

  @doc """
  M-11 admin-event aware variant. `actor` is `nil` for `bin/grappa`
  rpc-eval invocations (no Plug.Conn in scope); `{user_id,
  user_name}` for admin REST callers.
  """
  @spec disconnect_session(Session.subject(), integer(), Ecto.UUID.t() | nil, actor()) ::
          :ok | {:error, :not_found | :cannot_disconnect_self | :db_unavailable}
  def disconnect_session({:user, user_id} = subject, network_id, actor_user_id, actor)
      when is_binary(user_id) and is_integer(network_id) and
             (is_binary(actor_user_id) or is_nil(actor_user_id)) do
    # MED-4 (M-11 review): credential lookup BEFORE the self-protect
    # check so a bogus (admin_uuid, missing_network_id) request gets
    # 404 instead of leaking "network exists" via 422 vs 404 differ-
    # entiation. dispatch_user_session returns `{:error, :not_found}`
    # when no credential row matches the (user_id, network_id) pair.
    #
    # REV-J M11: gate `:session_disconnected` emission on the actual
    # `:connected → :parked` transition having occurred. Pre-fix the
    # event fired whenever `disconnect_user_session` returned `:ok`,
    # including the already-`:parked|:failed` no-op branch — the
    # admin events ring buffer falsely claimed "the operator
    # disconnected this session" when nothing happened. Symmetric
    # with the visitor branch which already gates on `Session.whereis/2`.
    with {:ok, %{connection_state: _}} <- Credentials.get_credential_by_ids(user_id, network_id),
         :ok <- guard_not_self(user_id, actor_user_id),
         {:ok, outcome} <- disconnect_user_session(subject, network_id, actor_user_id) do
      if outcome == :transitioned do
        :ok = emit_session_disconnected(:user, user_id, network_id, actor)
      end

      :ok
    end
  end

  def disconnect_session({:visitor, visitor_id} = subject, network_id, actor_user_id, actor)
      when is_binary(visitor_id) and is_integer(network_id) and
             (is_binary(actor_user_id) or is_nil(actor_user_id)) do
    Logger.debug(
      "visitor disconnect collapsed to terminate " <>
        "(subject=#{inspect(subject)} network_id=#{network_id})"
    )

    # Visitor disconnect collapses to terminate (no `:parked` state).
    # Emit `:session_disconnected` ONLY when there's actually a live
    # pid to disconnect from — without this gate, an operator
    # clicking Disconnect on a visitor whose Session.Server already
    # exited (deleted-row race, prior terminate) gets a fabricated
    # event saying "the visitor was just disconnected" when nothing
    # happened. terminate_session/4 still fires its own
    # `:session_terminated` regardless — `Session.stop_session` is
    # idempotent and the wire shape there means "the row stopped
    # being a live pid," which is true post-call either way.
    if Session.whereis(subject, network_id) do
      :ok = emit_session_disconnected(:visitor, visitor_id, network_id, actor)
    end

    terminate_session(subject, network_id, actor_user_id, actor)
  end

  defp guard_not_self(user_id, user_id) when is_binary(user_id),
    do: {:error, :cannot_disconnect_self}

  defp guard_not_self(_, _), do: :ok

  @spec disconnect_user_session(Session.subject(), integer(), Ecto.UUID.t() | nil) ::
          {:ok, :transitioned | :noop} | {:error, :not_found | :db_unavailable}
  defp disconnect_user_session({:user, user_id} = subject, network_id, actor_user_id) do
    case Credentials.get_credential_by_ids(user_id, network_id) do
      {:ok, %{connection_state: state} = cred} when state in [:connected, :failing] ->
        # #1675 — `:failing` belongs on this arm, not the noop one below:
        # the row owns a live session hammering a dead upstream, which is
        # exactly the session an admin reaches for this verb to stop.
        with {:ok, _} <- Networks.disconnect(cred, @disconnect_reason) do
          Logger.info(
            "admin disconnected user session " <>
              "(subject=#{inspect(subject)} network_id=#{network_id} " <>
              "actor_user_id=#{inspect(actor_user_id)})"
          )

          {:ok, :transitioned}
        end

      {:ok, %{connection_state: state}} when state in [:parked, :failed] ->
        Logger.info(
          "admin disconnect on credential already not connected " <>
            "(subject=#{inspect(subject)} network_id=#{network_id} " <>
            "state=#{state} actor_user_id=#{inspect(actor_user_id)})"
        )

        {:ok, :noop}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  @doc """
  M-cluster M-9a: synchronously stop the live `Session.Server` for
  `(subject, network_id)`. Does NOT touch the DB row — for user
  credentials, `connection_state` stays at its current value;
  for visitor rows, the row remains (use
  `delete_visitor/1` for the row-delete variant).

  Idempotent: returns `:ok` whether or not a pid is registered for
  the key (the post-condition — "no live pid" — is met either way).

  Self-protection same as `disconnect_session/3`: 422
  `{:error, :cannot_disconnect_self}` when `actor_user_id` matches
  a user subject. Visitor subjects bypass the check.
  """
  @spec terminate_session(Session.subject(), integer(), Ecto.UUID.t() | nil) ::
          :ok | {:error, :cannot_disconnect_self}
  def terminate_session(subject, network_id, actor_user_id) do
    terminate_session(subject, network_id, actor_user_id, nil)
  end

  @doc """
  M-11 admin-event aware variant. Emits `:session_terminated` after
  the synchronous stop_session.
  """
  @spec terminate_session(Session.subject(), integer(), Ecto.UUID.t() | nil, actor()) ::
          :ok | {:error, :cannot_disconnect_self}
  def terminate_session({:user, user_id}, _, actor_user_id, _)
      when is_binary(user_id) and is_binary(actor_user_id) and user_id == actor_user_id,
      do: {:error, :cannot_disconnect_self}

  def terminate_session(subject, network_id, actor_user_id, actor)
      when is_integer(network_id) and (is_binary(actor_user_id) or is_nil(actor_user_id)) do
    _ = best_effort_quit(subject, network_id)
    :ok = Session.stop_session(subject, network_id)

    Logger.info(
      "admin terminated session " <>
        "(subject=#{inspect(subject)} network_id=#{network_id} " <>
        "actor_user_id=#{inspect(actor_user_id)})"
    )

    {subject_kind, subject_id} = subject
    :ok = emit_session_terminated(subject_kind, subject_id, network_id, actor)
    :ok
  end

  # `@terminate_reason` is a literal module attribute with no CR/LF/NUL,
  # so `Session.send_quit/3` will never return `:invalid_line` — we don't
  # plug for it. If a future hand swaps the reason to bytes that fail
  # `Identifier.safe_line_token?/1`, the bare match crashes loudly and
  # the operator sees "fix the reason constant" rather than a silent
  # swallow. The `:no_session` branch IS reachable (no live pid is the
  # happy case for a hard terminate), and so is `:not_registered` (issue
  # 2728): a session the network has not registered yet has no upstream
  # presence to QUIT, and the stop that follows closes its socket. Before
  # 2728 the no-Client half of that answered `:no_socket` and crashed here.
  defp best_effort_quit(subject, network_id) do
    case Session.send_quit(subject, network_id, @terminate_reason) do
      :ok -> :ok
      {:error, :no_session} -> :ok
      {:error, :not_registered} -> :ok
    end
  end

  @doc """
  #269: bring a downed visitor `(subject, network_id)` session back up —
  the Reconnect half of the admin Visitors-tab Disconnect ⇄ Reconnect
  toggle. Visitor-only: users park/reconnect their OWN sessions via
  `PATCH /networks/:id`; the admin Visitors-tab reconnect targets a
  specific visitor's `(visitor, network)` session on the operator's behalf.

  Reuses the connect core the visitor `PATCH /networks/:id` path drives —
  `Grappa.Visitors.SessionPlan.resolve/2` → `Grappa.SpawnOrchestrator.spawn/4`
  with the `:visitor_reconnect` flow (so the per-network + per-IP caps gate
  the visitor pool, mirroring `GrappaWeb.NetworkSpawn.orchestrate/4`). No
  verb is rebuilt here (CLAUDE.md "reuse the verbs, not the nouns"): this is
  the disconnect verb's sibling, one call up from the shared spawn.

  `source_ip` is `nil` — there is no `Plug.Conn` in the operator boundary,
  same as the identity-bounce path (`NetworksController.identity_capacity_input/2`);
  the visitor's own `requesting_subject` self-excludes its live browser
  session from the per-IP cap on the respawn.

  Idempotent: an already-live session yields `:already_started` → `:ok`
  (no bounce — `spawn/4`, not `reconnect/5`). Errors:

    * `{:error, :not_found}` — the visitor row or the network row is gone
      (or the credential unbound between admission and spawn → `:ignored`).
    * `{:error, :resolve_failed}` — the visitor holds no credential on this
      network, or the network has no enabled server. Mirrors
      `NetworksController.resolve_plan/3`'s typed collapse so
      `FallbackController` renders 500 `session_plan_resolve_failed`.
    * `Admission.capacity_error()` / `{:start_failed, term()}` — propagated
      verbatim from `SpawnOrchestrator.spawn/4`.
  """
  @spec reconnect_session({:visitor, Ecto.UUID.t()}, integer()) ::
          :ok
          | {:error, :not_found | :resolve_failed | Admission.capacity_error() | {:start_failed, term()}}
  def reconnect_session({:visitor, visitor_id} = subject, network_id)
      when is_binary(visitor_id) and is_integer(network_id) do
    with {:ok, visitor} <- fetch_visitor(visitor_id),
         {:ok, network} <- fetch_network(network_id),
         {:ok, plan} <- resolve_visitor_plan(visitor, network) do
      spawn_visitor_reconnect(subject, network_id, plan)
    end
  end

  @spec fetch_visitor(Ecto.UUID.t()) :: {:ok, Visitor.t()} | {:error, :not_found}
  defp fetch_visitor(visitor_id) do
    case Visitors.get(visitor_id) do
      nil -> {:error, :not_found}
      %Visitor{} = visitor -> {:ok, visitor}
    end
  end

  @spec fetch_network(integer()) :: {:ok, Networks.Network.t()} | {:error, :not_found}
  defp fetch_network(network_id) do
    case Networks.get_network(network_id) do
      nil -> {:error, :not_found}
      %Networks.Network{} = network -> {:ok, network}
    end
  end

  # Mirror of `NetworksController.resolve_plan/3`'s visitor arm: collapse
  # every `SessionPlan.resolve/2` failure (`:network_unconfigured` /
  # `:no_server`) to `:resolve_failed` so FallbackController renders the
  # uniform 500 `session_plan_resolve_failed`.
  @spec resolve_visitor_plan(Visitor.t(), Networks.Network.t()) ::
          {:ok, Session.start_opts()} | {:error, :resolve_failed}
  defp resolve_visitor_plan(%Visitor{} = visitor, %Networks.Network{} = network) do
    case Grappa.Visitors.SessionPlan.resolve(visitor, network) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        Logger.warning(
          "admin reconnect: visitor session plan resolve failed " <>
            "(visitor_id=#{visitor.id} network_id=#{network.id} reason=#{inspect(reason)})"
        )

        {:error, :resolve_failed}
    end
  end

  # The admission → backoff-reset → spawn dance for a visitor reconnect.
  # `:visitor_reconnect` flow (subject_kind :visitor) so the cap + circuit
  # gate the visitor pool; `source_ip: nil` (no conn) mirrors the identity
  # bounce; `requesting_subject` self-excludes the visitor's own live
  # browser session from the per-IP cap. `:spawned` (fresh) and
  # `:already_started` (already live) both collapse to `:ok`; `:ignored`
  # (row unbound mid-spawn) surfaces as `:not_found`.
  @spec spawn_visitor_reconnect(Session.subject(), integer(), Session.start_opts()) ::
          :ok | {:error, :not_found | Admission.capacity_error() | {:start_failed, term()}}
  defp spawn_visitor_reconnect(subject, network_id, plan) do
    capacity_input = %{
      network_id: network_id,
      source_ip: nil,
      flow: :visitor_reconnect,
      requesting_subject: subject
    }

    case SpawnOrchestrator.spawn(subject, network_id, plan, capacity_input) do
      {:ok, :spawned, _} -> :ok
      {:ok, :already_started, _} -> :ok
      {:ok, :ignored} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  #1163: dial the upstream for a USER credential the operator has just
  bound, and commit `:connected` only if it comes up. The user twin of
  `reconnect_session/2` — same admission → backoff-reset → spawn core
  through `SpawnOrchestrator.spawn/4`, so the bind door and the boot
  door (`Grappa.Bootstrap`) cannot drift.

  ## Why not `GrappaWeb.NetworkSpawn.orchestrate/4`

  That helper builds the capacity input from the REQUEST's IP, which is
  right for the two self-serve doors it serves (a user connecting their
  own network) and wrong here: the requester is an admin, the subject is
  somebody else. Counting the admin's IP against the target user's cap
  would refuse the fifth bind of an evening for a reason that has nothing
  to do with the user being bound. `source_ip: nil` +
  `requesting_subject: {:user, _}` is the shape `reconnect_session/2`
  already uses for the same admin-on-behalf-of reason.

  ## U-0 ordering

  Spawn FIRST, commit `:connected` only on success (the invariant
  `NetworksController.apply_transition/5` upholds for PATCH /connect and
  `SessionController.spawn_or_rollback/4` for accretion). The caller binds
  the row `:parked`; a refused spawn therefore leaves a `:parked`
  credential — a normal, recoverable state — never the
  `:connected`-with-no-Session.Server wedge where the UI reads CONNECTED
  and every `POST /messages` 404s.

  Errors mirror `reconnect_session/2` verbatim:

    * `{:error, :resolve_failed}` — no enabled server on the network, or
      the user row is gone (`SessionPlan.resolve/1`). The servers-bound
      rule stays where it is: this is Bootstrap's resolver, not a softer
      copy of it.
    * `{:error, :not_found}` — the credential was unbound between the
      admission check and the spawn (`Session.Server.init/1` → `:ignore`).
    * `Admission.capacity_error()` / `{:start_failed, term()}` — verbatim
      from `SpawnOrchestrator.spawn/4`.
    * `{:error, :db_unavailable}` — the session came up but the row could
      not be written, so it was stopped again (`Networks.connect/1`). Not a
      `spawn_error/0`: the spawn worked, and the wire has no such
      `session_error`.
  """
  @spec connect_credential(Credential.t()) ::
          {:ok, Credential.t()} | {:error, spawn_error() | :db_unavailable}
  def connect_credential(%Credential{user_id: user_id, network_id: network_id} = credential)
      when is_binary(user_id) do
    with {:ok, plan} <- resolve_user_plan(credential),
         :ok <- spawn_user_bind({:user, user_id}, network_id, plan) do
      Networks.connect(credential)
    end
  end

  # Mirror of `resolve_visitor_plan/2` on the user arm: collapse every
  # `SessionPlan.resolve/1` failure (`:no_server` / `:user_not_found`) to
  # the uniform `:resolve_failed`.
  @spec resolve_user_plan(Credential.t()) ::
          {:ok, Session.start_opts()} | {:error, :resolve_failed}
  defp resolve_user_plan(%Credential{} = credential) do
    case Networks.SessionPlan.resolve(credential) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        Logger.warning(
          "admin credential: user session plan resolve failed " <>
            "(user_id=#{credential.user_id} network_id=#{credential.network_id} " <>
            "reason=#{inspect(reason)})"
        )

        {:error, :resolve_failed}
    end
  end

  # The admission → backoff-reset → spawn dance for an admin bind.
  # `:admin_credential_bind` flow (subject_kind `:user`) so the network
  # total + circuit gate the user pool under a tag that names the surface;
  # `source_ip: nil` because the admin's IP is not the subject's (see
  # `connect_credential/1`). `:already_started` collapses to `:ok` — a
  # rebind of a network the user is somehow already live on keeps the live
  # session, it does not bounce it.
  @spec spawn_user_bind(Session.subject(), integer(), Session.start_opts()) ::
          :ok | {:error, :not_found | Admission.capacity_error() | {:start_failed, term()}}
  defp spawn_user_bind(subject, network_id, plan) do
    capacity_input = %{
      network_id: network_id,
      source_ip: nil,
      flow: :admin_credential_bind,
      requesting_subject: subject
    }

    case SpawnOrchestrator.spawn(subject, network_id, plan, capacity_input) do
      {:ok, :spawned, _} -> :ok
      {:ok, :already_started, _} -> :ok
      {:ok, :ignored} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  #2474: the admin credential edit
  (`PATCH /admin/credentials/:user_id/:network_id`), together with what it
  does to the live session.

  A change to `:password` or `:auth_method` cannot reach a session that is
  already up: those bytes are spent once, at registration. So against a LIVE
  session it RESTARTS it, through the `SpawnOrchestrator.reconnect/5` bounce
  (QUIT, stop, then admission → spawn under the row just written). Any other
  change, or no live session, leaves the session alone and the next spawn
  reads the row.

  That includes `:autojoin_channels` (issue 2724). A live session keeps the
  autojoin set its `init/1` read, so an added channel is not joined and a
  removed one is not forgotten until the next `init/1`. Even then, a removed
  channel the session sits in comes back through `last_joined_channels`. In
  the same edit as a `:password` / `:auth_method` change, the new list
  arrives now, with the restart.

  The third element says what became of the session:

    * `:left_alone` — nothing to restart.
    * `:spawned` — bounced, and the successor runs under the new
      credential. The row is NOT written: it keeps what the old session left
      in it and the successor corrects it from there (`mark_registered/1` at
      001, `mark_failed/2` on a rejection), so a `:failing` row is never
      promoted to a registration nobody has seen (#1675).
    * `{:stopped, reason}` — the session is gone and could not be brought
      back. The row is `:parked` (`Networks.mark_parked/2`) with the refusal
      as its reason, and the parked row is the one returned.

  Before #2474 this verb stopped the session and stopped there, leaving the
  row `:connected` with no `Session.Server` behind it: the UI read
  CONNECTED, the admin view said no pid, every `POST /messages` 404'd and
  nothing ever respawned it. The restart is `connect_credential/1`'s twin
  (#1163, the bind that dials): both admin doors bring a session up through
  the admission → spawn core boot uses, so an edit and a bind cannot drift.
  """
  @spec update_credential(User.t(), Networks.Network.t(), map()) ::
          {:ok, Credential.t(), :left_alone | :spawned | {:stopped, restart_error()}}
          | {:error, :not_found | :db_unavailable | Ecto.Changeset.t()}
  def update_credential(%User{} = user, %Networks.Network{} = network, attrs) when is_map(attrs) do
    with {:ok, updated} <- Credentials.update_credential(user, network, attrs) do
      if restartable?(updated, attrs),
        do: restart_credential(updated),
        else: {:ok, updated, :left_alone}
    end
  end

  # An auth-touching change, against a session the row says should be up AND
  # that is. A `:parked` / `:failed` row with a live pid is the divergence a
  # connect or a disconnect in flight opens (the U-0 window): restarting
  # through it could strand a session behind a row that says down, or park
  # one a connect is about to promote.
  @spec restartable?(Credential.t(), map()) :: boolean()
  defp restartable?(%Credential{connection_state: state, user_id: user_id, network_id: network_id}, attrs) do
    auth_touching?(attrs) and state in [:connected, :failing] and
      Session.whereis({:user, user_id}, network_id) != nil
  end

  # The fields spent at registration and never again. The rest wait for the
  # next spawn, `autojoin_channels` included: nothing reads it on a JOIN, and
  # a live session keeps the set its `init/1` read (issue 2724).
  @spec auth_touching?(map()) :: boolean()
  defp auth_touching?(attrs) do
    keys = attrs |> Map.keys() |> Enum.map(&to_string/1)
    "password" in keys or "auth_method" in keys
  end

  @spec restart_credential(Credential.t()) ::
          {:ok, Credential.t(), :left_alone | :spawned | {:stopped, restart_error()}}
          | {:error, :db_unavailable}
  defp restart_credential(%Credential{} = credential) do
    case resolve_user_plan(credential) do
      {:ok, plan} ->
        bounce_credential(credential, plan)

      # Nothing to restart INTO (no enabled server, or the user row is gone):
      # the running session is left as it is, as the identity door leaves it,
      # rather than torn down for a successor that cannot come.
      # `resolve_user_plan/1` has logged why.
      {:error, :resolve_failed} ->
        {:ok, credential, :left_alone}
    end
  end

  @spec bounce_credential(Credential.t(), Session.start_opts()) ::
          {:ok, Credential.t(), :spawned | {:stopped, restart_error()}}
          | {:error, :db_unavailable}
  defp bounce_credential(%Credential{user_id: user_id, network_id: network_id} = credential, plan) do
    case bounce_user({:user, user_id}, network_id, plan) do
      :ok ->
        {:ok, credential, :spawned}

      # `Session.Server.init/1` answered `:ignore`: the credential was unbound
      # mid-restart, or a static-mapping hold refused the egress and is
      # marking the row `:failed` itself (#543). Either way the row is not
      # this verb's to park, and parking it would race that `:failed` write
      # (`mark_failed/2` refuses a `:parked` row).
      {:error, :not_found} ->
        Logger.warning(
          "admin credential update: restart ignored by the session " <>
            "(user_id=#{user_id} network_id=#{network_id})"
        )

        {:ok, credential, {:stopped, :not_found}}

      {:error, reason} ->
        Logger.warning(
          "admin credential update: restart refused " <>
            "(user_id=#{user_id} network_id=#{network_id} reason=#{inspect(reason)})"
        )

        with {:ok, parked} <-
               Networks.mark_parked(
                 credential,
                 "credentials changed; restart refused: #{Credentials.AdminWire.error_tag(reason)}"
               ) do
          {:ok, parked, {:stopped, reason}}
        end
    end
  end

  # The bounce twin of `spawn_user_bind/3`. `SpawnOrchestrator.reconnect/5`
  # stops the live session before it spawns, so the slot is free and a clean
  # run answers `:spawned`; `:already_started` means a concurrent connect won
  # the slot, and that session read the row this edit had already committed.
  @spec bounce_user(Session.subject(), integer(), Session.start_opts()) ::
          :ok | {:error, :not_found | Admission.capacity_error() | {:start_failed, term()}}
  defp bounce_user(subject, network_id, plan) do
    capacity_input = %{
      network_id: network_id,
      source_ip: nil,
      flow: :admin_credential_update,
      requesting_subject: subject
    }

    case SpawnOrchestrator.reconnect(subject, network_id, plan, capacity_input, "credentials changed") do
      {:ok, :spawned, _} -> :ok
      {:ok, :already_started, _} -> :ok
      {:ok, :ignored} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  Print active visitors (anon TTL not yet elapsed + identified
  never-expires rows) as a tab-separated table: header + one row per
  visitor. #211 phase 7 — identity-wide columns only (id, expires_at,
  identified, ip, inserted_at); the per-network nick lives on the
  credentials table (`list_credentials_text!`) now that a visitor is
  multi-network.
  """
  @spec list_visitors_text!() :: :ok
  def list_visitors_text! do
    IO.puts(Enum.join(visitor_columns(), "\t"))

    Enum.each(Visitors.list_active(), fn %Visitor{} = v ->
      # #211 phase 7 — "identified" is DERIVED from the credentials (≥1
      # NickServ secret), NOT `expires_at IS NULL`. commit_password/3 no
      # longer clears expires_at, so a registered visitor carries an
      # anon-shaped TTL value; the nil check would print `false` for every
      # post-phase-7 registered visitor. Route through the same source of
      # truth every other surface uses (Reaper, admin wire, /me wire).
      identified = if Credentials.visitor_registered?(v.id), do: "true", else: "false"

      row = [
        v.id,
        format_datetime(v.expires_at),
        identified,
        v.ip || "",
        format_datetime(v.inserted_at)
      ]

      IO.puts(Enum.join(row, "\t"))
    end)

    :ok
  end

  @doc """
  Print every bound `(user, network)` credential as a tab-separated
  table: header + one row per binding regardless of `connection_state`.
  Columns: user_id, network_slug, nick, state, connection_state_reason.

  Operator triage of a stuck network needs ALL credential states
  (`:connected`, `:parked`, `:failed`) — not just `:connected`. Uses
  `Credentials.list_all_credentials/0`, which drops the
  `:connected`-only filter that `list_credentials_for_all_users/0`
  applies for Bootstrap's spawn loop.
  """
  @spec list_credentials_text!() :: :ok
  def list_credentials_text! do
    IO.puts(Enum.join(credential_columns(), "\t"))

    Enum.each(Credentials.list_all_credentials(), fn cred ->
      row = [
        cred.user_id,
        cred.network.slug,
        cred.nick,
        Atom.to_string(cred.connection_state),
        cred.connection_state_reason || ""
      ]

      IO.puts(Enum.join(row, "\t"))
    end)

    :ok
  end

  @doc """
  Print every live `Session.Server` registered in `Grappa.SessionRegistry`
  as a tab-separated table: header + one row per process. Columns:
  subject_kind, subject_id, network_id, pid, alive, mailbox_len,
  memory_kb. The introspection columns surface mailbox bloat / leaks —
  the #1 thing operators chase on a stuck session.

  Pre-M-4 this verb owned the `Registry.select` + `Process.info`
  projection inline; the M-4 admin console needed the same data as
  JSON, so the projection moved into `Grappa.LiveIntrospection`. The
  text formatter is the second door — one feature, one code path
  (CLAUDE.md "every door").
  """
  @spec list_sessions_text!() :: :ok
  def list_sessions_text! do
    IO.puts(Enum.join(session_columns(), "\t"))

    Enum.each(LiveIntrospection.list_sessions(), fn %SessionEntry{} = entry ->
      {subject_kind, subject_id} = entry.subject

      row = [
        Atom.to_string(subject_kind),
        subject_id,
        Integer.to_string(entry.network_id),
        # nil = the pid deregistered between the scan and the nick read.
        # Rendered as "-" rather than blank so the tab-separated columns
        # stay aligned for `cut -f`.
        entry.nick || "-",
        inspect(entry.pid),
        to_string(entry.alive),
        Integer.to_string(entry.mailbox_len),
        Integer.to_string(div(entry.memory_bytes, 1024))
      ]

      IO.puts(Enum.join(row, "\t"))
    end)

    :ok
  end

  @doc """
  #357 — print the SQLite write-latency / repo query-latency aggregate as
  tab-separated tables (`bin/grappa db-latency`). Renders the same
  `Grappa.DbLatency.snapshot/0` the admin `GET /admin/db_latency` returns
  (one feature, one code path, every door). Reset first
  (`bin/grappa db-latency-reset`), wait the sample window (~25s under
  load), then read — the counters are cumulative-since-reset.
  """
  @spec db_latency_text!() :: :ok
  def db_latency_text! do
    snapshot = DbLatency.snapshot()

    IO.puts("# queries (repo.query) — desc by total_ms")
    IO.puts(Enum.join(query_latency_columns(), "\t"))

    Enum.each(snapshot.queries, fn row ->
      IO.puts(
        Enum.join(
          [
            to_string(row.source),
            Atom.to_string(row.op),
            Integer.to_string(row.n),
            fmt_ms(row.total_ms),
            fmt_ms(row.queue_ms),
            fmt_ms(row.mean_ms),
            fmt_ms(row.max_ms),
            fmt_ms(row.p50_ms),
            fmt_ms(row.p95_ms),
            fmt_ms(row.p99_ms)
          ],
          "\t"
        )
      )
    end)

    IO.puts("# spans (D1 write-path)")
    IO.puts(Enum.join(span_latency_columns(), "\t"))
    IO.puts(span_row_text("send_privmsg", snapshot.send_privmsg))
    IO.puts(span_row_text("persist", snapshot.persist))

    IO.puts("# contention")
    IO.puts(Enum.join(contention_columns(), "\t"))
    c = snapshot.contention

    IO.puts(
      Enum.join(
        [
          Integer.to_string(c.n),
          Integer.to_string(c.queue_timeout),
          Integer.to_string(c.busy_locked),
          Integer.to_string(c.interrupted),
          Integer.to_string(c.dropped)
        ],
        "\t"
      )
    )

    # #1420 — the holder side. Printed LAST and one block per episode rather
    # than as a table row: the payload that answers "why did the holder
    # pause" is a stacktrace, and a stacktrace does not fit a column.
    IO.puts("# lock stalls (write-lock holder vs waiters) — newest first")

    Enum.each(snapshot.lock_stalls, fn stall ->
      IO.puts(
        "#{stall.phase}#{attribution_column(stall.attribution)}\tat=#{stall.observed_at}" <>
          "\tsubject=#{lock_stall_field(stall.subject_pid)}" <>
          "\telapsed_ms=#{lock_stall_field(stall.elapsed_ms)}" <>
          "\twaiters=#{waiters_column(stall.waiter_count)}" <>
          "#{announced_column(stall.announced)}#{parked_column(stall)}"
      )

      Enum.each(lock_stall_detail_lines(stall), &IO.puts/1)
    end)

    :ok
  end

  # issue 1960 — the verdict rides next to the phase, because on a `:detected`
  # row it is what says whether `subject=` names a HOLDER, the longest queued
  # writer, or the longest process parked in the NIF. Absent on `:resolved`,
  # where the question does not arise: printing `attribution=` there would
  # invite a reader to interpret the blank.
  @spec attribution_column(DbLatency.lock_stall_row_attribution()) :: String.t()
  defp attribution_column(nil), do: ""
  defp attribution_column(attribution), do: "/#{attribution}"

  # #1687 — a row with nothing named has no subject and no measurement, and
  # the column has to SAY so. Interpolating the nil would print `subject=`,
  # which reads as a formatting slip rather than as the finding it is.
  @spec lock_stall_field(String.t() | non_neg_integer() | nil) :: String.t()
  defp lock_stall_field(nil), do: "unattributed"
  defp lock_stall_field(value), do: to_string(value)

  # #1888 — a closing bracket counts no queue, and the column has to SAY that
  # rather than print `waiters=` (reads as a formatting slip) or `waiters=0`
  # (asserts a measurement nobody took). `lock_stall_field/1` is the wrong
  # voice here: its `unattributed` names the #1687 finding, not an uncounted
  # column.
  @spec waiters_column(non_neg_integer() | nil) :: String.t()
  defp waiters_column(nil), do: "not counted"
  defp waiters_column(count), do: to_string(count)

  # Only the closing bracket can answer this, so the column appears only
  # there. Printing `announced=` on the two phases where the question does not
  # arise would invite the reader to interpret a nil as a "no".
  @spec announced_column(boolean() | nil) :: String.t()
  defp announced_column(nil), do: ""
  defp announced_column(true), do: "\tannounced=yes"
  defp announced_column(false), do: "\tannounced=NO"

  # The two blocks are separate because the phases carry different halves.
  # A `:resolved` row has neither (the episode is over, nothing left to
  # inspect) and still renders as its header line alone — `waiters` is `[]`
  # there, so that behaviour is preserved by the data, not by a clause.
  #
  # 🔴 The clause this replaces was `%{holder: nil} -> []`, which would have
  # thrown away an unattributed row's ENTIRE payload: those waiters and
  # their stacks are the only thing such an episode can honestly show, and
  # they are what separates "blocked on the lock" from "queued for a
  # connection".
  @spec lock_stall_detail_lines(DbLatency.lock_stall_row()) :: [String.t()]
  defp lock_stall_detail_lines(%{subject: subject, caller: caller, waiters: waiters, parked: parked} = stall) do
    subject_lines(stall.attribution, subject) ++
      caller_lines(caller) ++
      Enum.map(waiters, &"  waiter #{&1.pid} waiting #{&1.elapsed_ms}ms at #{&1.current_function}") ++
      Enum.map(parked, &"  parked #{&1.pid} in the NIF #{&1.elapsed_ms}ms at #{&1.current_function}")
  end

  # #1901 — the census counts a ROSTER, not a queue, and the two must not be
  # read off the same column: `waiters=` says how many writers were provably
  # blocked, while this says how many processes were inside the SQLite NIF,
  # one of which IS the holder and none of which can be singled out.
  # Conditional for the same reason `announced_column/1` is — printing
  # `parked=0` on the three phases that never took a census would invite the
  # reader to interpret it as "the NIF was empty".
  @spec parked_column(DbLatency.lock_stall_row()) :: String.t()
  defp parked_column(%{parked: []}), do: ""

  defp parked_column(%{parked: parked} = stall) do
    "\tparked=#{length(parked)}" <>
      "\tregistered=#{stall.registered_holders}h/#{stall.registered_waiters}w"
  end

  # #1888 — the write path a `:resolved` row names. Labelled "write path" and
  # not "holder at", deliberately: this stack was taken as the transaction
  # ENDED, so it says which caller opened it and says nothing about where the
  # holder paused. Rendering it under the holder's wording would hand an
  # operator a frame to blame that was never measured.
  @spec caller_lines(map() | nil) :: [String.t()]
  defp caller_lines(nil), do: []

  defp caller_lines(caller) do
    ["  write path #{caller.pid} (#{caller.initial_call})"] ++
      Enum.map(caller.stacktrace, &"    #{&1}")
  end

  # 🔴 issue 1960 — the LABEL is chosen by the verdict, and that is the whole
  # reason this takes an attribution. One row shape now carries three
  # subjects, and rendering all three under the old `holder at` wording would
  # hand an operator a HOLDER to blame on the two verdicts that never observed
  # a hold — the same claim `subject_clause/3` in `Grappa.Repo.LockWatch`
  # refuses to make in the log line this row mirrors.
  @spec subject_lines(DbLatency.lock_stall_row_attribution(), map() | nil) :: [String.t()]
  defp subject_lines(_, nil), do: []

  defp subject_lines(attribution, subject) do
    [
      "  #{subject_label(attribution)} at #{subject.current_function} " <>
        "(#{subject.status}, mailbox #{subject.message_queue_len})"
    ] ++
      Enum.map(subject.stacktrace, &"    #{&1}")
  end

  # No `nil` clause, and Dialyzer is right to insist: a row with no
  # attribution is a `:resolved` one, whose `subject` is nil, so
  # `subject_lines/2`'s first clause has already returned. A `nil` arm here
  # would be an unreachable label for a block that is never rendered.
  @spec subject_label(:named | :none | :cohort) :: String.t()
  defp subject_label(:named), do: "holder"
  defp subject_label(:none), do: "longest waiter"
  defp subject_label(:cohort), do: "longest parked"

  @doc """
  #357 — zero the `Grappa.DbLatency` counters (`bin/grappa
  db-latency-reset`) to open a fresh sample window before `db-latency`.
  """
  @spec reset_db_latency!() :: :ok
  def reset_db_latency! do
    :ok = DbLatency.reset()
    IO.puts("db_latency counters reset")
    :ok
  end

  ## Column headers

  defp visitor_columns,
    do: ["id", "expires_at", "identified", "ip", "inserted_at"]

  defp credential_columns,
    do: ["user_id", "network_slug", "nick", "state", "connection_state_reason"]

  # #618 — `nick` is the LIVE nick, not the configured one. It sits next to
  # subject_id because "who does this pid answer to upstream" is identity,
  # not a vital sign, and a `<nick>_` here against a different credential
  # nick is the whole tell that a ghost recovery failed.
  defp session_columns,
    do: [
      "subject_kind",
      "subject_id",
      "network_id",
      "nick",
      "pid",
      "alive",
      "mailbox_len",
      "memory_kb"
    ]

  # #1901 — `max_ms` and the three quantiles sit AFTER `mean_ms` rather than
  # replacing it: the mean is what mechanisms 1 and 3 of #357 are read from
  # (`send_privmsg.mean_ms − persist.mean_ms`), and removing it to tidy the
  # table would break a reading that is documented above and in OPERATIONS.
  # The quantiles are bucket UPPER bounds — `Grappa.DbLatency.Distribution`
  # says why they are not interpolated.
  defp query_latency_columns,
    do: ["source", "op", "n", "total_ms", "queue_ms", "mean_ms", "max_ms", "p50_ms", "p95_ms", "p99_ms"]

  defp span_latency_columns,
    do: ["span", "n", "total_ms", "mean_ms", "max_ms", "p50_ms", "p95_ms", "p99_ms", "outcomes"]

  # #1657 shipped the `interrupted` counter and this header never learned
  # about it, so `bin/grappa db-latency` has been printing four values under
  # four names while the row carried five — a shipped signal that reached no
  # operator. The row printer below gains it in the same place.
  defp contention_columns,
    do: ["n", "queue_timeout", "busy_locked", "interrupted", "dropped"]

  @spec span_row_text(String.t(), Grappa.DbLatency.span_row()) :: String.t()
  defp span_row_text(label, row) do
    Enum.join(
      [
        label,
        Integer.to_string(row.n),
        fmt_ms(row.total_ms),
        fmt_ms(row.mean_ms),
        fmt_ms(row.max_ms),
        fmt_ms(row.p50_ms),
        fmt_ms(row.p95_ms),
        fmt_ms(row.p99_ms),
        fmt_outcomes(row.outcomes)
      ],
      "\t"
    )
  end

  @spec fmt_ms(float()) :: String.t()
  defp fmt_ms(ms) when is_float(ms), do: :erlang.float_to_binary(ms, decimals: 2)

  @spec fmt_outcomes(%{atom() => non_neg_integer()}) :: String.t()
  defp fmt_outcomes(outcomes) do
    outcomes
    |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)
    |> Enum.sort()
    |> Enum.join(",")
  end

  defp format_datetime(nil), do: ""
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  ## M-11 admin-event helpers --------------------------------------------

  @spec unpack_actor(actor()) :: {String.t() | nil, String.t() | nil}
  defp unpack_actor(nil), do: {nil, nil}
  defp unpack_actor({id, name}) when is_binary(id) and is_binary(name), do: {id, name}

  @spec emit_session_disconnected(:user | :visitor, String.t(), integer(), actor()) :: :ok
  defp emit_session_disconnected(subject_kind, subject_id, network_id, actor) do
    {actor_id, actor_name} = unpack_actor(actor)
    slug = lookup_network_slug(network_id)

    AdminEvents.record(
      AdminWire.session_disconnected(
        subject_kind,
        subject_id,
        network_id,
        slug,
        actor_id,
        actor_name
      )
    )
  end

  @spec emit_session_terminated(:user | :visitor, String.t(), integer(), actor()) :: :ok
  defp emit_session_terminated(subject_kind, subject_id, network_id, actor) do
    {actor_id, actor_name} = unpack_actor(actor)
    slug = lookup_network_slug(network_id)

    AdminEvents.record(
      AdminWire.session_terminated(
        subject_kind,
        subject_id,
        network_id,
        slug,
        actor_id,
        actor_name
      )
    )
  end

  @spec lookup_network_slug(integer()) :: String.t() | nil
  defp lookup_network_slug(network_id) do
    case Networks.get_network(network_id) do
      nil -> nil
      net -> net.slug
    end
  end
end
