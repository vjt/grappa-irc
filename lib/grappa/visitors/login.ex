defmodule Grappa.Visitors.Login do
  @moduledoc """
  Synchronous login orchestrator for visitor self-service —
  implements the W10/W11/W12/W13 privacy decision tree (cluster
  visitor-auth, S5 amendment).

  Flow:

    1. Validate nick shape (delegates to
       `Grappa.Auth.IdentifierClassifier`).
    2. Resolve the target visitor `Network` from the RUNTIME
       `networks.visitor_enabled` allowlist (#211 phase 3 — replaces
       the compile-time `:visitor_network` pin). An explicit `:network`
       slug in the input must be `visitor_enabled` (else
       `:network_not_visitor_enabled` / `:network_unconfigured`); no
       slug defaults to the SOLE enabled network (`:network_ambiguous`
       when more than one is enabled and no slug is given — cic sends a
       slug once the phase-6 picker ships).
    3. Look up an existing `Visitor` row by `(nick, network_slug)`.
    4. Branch on `(visitor existence × the Credential's password_encrypted)`.
       #211 phase 4a: the registered-vs-anon discriminator + the password
       gate read the visitor's `(visitor_id, network_id)` **Credential**
       secret (via the self-healing `Visitors.resolve_credential/2`), NOT
       the `visitors.password_encrypted` scalar — the credential is the
       read-of-record for auth just as it already is for session identity
       (phase 3). Phase 7 drops the visitor scalar; reading the Credential
       here makes that a pure column-drop, not an auth-logic change.

       * **Case 1 — no row.** Check per-(client, network) cap via
         `Grappa.Admission.check_capacity/1` (T31), verify CAPTCHA,
         provision a fresh anon visitor, spawn `Session.Server` with
         `notify_pid: self()` + `notify_ref: ref`, block on
         `{:session_ready, ref}`. On any spawn failure the
         just-created anon row is purged so a retry starts clean.
         On success, `NetworkCircuit.record_success/1` clears prior
         failure state; on spawn failure, `NetworkCircuit.record_failure/1`
         bumps the circuit. Mint an `Accounts.Session` and return
         `{:ok, %{visitor, token}}`.

       * **Case 2 — registered (Credential `password_encrypted` set).**
         Require password FIRST (constant-time compare via
         `Plug.Crypto.secure_compare/2` against the CREDENTIAL secret, to
         avoid timing oracles), then branch on whether a live
         `Session.Server` already serves this identity (`Session.whereis/2`):

           - **Live session → ATTACH (#117).** Mint a fresh
             `accounts_sessions` row and return — the new client rides
             the running session via the visitor's user-rooted PubSub
             topics (true bouncer: one session, N clients). NO preempt,
             NO respawn (so #116 autojoin is not re-run), NO token
             revocation (other attached clients stay alive), NO capacity
             gate (nothing is spawned). Same mechanic as share-token
             consume and the mode1 user-login path.

           - **No live session → preempt + respawn (unchanged).** Check
             capacity (the SPAWN gate), then revoke prior
             `accounts_sessions` rows (`Accounts.revoke_sessions_for_visitor/1`,
             they pointed at a now-dead session), `Visitors.purge_if_anon/1`
             per W11 (no-op for registered but mirror-symmetric),
             `Session.stop_session/2` (idempotent), `Session.Backoff.reset/2`
             (clear crash-backoff so an explicit re-login isn't penalised),
             respawn fresh Session.Server, `NetworkCircuit.record_success/1`
             on welcome, mint a fresh Accounts.Session.

         On the respawn path the built-in NickServ `IDENTIFY` is emitted by
         `Session.Server.run_perform_and_identify/1` at 001 for the
         `:nickserv_identify` plan (GH #189 moved it out of `AuthFSM`, ahead
         of the perform list) — the single IDENTIFY site. It leaves through
         the outbound choke point (`capture_outbound_ns_secret`), so
         `NSInterceptor` self-stages the +r MODE rendezvous — no explicit
         staging helper. Login does NOT send a second one post-readiness
         (#27): a duplicate IDENTIFY made NickServ reply with the
         "identified" NOTICE twice.

       * **Case 3 — anon (Credential `password_encrypted` nil).** Check
         capacity, then require a valid bearer token that resolves
         (via `Accounts.authenticate/1`) to THIS visitor's id. On
         match: rotate token (revoke old, mint new), keep the live
         Session.Server (no preemption — same client). On absent /
         wrong token: `:anon_collision`. The original holder must
         wait for natural expiration (W9) to free the nick.

  Synchronous probe budget split (U-2 UD7): the pre-U-2 single
  `:login_probe_timeout_ms` (3s) covered the entire flow and exhausted
  before Bahamut's rDNS lookup could complete in the wild. Post-U-2
  three configurable budgets — `:login_connect_timeout_ms` (3s default,
  TCP/TLS phase), `:login_welcome_timeout_ms` (30s default, NICK/USER
  → 001 phase), `:login_probe_timeout_ms` (35s default, outer guard) —
  produce typed errors `:connect_timeout` / `:welcome_timeout` /
  `:probe_timeout` so the cic banner + Retry-After hints differ per
  failure mode. Test paths shrink each via `:login_connect_timeout_ms`
  / `:login_welcome_timeout_ms` opts.
  """

  alias Grappa.{Accounts, Networks, Session, Visitors}
  alias Grappa.Admission.NetworkCircuit
  alias Grappa.Auth.IdentifierClassifier
  alias Grappa.Networks.{Credential, Credentials}
  alias Grappa.Session.Backoff
  alias Grappa.Visitors.{SessionPlan, Visitor}

  require Logger

  # #211 phase 3 — the compile-time `:visitor_network` pin is GONE.
  # Which networks accept visitors is now the runtime DB flag
  # `networks.visitor_enabled`, read at login time via
  # `Networks.list_visitor_enabled/0` /
  # `Networks.get_visitor_enabled_network_by_slug/1` (admin-togglable
  # without a restart). `Application.compile_env!(:grappa,
  # :visitor_network)` and the `visitor_network/0` helper are removed.

  # U-2 (UD7): split single `:login_probe_timeout_ms` budget into two
  # inner timeouts (connect / welcome) + one outer guard. Pre-U-2 a 3s
  # budget covered the ENTIRE login flow from TCP `connect` through TLS
  # handshake through NICK/USER through `RPL_WELCOME` (001) — the 3s
  # exhausted before 001 arrived under Bahamut rDNS-blocking (5-20s
  # observed). Inner budgets surface distinct typed errors:
  # `:connect_timeout` (TCP/TLS phase, 3s), `:welcome_timeout`
  # (NICK/USER → 001 phase, 30s). Outer `:probe_timeout` is an
  # assertion catchall — it should never fire when the inner budgets
  # are honored and the receives are wired correctly; if it does, the
  # budget arithmetic is wrong.
  @login_connect_timeout_ms Application.compile_env(
                              :grappa,
                              [:admission, :login_connect_timeout_ms],
                              3_000
                            )
  @login_welcome_timeout_ms Application.compile_env(
                              :grappa,
                              [:admission, :login_welcome_timeout_ms],
                              30_000
                            )
  @login_probe_timeout_ms Application.compile_env(
                            :grappa,
                            [:admission, :login_probe_timeout_ms],
                            35_000
                          )

  @type input :: %{
          required(:nick) => String.t(),
          required(:password) => String.t() | nil,
          required(:ident) => String.t() | nil,
          required(:realname) => String.t() | nil,
          required(:ip) => String.t() | nil,
          required(:user_agent) => String.t() | nil,
          required(:token) => String.t() | nil,
          required(:captcha_token) => String.t() | nil,
          required(:client_id) => Grappa.ClientId.t() | nil,
          # #211 phase 3 — optional target network slug. Present → must be
          # `visitor_enabled` (else `:network_not_visitor_enabled`).
          # Absent → default to the SOLE visitor-enabled network
          # (backward-compatible with the pre-phase-3 single-network cic);
          # zero enabled → `:network_unconfigured`; more than one enabled
          # with no slug → `:network_ambiguous` (cic gains the picker in
          # phase 6 before a 2nd network is expected).
          optional(:network) => String.t() | nil,
          # #363 — optional ephemeral-session flag. Absent (today's default)
          # → an ordinary 48h anon session. Present + true → a fresh anon row
          # is provisioned incognito (short linger TTL, Reaper-reconciled).
          # Applied only on FRESH provision (case 1); mirrors the `:network`
          # optional-key pattern (read via `Map.get`, no head-pattern change).
          optional(:incognito) => boolean()
        }

  @type result :: %{visitor: Visitor.t(), token: Ecto.UUID.t()}

  @type login_error ::
          :malformed_nick
          | :malformed_ident
          | :ip_cap_exceeded
          | :visitor_cap_exceeded
          | :user_cap_exceeded
          | {:network_circuit_open, non_neg_integer()}
          | :captcha_required
          | :captcha_failed
          | :captcha_provider_unavailable
          | :upstream_unreachable
          | :nick_in_use
          | :connect_timeout
          | :welcome_timeout
          | :probe_timeout
          | :no_server
          | :network_unconfigured
          | :network_not_visitor_enabled
          | :network_ambiguous
          | :password_required
          | :password_mismatch
          | :anon_collision
          # #523/#518 — a transient SQLITE_BUSY that outlasts the retry budget
          # during provision (`create_anon`) or the returning-visitor IP refresh
          # (`maybe_refresh_ip`) surfaces here so the controller renders a clean
          # 503, not a 500 raise.
          | :db_unavailable

  @doc """
  Run the synchronous login flow against the configured visitor
  network. `input` carries the request fields (`nick`, `password`,
  `ip`, `user_agent`, `token`, `captcha_token`, `client_id`). `opts`
  accepts `:login_connect_timeout_ms` + `:login_welcome_timeout_ms`
  for tests that need to shrink the probe budgets — production callers
  pass `[]`.

  Returns `{:ok, %{visitor, token}}` on success or
  `{:error, login_error()}` with the failure reason.
  """
  @spec login(input(), keyword()) :: {:ok, result()} | {:error, login_error()}
  def login(
        %{
          nick: _,
          password: _,
          ident: _,
          realname: _,
          ip: _,
          user_agent: _,
          token: _,
          captcha_token: _,
          client_id: _
        } = input,
        opts
      )
      when is_list(opts) do
    timeouts = %{
      connect_ms: Keyword.get(opts, :login_connect_timeout_ms, @login_connect_timeout_ms),
      welcome_ms: Keyword.get(opts, :login_welcome_timeout_ms, @login_welcome_timeout_ms),
      probe_ms: Keyword.get(opts, :login_probe_timeout_ms, @login_probe_timeout_ms)
    }

    with :ok <- validate_nick(input.nick),
         {:ok, network} <- resolve_visitor_network(Map.get(input, :network)) do
      input.nick
      |> lookup_visitor(network)
      |> dispatch(input, network, timeouts)
      |> maybe_autoconnect(network, input)
    end
  end

  # #211 phase 6 (ruling C) — after a SUCCESSFUL login on the anchor
  # network (identity proof + fast bearer return, exactly as before), fan
  # out the REMAINING `visitor_autoconnect` networks ASYNCHRONOUSLY so the
  # visitor lands multi-network with zero friction + no picker. Fire-and-
  # forget under `Grappa.TaskSupervisor` (`:temporary` restart — a failed
  # autoconnect must not restart-loop): the bearer is already returned;
  # each network renders in cic as its window-state settles. With exactly
  # ONE autoconnect network (today's reality) this is a no-op (the anchor
  # IS that network, excluded by `autoconnect/3`), so login is byte-
  # identical to before. Login errors pass through untouched (no spawn).
  @spec maybe_autoconnect({:ok, result()} | {:error, login_error()}, Networks.Network.t(), input()) ::
          {:ok, result()} | {:error, login_error()}
  defp maybe_autoconnect({:ok, %{visitor: %Visitor{} = visitor}} = ok, anchor, input) do
    {:ok, _} =
      Task.Supervisor.start_child(Grappa.TaskSupervisor, fn ->
        Visitors.autoconnect(visitor, anchor.id, input.ip)
      end)

    ok
  end

  defp maybe_autoconnect({:error, _} = err, _, _), do: err

  # #645 — capture the subject's client network prefix HERE, before any
  # session is spawned, not only on the WebSocket connect.
  #
  # Mode 2 (`static_mapping_with_reservations`) derives a session's outbound
  # source from the subject's last-known client `/64`
  # (`Vhosts.last_client_prefix64/1`); with none recorded,
  # `Vhosts.effective_source/3` returns `{:hold, :no_client_source}` and
  # `Session.Server.init_or_hold/1` refuses the session rather than egress
  # from a shared pool. The only capture point used to be
  # `GrappaWeb.UserSocket.connect/3` (#543 Part C) — which runs AFTER this
  # login has already spawned the anchor session. A visitor logging in for
  # the first time therefore reached `Session.Server` with nothing recorded,
  # got held, and had its row expired: "no new user can connect" for every
  # deployment running mode 2. The login request carries the very same
  # trusted client IP (`RemoteIpFromProxy` → `RemoteIP.format/1` →
  # `input.ip`), so record it at the point the subject first exists.
  #
  # Best-effort by construction, exactly like the socket path: a login must
  # never fail because the sample could not be taken.
  # `Vhosts.record_client_source/2` already returns `:ok` on a persist
  # failure (logged), and an `input.ip` that is absent or not a parseable
  # literal simply skips — the caller cannot tell the difference.
  @spec record_login_client_source(Visitor.t(), String.t() | nil) :: :ok
  defp record_login_client_source(%Visitor{id: id}, ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, tuple} -> Grappa.Vhosts.record_client_source({:visitor, id}, tuple)
      {:error, _} -> :ok
    end
  end

  defp record_login_client_source(_, _), do: :ok

  defp validate_nick(nick) do
    case IdentifierClassifier.classify(nick) do
      {:nick, _} -> :ok
      _ -> {:error, :malformed_nick}
    end
  end

  # #211 phase 3 — resolve the target visitor network from the runtime
  # `networks.visitor_enabled` allowlist (replacing the compile-time
  # `:visitor_network` pin).
  #
  #   * an explicit slug → must be `visitor_enabled` (the attach gate):
  #     unknown → `:network_unconfigured`, exists-but-disabled →
  #     `:network_not_visitor_enabled`.
  #   * no slug (today's cic) → default to the SOLE enabled network.
  #     Zero enabled → `:network_unconfigured` (the operator has not
  #     opted any network in / the `azzurra` continuity seed did not
  #     run). More than one enabled → `:network_ambiguous` (cic sends a
  #     slug once the phase-6 picker ships; until then a single enabled
  #     network is the expected prod shape).
  @spec resolve_visitor_network(String.t() | nil) ::
          {:ok, Networks.Network.t()}
          | {:error, :network_unconfigured | :network_not_visitor_enabled | :network_ambiguous}
  defp resolve_visitor_network(slug) when is_binary(slug) and slug != "" do
    case Networks.get_visitor_enabled_network_by_slug(slug) do
      {:ok, %Networks.Network{} = network} -> {:ok, network}
      {:error, :not_found} -> {:error, :network_unconfigured}
      {:error, :not_visitor_enabled} -> {:error, :network_not_visitor_enabled}
    end
  end

  # #211 phase 6 (ruling C) — no explicit slug (today's cic — NO picker):
  # pick the ANCHOR from the `visitor_autoconnect` set (the network login
  # synchronously identity-proves on; the REST spawn async post-login via
  # `Visitors.autoconnect/2`). First by slug for a deterministic anchor.
  # Falls back to the pre-phase-6 sole-`visitor_enabled` rule when NO
  # network is flagged autoconnect (a deployment that hasn't opted any in
  # — the continuity seed flags the existing single network, so post-seed
  # prod always has ≥1). With exactly one autoconnect network (today's
  # reality) the anchor IS that network — byte-identical to before.
  defp resolve_visitor_network(_) do
    case Enum.filter(Networks.list_visitor_autoconnect(), & &1.visitor_enabled) do
      [anchor | _] ->
        {:ok, anchor}

      [] ->
        case Networks.list_visitor_enabled() do
          [%Networks.Network{} = only] -> {:ok, only}
          [] -> {:error, :network_unconfigured}
          [_ | _] -> {:error, :network_ambiguous}
        end
    end
  end

  # The network circuit fails fast on ONE thing: an upstream we would have to
  # dial that is known to be bad (`NetworkCircuit` moduledoc, "Why"). Its
  # window is keyed on `network_id` alone, so every failure it counts is
  # spent from a budget shared by every visitor of that network — which makes
  # "what counts as a failure" a correctness question, not a tuning one.
  #
  # An error that only reports the REQUEST's own payload as invalid carries no
  # information about the upstream: nothing was dialled, so the circuit must
  # not move. `:malformed_ident` is the single such error reachable from
  # `continue_case_1/4` — the client's ident string failing the credential
  # changeset in `apply_login_identity/3`, a 400 on the input. Everything else
  # that lands in the caller's error branch comes from `spawn_and_await/4`
  # (`:upstream_unreachable`, the connect / welcome timeouts, a `:DOWN`) or
  # from `issue_token/2`, and those DO describe upstream or host health.
  #
  # The domain is spelled out rather than left as `term()` so the closed set
  # is visible AND enforced: an error reason added to `continue_case_1/4`
  # later fails Dialyzer here, which forces whoever adds it to classify it
  # into one of the two clauses instead of inheriting the catch-all by
  # default. A new client-input rejection belongs in the first clause;
  # anything describing the world outside the request belongs in the second.
  @spec maybe_record_circuit_failure(
          :connect_timeout
          | :malformed_ident
          | :network_unconfigured
          | :nick_in_use
          | :no_server
          | :upstream_unreachable
          | :welcome_timeout,
          pos_integer()
        ) :: :ok
  defp maybe_record_circuit_failure(:malformed_ident, _), do: :ok

  defp maybe_record_circuit_failure(_, network_id),
    do: NetworkCircuit.record_failure(network_id)

  # #211 phase 4c — credential-first identity resolution. Delegates to the
  # context's `(fold(nick), network_id)` **Credential** lookup (GH #121) so
  # a different-case reconnect resolves to the SAME visitor.id — which is
  # what the #117 attach-to-existing-session path keys on, reattaching
  # instead of provisioning a duplicate. This is the phase-7-ready
  # replacement for the `(nick, network_slug)` visitor-row lookup (the
  # visitor scalar `network_slug` is dropped at phase 7); identity now lives
  # on the Credential, so a multi-network visitor resolves to one identity
  # from any of its networks.
  defp lookup_visitor(nick, %Networks.Network{id: network_id}) do
    Visitors.resolve_identity_by_nick(nick, network_id)
  end

  # Case 1 — provision new anon
  defp dispatch(nil, input, network, timeouts) do
    capacity_input = %{
      network_id: network.id,
      # #171: source IP is the per-actor cap key — anon logins have no
      # stable client identity, so the flood handle is the IP. Same value
      # login writes to accounts_sessions.ip below.
      source_ip: input.ip,
      flow: :login_fresh,
      # No prior subject — fresh anon provision (UX-5 bucket BC).
      requesting_subject: nil
    }

    with :ok <- Grappa.Admission.check_capacity(capacity_input),
         :ok <- Grappa.Admission.verify_captcha(input.captcha_token, input.ip),
         {:ok, visitor} <-
           Visitors.find_or_provision_anon(
             input.nick,
             network.slug,
             input.ip,
             Map.get(input, :incognito, false)
           ) do
      :ok = record_login_client_source(visitor, input.ip)

      case continue_case_1(visitor, network, input, timeouts) do
        {:ok, _} = ok ->
          :ok = NetworkCircuit.record_success(network.id)
          ok

        # #523/#518 — a transient SQLITE_BUSY on the token mint (`issue_token`)
        # after the visitor + session are already LIVE. Do NOT purge: the row
        # backs a running session (purging would destroy it), and the purge is
        # itself a DB delete that would re-saturate and mask the clean 503. The
        # client retries into case 2/3 for the now-existing row and gets a token.
        {:error, :db_unavailable} = err ->
          :ok = NetworkCircuit.record_failure(network.id)
          err

        # Issue 2775 — our own database was busy BEFORE the spawn: no session
        # to keep and nothing dialled, so the row goes and the circuit, which
        # every visitor of the network shares, does not move.
        {:error, :ident_not_written} ->
          :ok = Visitors.purge_if_anon(visitor.id)
          {:error, :db_unavailable}

        {:error, reason} = err ->
          :ok = maybe_record_circuit_failure(reason, network.id)
          # Purge the just-provisioned anon row so a retry starts
          # clean. purge_if_anon/1 short-circuits on registered rows
          # (which can't be reached in case 1 anyway) — the call is
          # safe even on the can't-happen case-2/3-mid-race edge.
          # This also covers a `:malformed_ident` from apply_login_identity
          # (now inside continue_case_1): a bad login-Advanced ident must
          # not leave the fresh anon row squatting the nick.
          :ok = Visitors.purge_if_anon(visitor.id)
          err
      end
    end
  end

  # Case 2/3 — existing visitor row. #211 phase 4a: the registered-vs-anon
  # discriminator AND the password gate read the visitor's
  # `(visitor_id, network_id)` **Credential** secret — the phase-3
  # read-of-record for session identity, now also the read-of-record for
  # AUTH — NOT a `visitors.password_encrypted` scalar (#211 phase 7 DROPPED
  # that scalar; the Credential is the sole store). `Visitors.resolve_credential/2`
  # is the self-healing reader (mirrors `Visitors.SessionPlan`): a drifted
  # credential is rebuilt from the visitor row before the compare, so the
  # compared bytes are the visitor's current secret. The per-network
  # Credential is the single source of truth — there is no scalar left to
  # keep in sync (the phase-3 dual-write is retired with the column).
  defp dispatch(%Visitor{} = visitor, input, network, timeouts) do
    :ok = record_login_client_source(visitor, input.ip)

    case Visitors.resolve_credential(visitor, network.id) do
      {:ok, %Credential{password_encrypted: pwd}} when is_binary(pwd) ->
        dispatch_registered(visitor, pwd, input, network, timeouts)

      {:ok, %Credential{password_encrypted: nil}} ->
        dispatch_anon(visitor, input, network)

      {:error, :not_found} ->
        # The credential can't be built from the visitor row (its changeset
        # rejected the derived attrs — should not happen for a well-formed
        # row). Same "subject no longer viable" surface the login
        # probe-connect path uses for a vanished row / failed resolve.
        {:error, :upstream_unreachable}
    end
  end

  # Case 2 — registered, password gate. `pwd` is the CREDENTIAL secret
  # (resolved by dispatch/4 above), not the visitor scalar.
  defp dispatch_registered(%Visitor{} = visitor, pwd, input, network, timeouts)
       when is_binary(pwd) do
    # Password is the auth gate — prove identity BEFORE deciding attach vs
    # respawn (and before any capacity/spawn work, so a wrong-password attempt
    # leaks no cap/circuit state).
    with :ok <- check_password(input.password, pwd) do
      # #117 — a registered visitor IS a stable identity (`visitor.id` is per
      # `(nick, network_slug)`), so the same NickServ account re-resolves to the
      # one session key. If that session is already live, ATTACH the new login
      # to it (true bouncer: one session, N clients) instead of preempt+respawn.
      # `Session.whereis/2` is the derived live-pid truth — no parallel state.
      case Session.whereis({:visitor, visitor.id}, network.id) do
        pid when is_pid(pid) ->
          attach_to_existing(visitor, input, pid)

        nil ->
          # No live session for the identity → fall through to the fresh
          # new-session path (unchanged). Extracted to keep this clause at a
          # sane nesting depth.
          respawn_path(visitor, network, input, timeouts)
      end
    end
  end

  # Case 3 — anon (credential carries no secret), token gate.
  defp dispatch_anon(%Visitor{id: visitor_id} = visitor, input, network) do
    capacity_input = %{
      network_id: network.id,
      source_ip: input.ip,
      flow: :login_existing,
      requesting_subject: {:visitor, visitor_id}
    }

    with :ok <- Grappa.Admission.check_capacity(capacity_input),
         :ok <- check_anon_token(input.token, visitor.id) do
      rotate_token(visitor, input)
    end
  end

  # #152 — apply the login-Advanced ident/realname onto the freshly
  # provisioned visitor's `(visitor_id, network_id)` Credential BEFORE the
  # spawn, so the plan resolver reads them and the FIRST USER line at
  # registration carries the identity (no reconnect needed at initial
  # login). #211 phase 7 — identity is per-network on the credential now
  # (the `visitors.ident`/`realname` scalars are gone), so this writes the
  # credential via `Credentials.update_credential_identity/2` (tilde-strip
  # + shape guard). A bad ident surfaces as `:malformed_ident` so the login
  # 400s (the caller purges the fresh row on this error, same as a spawn
  # failure). No-op when neither field is set (guest / plain login).
  @spec apply_login_identity(Visitor.t(), Networks.Network.t(), input()) ::
          :ok | {:error, :malformed_ident | :upstream_unreachable | :ident_not_written}
  defp apply_login_identity(visitor, network, input) do
    identity = login_identity_attrs(input)

    if identity == %{} do
      :ok
    else
      with {:ok, cred} <- Visitors.resolve_credential(visitor, network.id),
           {:ok, _} <- Credentials.update_credential_identity(cred, identity) do
        :ok
      else
        # A bad ident value → the login 400s (the caller purges the fresh
        # row on this error, same as a spawn failure).
        {:error, %Ecto.Changeset{}} ->
          {:error, :malformed_ident}

        # A concurrent unbind of the just-provisioned credential (or a
        # missing one) is NOT a bad ident — map it to the same surface the
        # spawn `:ignore` path uses so the user isn't told to fix a
        # well-formed ident.
        {:error, :not_found} ->
          {:error, :upstream_unreachable}

        # Its own reason, because `dispatch/4` reads `:db_unavailable` as "the
        # session is live" and here nothing was dialled (issue 2775).
        {:error, :db_unavailable} ->
          {:error, :ident_not_written}
      end
    end
  end

  # Build the identity attrs map from the login input, omitting keys the
  # user left blank so a plain/guest login is a no-op (and never clobbers
  # the visitor defaults).
  @spec login_identity_attrs(input()) :: map()
  defp login_identity_attrs(input) do
    %{}
    |> put_if_present(:ident, input.ident)
    |> put_if_present(:realname, input.realname)
  end

  defp put_if_present(map, _, nil), do: map
  defp put_if_present(map, _, ""), do: map
  defp put_if_present(map, key, value) when is_binary(value), do: Map.put(map, key, value)

  # Case 2 fresh-spawn path (no live session for the identity). Capacity gates
  # the SPAWN here; the attach path is deliberately ungated — it spawns nothing,
  # so the network-total / circuit caps (which gate dialing a new upstream) must
  # not block a returning identity whose session already exists. UX-5 bucket BC:
  # `requesting_subject` excludes the visitor's own pre-existing accounts_session
  # from the cap on respawn from the same device.
  defp respawn_path(%Visitor{id: visitor_id} = visitor, network, input, timeouts) do
    capacity_input = %{
      network_id: network.id,
      source_ip: input.ip,
      flow: :login_existing,
      requesting_subject: {:visitor, visitor_id}
    }

    with :ok <- Grappa.Admission.check_capacity(capacity_input) do
      preempt_and_respawn(visitor, network, input, timeouts)
    end
  end

  # #117 attach: an existing live `Session.Server` already serves this identity.
  # Mint a fresh `accounts_sessions` row for the new client and return — the
  # client subscribes to the visitor's user-rooted PubSub topics and rides the
  # running session (same mechanic as share-token consume and the mode1 user
  # login). NO preempt, NO respawn (so #116 autojoin is not re-run), NO token
  # revocation (other attached clients stay alive), NO capacity gate (no spawn).
  defp attach_to_existing(%Visitor{} = visitor, input, pid) do
    Logger.info("login: attached to existing live session (visitor=#{visitor.id} pid=#{inspect(pid)})")

    issue_token(visitor, input)
  end

  defp continue_case_1(visitor, network, input, timeouts) do
    # apply_login_identity runs INSIDE this fn (not the dispatch/4 `with`
    # head) so a `:malformed_ident` flows through dispatch/4's error branch
    # that purges the just-provisioned anon row — otherwise a bad
    # login-Advanced ident leaves the row squatting the nick until the TTL
    # reaper. Persist BEFORE spawn so the first USER carries the identity.
    with :ok <- apply_login_identity(visitor, network, input),
         {:ok, _} <- spawn_and_await(visitor, network, input.password, timeouts) do
      issue_token(visitor, input)
    end
  end

  defp check_password(nil, _), do: {:error, :password_required}

  defp check_password(provided, encrypted)
       when is_binary(provided) and is_binary(encrypted) do
    if Plug.Crypto.secure_compare(provided, encrypted) do
      :ok
    else
      {:error, :password_mismatch}
    end
  end

  defp check_anon_token(nil, _), do: {:error, :anon_collision}

  defp check_anon_token(token, visitor_id) when is_binary(token) do
    case Accounts.authenticate(token) do
      {:ok, %{visitor_id: ^visitor_id}} -> :ok
      _ -> {:error, :anon_collision}
    end
  end

  defp preempt_and_respawn(visitor, network, input, timeouts) do
    # #523/#518 — a busy on the session revoke degrades to :db_unavailable → a
    # clean 503 at the re-login door (was a `:ok =` MatchError crash). The
    # purge / stop_session / backoff-reset that follow keep their `:ok =`
    # contract (best-effort cleanup / non-DB), so only the revoke gates the
    # flow on DB saturation.
    with :ok <- Accounts.revoke_sessions_for_visitor(visitor.id) do
      :ok = Visitors.purge_if_anon(visitor.id)
      :ok = Session.stop_session({:visitor, visitor.id}, network.id, "session replaced")
      :ok = Backoff.reset({:visitor, visitor.id}, network.id)

      # Registered visitors keep their row-resolved `:nickserv_identify`
      # plan (password from the EncryptedBinary roundtrip) — pass `nil` for
      # the login-form password so `SessionPlan.with_login_identify/2`
      # no-ops and the resolved plan stays intact.
      #
      # #211 phase 6 — then reconcile the anchor credential to :connected. A
      # registered visitor who PARKED this network then re-logs in lands a
      # live session via the raw spawn (which doesn't touch
      # connection_state); leaving the DB row :parked would desync the
      # /networks view AND let the next reboot's Bootstrap parked-skip
      # silently drop the session. Logging in via the anchor IS "bring me
      # back on". Idempotent on an already-:connected row; a row that cannot
      # be written is the same 503 as the revoke above (issue 2775).
      with {:ok, _} <- spawn_and_await(visitor, network, nil, timeouts),
           :ok = NetworkCircuit.record_success(network.id),
           :ok <- Visitors.mark_anchor_connected(visitor, network.id) do
        issue_token(visitor, input)
      end
    end
  end

  defp rotate_token(visitor, input) do
    # #523/#518 — a busy on the revoke degrades to :db_unavailable → 503 at the
    # /auth/login door, instead of a `:ok =` MatchError crash.
    with :ok <- Accounts.revoke_sessions_for_visitor(visitor.id) do
      issue_token(visitor, input)
    end
  end

  defp spawn_and_await(visitor, network, login_password, timeouts) do
    case SessionPlan.resolve(visitor, network) do
      {:ok, plan} ->
        # Fresh-visitor first-login IDENTIFY policy (case 1 only — case 2
        # passes `login_password: nil`, case 3 doesn't respawn). A fresh
        # visitor resolves to an anon plan (`auth_method: :none`), so a
        # first-time NickServ registration would otherwise hang on the
        # fragile manual-identify → +r rendezvous and lose the race when
        # services enforce-rename a protected nick to `Guest…` before the
        # user identifies. When the login form carries a password we force
        # the plan to identify at 001 (ahead of the enforce timer) via
        # `SessionPlan.with_login_identify/2`, which owns the
        # refresh-shape mechanics that keep the override alive across
        # `Session.Server.init/1`'s DB-wins re-resolve. `+r` then commits
        # the password to the DB (`commit_password/2`) and later
        # re-resolves carry `:nickserv_identify` naturally.
        #
        # A WRONG password never commits (no `+r`): the row stays anon and
        # the wrong IDENTIFY is re-sent on every crash-`:transient`
        # restart — the fresh path has no stored password to compare
        # against, unlike case 2's `secure_compare` — until the user
        # re-logs-in with the correct password, which re-enters this same
        # path because the row is still anon.
        plan = SessionPlan.with_login_identify(plan, login_password)
        ref = make_ref()
        plan_with_notify = Map.merge(plan, %{notify_pid: self(), notify_ref: ref})

        case Session.start_session({:visitor, visitor.id}, network.id, plan_with_notify) do
          {:ok, pid} ->
            wait_for_ready(visitor.id, network.id, pid, ref, timeouts)

          {:error, {:already_started, pid}} ->
            {:ok, pid}

          :ignore ->
            # `Session.Server.init/1` short-circuited because the
            # visitor row is gone (operator-driven `Visitors.delete/1`
            # raced this login). Surface as upstream-unreachable; the
            # caller is the synchronous login probe-connect path and
            # has no use for further differentiation.
            {:error, :upstream_unreachable}

          {:error, _} ->
            {:error, :upstream_unreachable}
        end

      {:error, reason} when reason in [:no_server, :network_unconfigured] ->
        {:error, reason}
    end
  end

  # U-2 (UD7): two-phase nested receive. Phase 1 awaits the
  # `{:session_phase, ref, :connected}` signal that `Session.Server`
  # re-fires when `IRC.Client` reports TCP/TLS handshake success
  # (`:irc_connected`). Phase 2 awaits `{:session_ready, ref}` at 001
  # RPL_WELCOME. Each phase carries an independent timeout budget +
  # surfaces a distinct typed error. `:DOWN` short-circuits both
  # phases as `:upstream_unreachable` (the spawned Session.Server
  # crashed before it could complete the phase); #1130 adds a third
  # phase-1 arm for the connect failure the Client reports BEFORE it
  # dies, because its death is throttled well past this budget. On any timeout we
  # tear the session down explicitly so the `:transient` restart loop
  # stops (cluster-cascading bad otherwise — pre-fix would have
  # rapidly restarted against the same broken upstream).
  defp wait_for_ready(visitor_id, network_id, pid, ref, timeouts) do
    monitor_ref = Process.monitor(pid)

    case wait_for_connected(pid, ref, monitor_ref, timeouts.connect_ms) do
      :ok ->
        wait_for_welcomed(visitor_id, network_id, pid, ref, monitor_ref, timeouts.welcome_ms)

      {:error, reason} ->
        tear_down(visitor_id, network_id, monitor_ref, reason)
    end
  end

  defp wait_for_connected(pid, ref, monitor_ref, timeout) do
    receive do
      {:session_phase, ^ref, :connected} ->
        :ok

      # #1130 — the connect FAILED and the Client said so at the moment it
      # happened. The `:DOWN` carrying the same reason is still coming, but
      # only after the Client's restart throttle: 30s in production against
      # this 3s budget, so waiting for the corpse meant `after` always won
      # and a refused upstream was reported as `:connect_timeout` — a 504
      # inviting the fast retry that cannot help, for what the session
      # process had already named as `{:connect_failed, :econnrefused}`.
      # Classified through the shape that late `:DOWN` will carry, so the
      # prompt path and the corpse path cannot drift apart.
      {:session_phase, ^ref, {:connect_failed, reason}} ->
        {:error, {:down, classify_down({:client_exit, {:connect_failed, reason}})}}

      {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
        {:error, {:down, classify_down(reason)}}
    after
      timeout ->
        {:error, :connect_timeout}
    end
  end

  defp wait_for_welcomed(visitor_id, network_id, pid, ref, monitor_ref, timeout) do
    receive do
      {:session_ready, ^ref} ->
        Process.demonitor(monitor_ref, [:flush])
        {:ok, pid}

      {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
        Session.stop_session({:visitor, visitor_id}, network_id)
        {:error, classify_down(reason)}
    after
      timeout ->
        tear_down(visitor_id, network_id, monitor_ref, :welcome_timeout)
    end
  end

  # #40: a fresh-login / anon visitor who picks a nick already taken on the
  # upstream gets a 433 ERR_NICKNAMEINUSE during registration. AuthFSM walks
  # its bounded fallback ladder (#676) and, once every candidate is refused,
  # stops the Client with `{:nick_rejected, 433, _}`; Session.Server wraps the
  # linked-exit as `{:client_exit, _}` before propagating, which is the
  # monitored DOWN reason seen here. Surface it as `:nick_in_use` so the user
  # gets the actionable "pick another nick" copy instead of the generic
  # `:upstream_unreachable` / `:welcome_timeout`. Issue 2673: a ladder spent
  # on 437 ERR_UNAVAILRESOURCE (IRCnet nick delay, a solanum nick-delay hold)
  # is the same dead end — the server answered every NICK, so
  # `:upstream_unreachable` would be false, and another nick is still the way
  # out. 432 ERR_ERRONEUSNICKNAME is deliberately NOT mapped —
  # `validate_nick/1` already gates nick shape, so a 432 means
  # upstream-specific rules differ and the generic surface is honest about
  # "we couldn't tell you what's wrong with it."
  defp classify_down({:client_exit, {:nick_rejected, code, _}}) when code in [433, 437], do: :nick_in_use
  defp classify_down(_), do: :upstream_unreachable

  defp tear_down(visitor_id, network_id, monitor_ref, reason) do
    Process.demonitor(monitor_ref, [:flush])
    Session.stop_session({:visitor, visitor_id}, network_id)

    case reason do
      {:down, inner} when is_atom(inner) -> {:error, inner}
      atom when is_atom(atom) -> {:error, atom}
    end
  end

  defp issue_token(visitor, input) do
    # #523/#518 — a transient SQLITE_BUSY on the token mint surfaces as
    # `{:error, :db_unavailable}` (mapped to a 503 at the auth controller via
    # `login_error()`), instead of a MatchError→500. A changeset error (the
    # visitor row vanished mid-login — just validated, so a genuine race) keeps
    # its pre-existing let-it-crash contract.
    case Accounts.create_session(
           {:visitor, visitor.id},
           input.ip,
           input.user_agent,
           client_id: input.client_id
         ) do
      {:ok, session} -> {:ok, %{visitor: visitor, token: session.id}}
      {:error, :db_unavailable} = err -> err
    end
  end
end
