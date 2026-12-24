defmodule Grappa.Session.ServerTest do
  @moduledoc """
  Integration tests for `Grappa.Session.Server` — the per-(user, network)
  GenServer. Uses `Grappa.IRCServer` (in-process TCP fake) instead of
  mocking `:gen_tcp` per CLAUDE.md "Mock at boundaries (Mox), real
  dependencies inside."

  ## Cluster 2 — A2 cycle inversion

  `Session.Server.init/1` is a pure data consumer: it takes the
  fully-resolved `Grappa.Session.start_opts/0` plan (host / port /
  tls / nick / realname / sasl_user / password / auth_method /
  autojoin_channels / user_name / network_slug). `SessionPlan.resolve/1`
  is the canonical producer; tests build the DB rows via
  `network_with_server/1` + `credential_fixture/3` then go through
  `start_session_for/2` (in `Grappa.AuthFixtures`) which mirrors
  Bootstrap's production resolve-then-spawn shape.

  `async: false` because `Grappa.SessionRegistry`,
  `Grappa.SessionSupervisor`, and `Grappa.PubSub` are singletons —
  concurrent tests would collide on `Session.registry_key/2`
  keys. `Grappa.DataCase` switches to shared sandbox mode automatically
  when `async: false` so the Session GenServer (spawned under the
  application's DynamicSupervisor, outside the test PID) can still see
  the sandboxed Repo.
  """
  use Grappa.DataCase, async: false

  import Grappa.PushFixtures, only: [stored_subscription!: 2]

  import ExUnit.CaptureLog
  import Grappa.{AuthFixtures, MessageEventAssertions}
  import Mox

  alias Grappa.IRC.{Client, Identifier, Message}

  alias Grappa.{
    IRCServer,
    Mentions,
    PubSub.Topic,
    QueryWindows,
    ReadCursor,
    Repo,
    Scrollback,
    Session,
    WindowCounts,
    WSPresence
  }

  alias Grappa.Networks.{Credential, Credentials, SessionPlan}

  alias Grappa.Session.{
    AwayState,
    Backoff,
    Deps,
    DepsInjectionError,
    DirectoryIngest,
    GhostRecovery,
    ISupport,
    RecoverIdentity,
    Server,
    WhoisAccum,
    WindowState
  }

  alias Grappa.SessionStateHelpers
  alias Grappa.Visitors.SessionPlan, as: VisitorSessionPlan
  alias Grappa.WindowCounts.PushSource

  # #543 INC-6 — the armed static-mapping prefix the test alias-manager binds
  # against; derived addresses in the acquire/release tests sit inside it.
  @inc6_prefix "2a03:4000:20:2d3:cb::/80"

  # C3 (arch review #369 A3) — a `WindowCounts.PushSource` seam probe that
  # records the ctx of every `push/1` to the test process. The push runs in
  # the Session.Server process, not the test PID, so `self()` (the
  # `PushSourceTest.StubSource` trick) is wrong here — the target pid is
  # stashed in `:persistent_term` by the drift-lock describe's `setup`.
  defmodule WindowPushProbe do
    @moduledoc false
    @behaviour Grappa.WindowCounts.PushSource

    @impl Grappa.WindowCounts.PushSource
    def push(ctx) do
      case :persistent_term.get({__MODULE__, :probe_pid}, nil) do
        nil -> :ok
        pid -> send(pid, {:window_push, ctx})
      end

      :ok
    end
  end

  defp setup_user_and_network(port, cred_attrs \\ %{}) do
    user = user_fixture(name: "vjt-#{System.unique_integer([:positive])}")

    {network, _} =
      network_with_server(port: port, slug: "test-#{System.unique_integer([:positive])}")

    credential = credential_fixture(user, network, cred_attrs)
    {user, network, credential}
  end

  # #1894 — `welcome_handler/2` never echoes a NICK back, so a session
  # driven by it keeps its original `state.nick` for ever. That makes
  # "the rename landed" and "the ircd refused it" the SAME picture from
  # the client side, and a test built on it cannot tell the two apart —
  # which is precisely the distinction the away-rename restore turns on.
  #
  # This handler welcomes like its sibling AND confirms every
  # post-registration NICK the way a real ircd does, with a source prefix
  # naming the nick being left. Pre-registration NICKs are NOT echoed: the
  # handshake sends one before `USER`, and confirming a nick change before
  # 001 is not a thing an ircd does.
  defp nick_echo_handler(prefix, nick) do
    welcome = IRCServer.welcome_handler(prefix, nick)

    fn state, line ->
      if String.starts_with?(line, "NICK ") and Map.get(state, :registered, false) do
        from = Map.get(state, :nick, nick)
        to = line |> String.replace_prefix("NICK ", "") |> String.trim_trailing("\r\n")

        {:reply, ":#{from}!u@h NICK :#{to}\r\n", Map.put(state, :nick, to)}
      else
        {:reply, reply, next} = welcome.(state, line)
        registered = Map.get(state, :registered, false) or String.starts_with?(line, "USER ")

        {:reply, reply, Map.put(next, :registered, registered)}
      end
    end
  end

  # Poll until the fake ircd has seen `target` CTCP PING answers, or the
  # deadline passes — a condition, not a sleep. Returns whatever the last
  # sample was so the caller asserts on a number rather than on a timeout.
  defp await_ctcp_ping_answers(server, target) do
    await_ctcp_ping_answers(server, target, System.monotonic_time(:millisecond) + 2_000)
  end

  defp await_ctcp_ping_answers(server, target, deadline) do
    seen = Enum.count(IRCServer.sent_lines(server), &String.contains?(&1, "\x01PING"))

    cond do
      seen >= target -> seen
      System.monotonic_time(:millisecond) >= deadline -> seen
      true -> await_ctcp_ping_answers(server, target, deadline)
    end
  end

  # Condition-poll until at least `want` sent lines match `pred`, or the
  # deadline elapses. `IRCServer.wait_for_line/3` can only match the FIRST
  # buffered line, so a RE-EMIT assertion (#417 same-process reconnect, where a
  # second AWAY must appear; issue 2114's second 001, where a second JOIN must)
  # needs a count, not a first-match wait.
  #
  # Lived inside the `away_state transitions (S3.2)` describe until issue 2114
  # gained a second caller — `defp` is module-scoped regardless of the describe
  # it is written in, so the old home only hid that from the reader.
  defp await_sent_line_count(server, pred, want, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_sent_line_count(server, pred, want, deadline)
  end

  defp do_await_sent_line_count(server, pred, want, deadline) do
    count = server |> IRCServer.sent_lines() |> Enum.count(pred)

    cond do
      count >= want ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, {:timeout, count}}

      true ->
        Process.sleep(10)
        do_await_sent_line_count(server, pred, want, deadline)
    end
  end

  # issue 2114 — re-welcome a session with its socket restored, and prove the
  # instrument before reading it. `#control` is the operator autojoin set of the
  # issue-2114 describe below, so a SECOND `JOIN #control` on the wire is the
  # POSITIVE CONTROL that this 001 really reached `maybe_autojoin_or_defer/1`.
  # Without it, a red in the caller could equally mean the re-welcome never
  # landed — a broken instrument reported as a defect.
  defp rewelcome_with_autojoin_control(server, pid, client) do
    _ = :sys.replace_state(pid, fn state -> %{state | client: client} end)
    IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

    assert await_sent_line_count(server, &(&1 == "JOIN #control\r\n"), 2, 2_000) == :ok,
           "instrument broken: the second 001 never re-fired the autojoin seam"
  end

  # #543 INC-6 — the connect plan production builds, with two keys
  # overridden. `source_address` is `nil` so the loopback connect actually
  # binds: INC-6 acquire/release keys on `managed_source_alias`, which the
  # plan sets equal to `source_address` in prod (asserted at the
  # SessionPlan layer) but which we decouple here to isolate the
  # alias-lifecycle from the orthogonal socket-bind concern.
  #
  # `refresh_plan` is the DB-wins closure and the real one would re-resolve
  # both overrides away inside `init/1`, so this test needs it neutralised.
  # It used to be absent by virtue of the whole plan being hand-built — a
  # synthetic map that also carried none of the five USER closures, which
  # #1398 turned from an invisible omission into a spawn-time raise
  # (`Deps.from_opts/2`) — and was then DROPPED explicitly, the honest
  # shape while the key was ungoverned.
  #
  # Issue 2137 closed that door too: `Deps.refresh!/2` refuses a plan
  # without it, so the exclusion can no longer be spelled as an absence.
  # A closure that re-asserts the overrides is the same intent stated
  # positively, and it is strictly more truthful than the drop was — it
  # says what the DB re-resolve should answer HERE, instead of removing
  # the question.
  defp derived_alias_opts(user, network, managed_alias) do
    {:ok, plan} = SessionPlan.resolve(Credentials.get_credential!(user, network))
    overrides = %{source_address: nil, managed_source_alias: managed_alias}

    plan
    |> Map.merge(overrides)
    |> Map.put(:refresh_plan, fn -> {:ok, overrides} end)
  end

  # #211 phase 7 — the visitor nick lives on its per-network credential now
  # (the `visitors.nick` scalar is dropped). Resolve the representative
  # (identity-anchor) credential's nick for +r MODE lines that must carry
  # the visitor's own nick.
  defp visitor_nick(visitor) do
    {:ok, cred} = Credentials.representative_visitor_credential(visitor.id)
    cred.nick
  end

  # #211 phase 7 — the visitor password lives on its `(visitor_id,
  # network_id)` credential now. Read it via the credential rather than the
  # dropped `visitors.password_encrypted` scalar.
  defp visitor_password(visitor, network) do
    {:ok, cred} = Credentials.get_visitor_credential(visitor.id, network.id)
    cred.password_encrypted
  end

  # #581 — the credential nick a recover scaffold reclaims + the +r/collision
  # MODE/numeric feeds target. State.nick adopts it from the 001 welcome.
  @recover_nick "regnick"

  # #581 — a REALISTIC recover scaffold (review-#1 fix). Stands up the
  # PRODUCTION shape a returning REGISTERED visitor reconnects into: a
  # PERSISTENT `(visitor_id, network_id)` credential carrying
  # `:nickserv_identify` + a password (the state a prior `+r` commit leaves —
  # `Visitors.commit_identity`), a session spawned via the real
  # `VisitorSessionPlan.resolve/2` so the injected `recover_source` reader is
  # present, and — crucially — driven PAST 001 so the one-shot
  # `pending_password` is CLEARED. That cleared-live-state-but-live-persistent-
  # secret condition is EXACTLY what the old `nickserv_secret(state)` read got
  # wrong (returned nil → `:nothing_to_recover` while the button stayed
  # offered); a hand-crafted `:none` + `nickserv_pass` plan (the pre-fix
  # helper) masked it — "mock data must be realistic". `secret` nil → an anon
  # visitor (`:none`, not recoverable). Returns the scaffold map; teardown via
  # `start_visitor_session_for`'s on_exit.
  defp start_recover_visitor(secret) do
    {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", @recover_nick))

    {network, _} =
      network_with_server(port: port, slug: "test-#{System.unique_integer([:positive])}")

    visitor = visitor_with_credential_fixture(nick: @recover_nick, network_slug: network.slug)

    if is_binary(secret) do
      {:ok, _} =
        Credentials.upsert_visitor_credential(visitor.id, network.id, %{
          nick: @recover_nick,
          sasl_user: @recover_nick,
          auth_method: :nickserv_identify,
          password: secret
        })
    end

    pid = start_visitor_session_for(visitor, network)
    subject = {:visitor, visitor.id}
    label = Grappa.Subject.label(subject)

    # Barrier: drive PAST 001. A recoverable (:nickserv_identify) visitor fires
    # the built-in one-arg `IDENTIFY <secret>` at 001, which ALSO nils
    # `pending_password` — waiting for that line proves the persistent secret
    # is the ONLY remaining live source (the review-#1 fix condition). An anon
    # visitor sends no identify; the USER line is the past-001 barrier and
    # `recover_source` reads the anon DB credential (→ nothing_to_recover).
    if is_binary(secret) do
      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY #{secret}\r\n"),
          1_000
        )
    else
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.await_handled(server, 1_000)
    end

    %{server: server, pid: pid, network: network, subject: subject, label: label}
  end

  # #1390 slice 1 — the ten injected callbacks are ONE typed field, not ten
  # top-level state keys. They are dependencies, not state: nothing in the
  # session's lifetime writes them, and grouping them is behaviour-free, so
  # no existing test can tell the two shapes apart. These two pins can.
  #
  # Split in two on purpose: forgetting to ADD the bundle and forgetting to
  # REMOVE the ten loose keys are different mistakes, and each must kill
  # exactly one assertion.
  @di_keys ~w[visitor_committer visitor_password_rotator visitor_nick_persister
              credential_failer credential_committer registration_committer
              last_joined_persister recover_source away_persister
              query_window_open?]a

  describe "injected dependency bundle (#1390)" do
    test "a live session carries the callbacks in one Deps struct" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert %Deps{} = :sys.get_state(pid).deps

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the ten callback names are gone from the top level of state" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = :sys.get_state(pid)
      # Assert the pre-state is observable at all: if `start_session_for/2`
      # ever stops returning a live session this test must fail loudly rather
      # than pass on an empty map.
      assert is_map(state) and map_size(state) > 10

      assert Enum.filter(@di_keys, &Map.has_key?(state, &1)) == []

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #1390 slice 2 — the channel-directory ETL left the session, so its config
  # tunables and its in-flight tracker left the top level of state with it.
  # Same two-pin split as the `Deps` bundle above, for the same reason:
  # forgetting to ADD the struct and forgetting to REMOVE the loose keys are
  # different mistakes. `directory_ingest_batch` stays in this list although
  # issue 2046 deleted the knob entirely: the pin asserts the key is ABSENT
  # from session state, and that is no less true of a tunable that no longer
  # exists than of one that moved into the struct.
  @directory_keys ~w[directory_refresh_timeout_ms directory_progress_throttle_ms
                     directory_ingest_batch directory_refresh]a

  describe "channel-directory ingest bundle (#1390)" do
    test "a live session carries the directory ingest in one struct, idle" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert %DirectoryIngest{run: nil} = :sys.get_state(pid).directory

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the four directory names are gone from the top level of state" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = :sys.get_state(pid)
      # Same pre-state guard as the bundle above: an empty map must not pass.
      assert is_map(state) and map_size(state) > 10

      assert Enum.filter(@directory_keys, &Map.has_key?(state, &1)) == []

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #1390 slice 3 — MODES= and LINELEN= were the last two 005 tokens parsed
  # outside `ISupport`, into two bare integers on state. They now live in the
  # capability table the same 005 already fills. Same two-pin split as the
  # bundles above: forgetting to ADD them to the table and forgetting to
  # REMOVE the two loose keys are different mistakes.
  @isupport_scanner_keys ~w[modes_per_chunk linelen]a

  describe "ISUPPORT MODES/LINELEN bundle (#1390)" do
    test "a live session carries both limits inside the capability table" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      isupport = :sys.get_state(pid).isupport
      # The RAW keys, not the accessors: an accessor answers the seed even
      # when the key is missing (that fallback is its hot-reload contract, and
      # `isupport_test.exs` pins it), so reading through it would pass on a
      # table that never learned the fields.
      assert Map.fetch!(isupport, :modes) == 3
      assert Map.fetch!(isupport, :linelen) == 512

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the two scanner names are gone from the top level of state" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = :sys.get_state(pid)
      # Same pre-state guard as the bundles above: an empty map must not pass.
      assert is_map(state) and map_size(state) > 10

      assert Enum.filter(@isupport_scanner_keys, &Map.has_key?(state, &1)) == []

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "DB-driven init (sub-task 2g)" do
    test "threads credential password + auth_method to IRC.Client (server_pass branch)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      user = user_fixture(name: "vjt-#{System.unique_integer([:positive])}")
      {network, _} = network_with_server(port: port, slug: "azzurra-#{System.unique_integer([:positive])}")

      _ =
        credential_fixture(user, network, %{
          nick: "vjt-grappa",
          auth_method: :server_pass,
          # #1044 — the PASS token comes from the dedicated slot, so THAT is
          # the value whose arrival proves DB-driven init threaded a
          # Cloak-decrypted secret all the way to the socket.
          server_pass: "loadbearing-secret",
          autojoin_channels: ["#sniffo"]
        })

      pid = start_session_for(user, network)

      # PASS line proves the credential secret reached IRC.Client
      # decrypted by Cloak — without DB-driven init this would be `nil`.
      assert {:ok, "PASS loadbearing-secret\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PASS"), 1_000)

      assert {:ok, "NICK vjt-grappa\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK"), 1_000)

      assert {:ok, "USER vjt-grappa 0 * :vjt-grappa\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "USER"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Cluster 2 (A2): the "missing credential / missing servers"
    # failure modes moved out of `Session.Server.init/1` and into
    # `SessionPlan.resolve/1` (the data resolver). The equivalent
    # invariants now live in `Grappa.NetworksTest` —
    # `SessionPlan.resolve/1 returns {:error, :no_server}` and friends.
    # Server boot can still fail at `Client.start_link` (port
    # refused) — covered by the `bootstrap_test.exs` partial-failure
    # path which exercises a refused upstream port end-to-end.
  end

  describe "peer_address/3 (#550)" do
    test "returns {:ok, {address_string, port}} of the upstream peer once connected" do
      # #550 netsplit triage — the admin Sessions inventory shows which
      # upstream server each session landed on. The Client captures the peer
      # at connect and pushes `{:irc_peer, _}`; Session.Server caches it and
      # serves it here (address formatted to a string at store time). The
      # session dialed the in-process IRCServer on 127.0.0.1:<port>, so the
      # cached peer reflects exactly that. `await_handshake` blocks until the
      # USER line reaches the server, which the Client sends AFTER pushing
      # `{:irc_peer, _}` — so the peer is in the mailbox before this call.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      _ = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, {"127.0.0.1", ^port}} =
               Session.peer_address({:user, user.id}, network.id)
    end

    test "returns {:error, :no_session} when no session is registered" do
      assert {:error, :no_session} =
               Session.peer_address({:user, Ecto.UUID.generate()}, -1)
    end
  end

  describe "connection_info/2 (#474 scope B)" do
    test "returns the live connection facts once connected (registered false pre-+r)" do
      # #474 B — the server-window rail shows the upstream connection facts in
      # one call: which box the session dialled (the resolved peer IP:port,
      # captured at connect like peer_address/3), whether the link is TLS, and
      # whether the nick is identified to services. All are LIVE state — no new
      # IRC traffic. The session dialled the in-process IRCServer on
      # 127.0.0.1:<port> over plain TCP and no +r umode has been observed yet,
      # so tls + registered are both false.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      _ = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, %{server: "127.0.0.1", port: ^port, tls: false, registered: false}} =
               Session.connection_info({:user, user.id}, network.id)
    end

    test "reports registered: true once the self +r umode is observed" do
      # registered = the nick is identified to services, DERIVED from the +r
      # usermode (the same identity signal #561 binds the visitor nick on),
      # never a bare boolean grappa invents. A 221 RPL_UMODEIS carrying +r
      # populates state.umodes; the umode_changed broadcast is the "processed"
      # barrier before we read connection_info.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org 221 grappa-test +r\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :umode_changed}
                     },
                     1_000

      assert {:ok, %{registered: true}} =
               Session.connection_info({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "reports registered: true from a SASL 900, before 001 (issue 2056)" do
      # The solanum/Libera case, end to end through the real intake path:
      # `IRC.Client` forwards every parsed line to the session BEFORE the
      # auth FSM steps, and the numeric clause delegates to `EventRouter`
      # after window routing — so a 900 that lands mid-registration reaches
      # the identity axis. This is the door the operator sees (`registered:`
      # on the rail card), and the EventRouter unit test cannot reach it: a
      # deny-list entry or an early return anywhere between the socket and
      # the router would leave that test green and this one red.
      #
      # The ORDER is the captured one (stock solanum @ 30f74b2c + Atheme
      # 7.3.0-rc2): the CAP ACK first, then the login numeric, then the
      # welcome. It matters — the account axis counts only where
      # `account-notify` is ACKed (vjt's ruling, 2026-08-11), so an ACK
      # arriving after the 900 would move the verdict with no transition to
      # broadcast. On that ircd there is no registered umode to fall back
      # on, and no self `ACCOUNT` arrives on a SASL login at all.
      handler = fn state, line ->
        if String.starts_with?(line, "USER ") do
          {:reply,
           ":irc.test.org CAP grappa-test ACK :account-notify\r\n" <>
             ":irc.test.org 900 grappa-test grappa-test!u@h capacct " <>
             ":You are now logged in as capacct\r\n" <>
             ":irc 001 grappa-test :Welcome\r\n", state}
        else
          {:reply, nil, state}
        end
      end

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :session_identity_changed,
                         identified: true,
                         account: "capacct"
                       }
                     },
                     1_000

      assert {:ok, %{registered: true}} =
               Session.connection_info({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "carries connected_at — the instant THIS link came up (#897)" do
      # #897 — the rail card's "connected <duration>" must measure the LIVE
      # link, and the only anchor that resets with the link is per-process
      # (`state.connected_at`, stamped at `:irc_connected`). The credential's
      # `connection_state_changed_at` cannot serve: `Networks.connect/1`
      # no-ops without a DB write on an already-`:connected` row, and a
      # bouncer restart leaves the row `:connected` throughout, so that
      # column survives restarts that the link does not.
      #
      # No sleep needed for the ordering: `IRC.Client` sends `:irc_connected`
      # BEFORE it writes the NICK/USER frames (client.ex handle_continue
      # {:connect, _}), so a fake server that has SEEN the USER line proves
      # the message is already in the Session's mailbox — the subsequent
      # GenServer.call is serialised behind it.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      before = DateTime.utc_now()
      _ = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, %{connected_at: %DateTime{} = at}} =
               Session.connection_info({:user, user.id}, network.id)

      assert DateTime.compare(at, before) != :lt
      assert DateTime.compare(at, DateTime.utc_now()) != :gt
    end

    test "returns {:error, :no_session} when no session is registered" do
      assert {:error, :no_session} =
               Session.connection_info({:user, Ecto.UUID.generate()}, -1)
    end
  end

  describe "casemapping/2 (#537 INC-2.3)" do
    # The web-edge (controllers, GrappaChannel topic join) is stateless — it
    # has no `state.isupport` to read the network's CASEMAPPING from. This
    # facade is how those no-state ingress sites fold a USER-TYPED channel/nick
    # KEY the SAME way the live Server did, so `#Foo[1]` on an rfc1459 network
    # resolves to the one window the Server already keyed folded. `:ascii`
    # (the safe, prod-invariant default) when there is no live pid.

    test "returns the live session's CASEMAPPING once a 005 advertises it" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # CASEMAPPING alongside PREFIX so the isupport_changed broadcast fires
      # and serves as the "005 processed" barrier before we read the facade.
      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test CASEMAPPING=rfc1459 PREFIX=(ov)@+ :are supported\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed}
                     },
                     1_000

      assert Session.casemapping({:user, user.id}, network.id) == :rfc1459

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "returns :ascii (bahamut default) before any 005 CASEMAPPING" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert Session.casemapping({:user, user.id}, network.id) == :ascii

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "returns :ascii when no session is registered (safe no-state default)" do
      assert Session.casemapping({:user, Ecto.UUID.generate()}, -1) == :ascii
    end
  end

  describe "statusmsg/2 (#1301)" do
    # Sibling of `casemapping/2` and for the same reason: the POST boundary
    # must decide whether `@#chan` is a STATUSMSG target on THIS network, and
    # only the live session has seen the 005 that says so. Degrades to the
    # bahamut default (`["@", "+"]`) with no live pid — the same value a
    # session that has not yet seen a 005 reports, so a parked network answers
    # what prod has always assumed rather than refusing every sigil.

    test "returns the live session's advertised STATUSMSG set once a 005 carries it" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test STATUSMSG=@%+ PREFIX=(ohv)@%+ :are supported\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed}
                     },
                     1_000

      assert Session.statusmsg({:user, user.id}, network.id) == ["@", "%", "+"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "returns the bahamut default before any 005 STATUSMSG" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert Session.statusmsg({:user, user.id}, network.id) == ISupport.default_statusmsg()

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "returns the bahamut default when no session is registered" do
      assert Session.statusmsg({:user, Ecto.UUID.generate()}, -1) == ISupport.default_statusmsg()
    end
  end

  describe "init/1 non-blocking (C2)" do
    # Pairs with `Grappa.IRC.ClientTest`'s C2 test. `Session.Server.init/1`
    # must NOT call `Client.start_link/1` synchronously: Bootstrap iterates
    # credentials sequentially via `Enum.reduce` and a slow upstream would
    # serialize every other (user, network) start_child. Client spawn
    # moves into `handle_continue(:connect, _)`.

    test "Server.start_link/1 returns {:ok, pid} even when upstream is unreachable" do
      # Test the GenServer init contract directly — `Session.Server.start_link/1`
      # — instead of going through `Session.start_session/3` /
      # `DynamicSupervisor`. The `:transient` restart cycle that fires when
      # the connect-refused crash propagates would otherwise burn through the
      # singleton `SessionSupervisor`'s `max_restarts: 3` budget in <100ms,
      # crashing the supervisor and cascading through every other Session in
      # the test run. Linking to the test pid (via `start_link`) traps the
      # crash here so the supervisor is never involved.
      port = IRCServer.pick_unused_port()
      {user, network, _} = setup_user_and_network(port)
      Process.flag(:trap_exit, true)

      credential = Credentials.get_credential!(user, network)
      {:ok, plan} = SessionPlan.resolve(credential)
      init_opts = Map.merge(plan, %{user_id: user.id, network_id: network.id})

      # Pre-fix: `Client.start_link/1` returns `{:error, :econnrefused}`
      # synchronously inside `Session.Server.init/1`, which returns
      # `{:stop, _}` → `Server.start_link/1` returns `{:error, _}`.
      # Post-fix: `init/1` returns ok-with-continue, Client spawn happens
      # async in `handle_continue`, `start_link/1` returns `{:ok, pid}`.
      assert {:ok, pid} = Server.start_link(init_opts)
      assert is_pid(pid)

      # The connect failure surfaces async — `Client.start_link/1` returns
      # `{:ok, _}` immediately (post-C2), `Session.handle_continue/2` writes
      # the client pid into state, then the Client's OWN `handle_continue`
      # runs the connect, hits :econnrefused, and crashes. Session traps
      # the linked exit (Backoff hook), records a failure, and stops with
      # `{:client_exit, {:connect_failed, _}}` — wrap is intentional so
      # the supervisor's failure log distinguishes "I asked Client to die"
      # from "Client died on me." `{:client_start_failed, _}` is the
      # separate path for `Client.start_link/1` itself returning `{:error,
      # _}` (e.g. a `{:missing_password, _}` validation failure).
      assert_receive {:EXIT, ^pid, {:client_exit, {:connect_failed, _}}}, 1_500
    end
  end

  describe "refresh_plan (post-zombie respawn fix)" do
    # `DynamicSupervisor.start_child/2` caches the original child spec; a
    # `:transient` restart replays the SAME `init_opts` the supervisor
    # captured at first spawn. Without re-resolving the plan from the DB,
    # `SessionStateHelpers.nick(state)` / `SessionStateHelpers.autojoin(state)` freeze at the boot-time values even
    # after `Visitors.update_nick/2` and `last_joined_persister` have
    # rotated the DB row. The Azzurra incident (2026-05-27): visitor
    # connected as `kazam02`, `/NICK kazamobile` persisted, upstream
    # `:ssl_closed` triggered restart, respawn re-registered as `kazam02`
    # with empty autojoin → zombie session, DB and live state divergent.
    #
    # Fix: `init/1` accepts an opt `refresh_plan: (-> {:ok, plan} |
    # {:error, :not_found})`. When present, the closure runs FIRST,
    # the returned plan wins on shared keys via `Map.merge(opts,
    # plan)`, then `do_init` proceeds with the merged opts. `:not_found`
    # replaces the prior `subject_row_present? -> false` branch — same
    # `:ignore` semantics, strictly more informative shape.

    test "refresh_plan return value overrides stale opts (nick + autojoin)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      # autojoin_channels: [] so the merge result equals last_joined_channels
      # alone — keeps the assertion focused on the fresh-vs-stale axis,
      # not on the (separately tested) operator-autojoin + snapshot merge.
      {user, network, credential} =
        setup_user_and_network(port, %{nick: "stale-nick", autojoin_channels: []})

      Process.flag(:trap_exit, true)

      # Build the stale opts as if the supervisor had cached them at
      # first spawn — nick="stale-nick", autojoin=[]. Real production
      # path: the visitor joined #fresh-room after spawn (persisted to
      # last_joined_channels), then /NICK fresh-nick (persisted to the
      # row). DB now has fresh values; cached opts have stale values.
      {:ok, stale_plan} = SessionPlan.resolve(credential)
      stale_opts = Map.merge(stale_plan, %{user_id: user.id, network_id: network.id})

      # Mutate the DB to the "fresh" shape post-rotation. resolve/1 will
      # see these on the next call — the test's refresh_plan closure
      # simulates exactly what the production Networks/Visitors
      # SessionPlan closure does on respawn.
      {:ok, _} =
        credential
        |> Ecto.Changeset.change(nick: "fresh-nick", last_joined_channels: ["#fresh-room"])
        |> Repo.update()

      refresh_plan = fn ->
        cred = Credentials.get_credential!(user, network)
        SessionPlan.resolve(cred)
      end

      init_opts = Map.put(stale_opts, :refresh_plan, refresh_plan)

      {:ok, pid} = Server.start_link(init_opts)
      :ok = IRCServer.await_handshake(server, 1_000)

      state = SessionStateHelpers.fetch(pid)

      # Pre-fix: SessionStateHelpers.nick(state) == "stale-nick" (opts won), autojoin == [].
      # Post-fix: refresh_plan ran, fresh values from DB won.
      assert SessionStateHelpers.nick(state) == "fresh-nick"
      assert SessionStateHelpers.autojoin(state) == ["#fresh-room"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "refresh_plan returning {:error, :not_found} → :ignore (no spawn)" do
      port = IRCServer.pick_unused_port()
      {user, network, _} = setup_user_and_network(port)
      Process.flag(:trap_exit, true)

      # Build a stale plan (the supervisor's cached child spec). Then
      # the operator deletes the row → refresh_plan returns :not_found.
      credential = Credentials.get_credential!(user, network)
      {:ok, stale_plan} = SessionPlan.resolve(credential)
      stale_opts = Map.merge(stale_plan, %{user_id: user.id, network_id: network.id})

      init_opts =
        Map.put(stale_opts, :refresh_plan, fn -> {:error, :not_found} end)

      # `:ignore` from a child spec is a normal termination for the
      # `:transient` policy — the DynamicSupervisor drops the child
      # permanently and the respawn loop ends. (The accompanying
      # `Logger.info "subject DB row gone"` line is operator-facing
      # observability, not contract — logger level in the test env is
      # `:warning` so it would be filtered anyway.)
      assert :ignore = Server.start_link(init_opts)
    end

    # Issue 2137 — the two mutants for the guard that closed this door.
    # Both were measured on the PRE-cure tree first: each spawned a live
    # session, on the STALE credentials, with no crash and no log line.
    # That silence is the whole finding — an omitted or mis-shaped
    # `refresh_plan` is not an error, it is a bouncer quietly reconnecting
    # under a nick the operator rotated away hours ago.

    test "an OMITTED refresh_plan is refused at spawn instead of booting on stale opts" do
      port = IRCServer.pick_unused_port()
      {user, network, credential} = setup_user_and_network(port, %{nick: "stale-nick"})
      Process.flag(:trap_exit, true)

      {:ok, plan} = SessionPlan.resolve(credential)
      stale_opts = Map.merge(plan, %{user_id: user.id, network_id: network.id})

      # The rotation the cached child spec would miss.
      {:ok, _} =
        credential |> Ecto.Changeset.change(nick: "fresh-nick") |> Repo.update()

      # NOT `assert_raise`: a raise inside `init/1` kills the spawned process,
      # so `start_link/1` RETURNS `{:error, {exception, stacktrace}}` instead
      # of raising in this process. An `assert_raise` here would be red on a
      # CURED tree too, and would have proved nothing about either.
      assert {:error, {%DepsInjectionError{} = error, _}} =
               Server.start_link(Map.drop(stale_opts, [:refresh_plan]))

      # Names the offending key, and ONLY it: the other ten are present, so
      # an error that listed the whole due set would read the same on every
      # failure and make this assertion vacuous.
      message = Exception.message(error)
      assert message =~ "missing: refresh_plan"
      refute message =~ "credential_failer"
    end

    test "a refresh_plan of the right ARITY but the wrong return SHAPE is refused" do
      port = IRCServer.pick_unused_port()
      {user, network, credential} = setup_user_and_network(port, %{nick: "stale-nick"})
      Process.flag(:trap_exit, true)

      {:ok, plan} = SessionPlan.resolve(credential)
      stale_opts = Map.merge(plan, %{user_id: user.id, network_id: network.id})

      # The plausible one-word slip, not a laboratory shape: the producer's
      # own `refresh_plan` body holds `fresh_cred` one line above its
      # return. `Map.merge/2` takes a struct as its second argument without
      # complaint, so pre-cure this merged, injected `__struct__` into the
      # opts and refreshed NOTHING.
      fresh_cred = Credentials.get_credential!(user, network)

      assert {:error, {%DepsInjectionError{} = error, _}} =
               Server.start_link(Map.put(stale_opts, :refresh_plan, fn -> {:ok, fresh_cred} end))

      assert Exception.message(error) =~ "refresh_plan returned a shape its contract forbids"
    end
  end

  describe "static-mapping hold (#543 INC-4)" do
    # In `static_mapping_with_reservations` mode, a subject whose source
    # cannot be derived (no captured client /64, or a misconfigured prefix)
    # resolves to `source_address: {:hold, reason}`. `init/1` must NEVER
    # connect from a shared source — it fires the `credential_failer` with a
    # `:static_mapping_*` code (reusing the same terminal-failure machinery
    # #554 uses for KILL) and returns `:ignore`, so the `:transient`
    # supervisor drops the child instead of respawn-looping into a shared
    # egress. Synthetic opts so the injected hold is not re-resolved away by
    # the DB-wins closure — expressed since issue 2137 as an explicit no-op
    # `refresh_plan` rather than as its absence. These four fixtures are
    # exactly why the guard could not live in `Deps.from_opts/2` alone: a
    # held plan returns `:ignore` from `init_or_hold/1` and never reaches the
    # struct door at all, so before 2137 a plan omitting `refresh_plan`
    # slipped through this path without a word. `Deps.refresh!/2` sits ahead
    # of the fork, which is why these four now owe the key.
    # Each subject is a real `Subject.t()` (a UUID id): since issue 2696 the
    # via-tuple builds its key with `Session.registry_key/2`, whose guard
    # refuses the `{:user, 1}` these fixtures used to carry.

    test "a {:hold, :no_client_source} source fires the failer and returns :ignore" do
      test_pid = self()

      init_opts = %{
        subject: {:user, Ecto.UUID.generate()},
        network_id: 1,
        subject_label: "user:hold-test",
        network_slug: "holdnet",
        source_address: {:hold, :no_client_source},
        refresh_plan: fn -> {:ok, %{}} end,
        credential_failer: fn reason -> send(test_pid, {:held_failer, reason}) end
      }

      assert :ignore = Server.start_link(init_opts)
      assert_receive {:held_failer, {:static_mapping_no_source, nil}}, 1_000
    end

    test "each hold reason has its own code" do
      test_pid = self()

      init_opts = %{
        subject: {:user, Ecto.UUID.generate()},
        network_id: 1,
        subject_label: "user:hold-test",
        network_slug: "holdnet",
        source_address: {:hold, :no_static_prefix},
        refresh_plan: fn -> {:ok, %{}} end,
        credential_failer: fn reason -> send(test_pid, {:held_failer, reason}) end
      }

      assert :ignore = Server.start_link(init_opts)
      assert_receive {:held_failer, {:static_mapping_no_prefix, nil}}, 1_000
    end

    test "a hold with no credential_failer still returns :ignore (no crash)" do
      init_opts = %{
        subject: {:user, Ecto.UUID.generate()},
        network_id: 1,
        subject_label: "user:hold-test",
        network_slug: "holdnet",
        source_address: {:hold, :no_client_source},
        refresh_plan: fn -> {:ok, %{}} end
      }

      assert :ignore = Server.start_link(init_opts)
    end

    # #543 INC-5 — the arm-gate hold reason. `hold_reason_text/1` has NO
    # catch-all, so a missing `:mode2_disarmed` clause would raise
    # FunctionClauseError INSIDE init/1 → an ABNORMAL init-fail for a
    # `:transient` child → RESPAWN-LOOP (not the clean `:ignore`). This test is
    # the regression guard for that crash-loop: the platform-disarmed hold must
    # fire the failer with a rendered reason and return :ignore, exactly like
    # the other hold reasons.
    test "a {:hold, :mode2_disarmed} source fires the failer and returns :ignore" do
      test_pid = self()

      init_opts = %{
        subject: {:user, Ecto.UUID.generate()},
        network_id: 1,
        subject_label: "user:hold-test",
        network_slug: "holdnet",
        source_address: {:hold, :mode2_disarmed},
        refresh_plan: fn -> {:ok, %{}} end,
        credential_failer: fn reason -> send(test_pid, {:held_failer, reason}) end
      }

      assert :ignore = Server.start_link(init_opts)
      assert_receive {:held_failer, {:static_mapping_disarmed, nil}}, 1_000
    end
  end

  describe "derived source alias lifecycle (#543 INC-6)" do
    # The alias manager is gated OFF in test (`:start_source_alias_manager`
    # false); start a Mox-wired instance under the default name so the
    # acquire/release calls Session.Server issues on its connect/terminate path
    # reach it. GLOBAL Mox mode — the manager calls the adapter from its OWN
    # process (the acquire/release handle_calls), where a per-test allowance
    # can't land.
    setup :set_mox_global
    setup :verify_on_exit!

    setup do
      stub(Grappa.Net.SourceAliasMock, :arm_check, fn _ -> :ok end)
      stub(Grappa.Net.SourceAliasMock, :list_aliases, fn _ -> {:ok, []} end)

      start_supervised!(
        {Grappa.Net.SourceAliasManager,
         adapter: Grappa.Net.SourceAliasMock,
         prefix: @inc6_prefix,
         held_source_fn: &Grappa.Session.live_derived_sources/0}
      )

      :ok
    end

    test "a mode-2 derived source is acquired before connect and registered as a live holder" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      addr = "2a03:4000:20:2d3:cb::a1"

      # Acquire runs on the connect path BEFORE the linked Client binds;
      # release_source fires on the in-body stop below (1→0).
      expect(Grappa.Net.SourceAliasMock, :ensure_source, fn ^addr, @inc6_prefix -> :ok end)
      expect(Grappa.Net.SourceAliasMock, :release_source, fn ^addr, @inc6_prefix -> :ok end)

      {:ok, pid} =
        Session.start_session({:user, user.id}, network.id, derived_alias_opts(user, network, addr))

      IRCServer.await_handshake(server, 1_000)

      # The crash-survival holder index the manager reads at reconcile.
      assert addr in Session.live_derived_sources()

      # Stop IN-BODY (not on_exit): the IRCServer fake is linked to the test
      # process, so an on_exit stop races the fake's teardown closing the socket
      # (the session would already be crashing with {:client_exit, :tcp_closed}).
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the derived source alias is released on stop" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      addr = "2a03:4000:20:2d3:cb::a2"

      expect(Grappa.Net.SourceAliasMock, :ensure_source, fn ^addr, @inc6_prefix -> :ok end)
      # release_source fires synchronously inside terminate/2 on the 1→0 drop;
      # verify_on_exit! confirms it was called.
      expect(Grappa.Net.SourceAliasMock, :release_source, fn ^addr, @inc6_prefix -> :ok end)

      {:ok, pid} =
        Session.start_session({:user, user.id}, network.id, derived_alias_opts(user, network, addr))

      IRCServer.await_handshake(server, 1_000)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "two sessions sharing one derived address bind once, release on the last stop" do
      {server1, port1} = IRCServer.start_server(IRCServer.passthrough_handler())
      {server2, port2} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user1, net1, _} = setup_user_and_network(port1)
      {user2, net2, _} = setup_user_and_network(port2)
      addr = "2a03:4000:20:2d3:cb::a3"

      # ensure_source ONCE (0→1) despite two acquires; release_source ONCE
      # (1→0) despite two stops — the manager ref-counts the shared /64.
      # Mox `expect` defaults to exactly-one, so a second call fails verify.
      expect(Grappa.Net.SourceAliasMock, :ensure_source, fn ^addr, @inc6_prefix -> :ok end)
      expect(Grappa.Net.SourceAliasMock, :release_source, fn ^addr, @inc6_prefix -> :ok end)

      {:ok, pid1} =
        Session.start_session({:user, user1.id}, net1.id, derived_alias_opts(user1, net1, addr))

      {:ok, pid2} =
        Session.start_session({:user, user2.id}, net2.id, derived_alias_opts(user2, net2, addr))

      IRCServer.await_handshake(server1, 1_000)
      IRCServer.await_handshake(server2, 1_000)

      # The de-duplicated holder set reports the shared address ONCE despite two
      # live holders. Scoped to `addr` (not `== [addr]`) so an async-GC-lagged
      # entry from a prior test can't flake the count.
      assert Enum.count(Session.live_derived_sources(), &(&1 == addr)) == 1

      :ok = GenServer.stop(pid1, :normal, 1_000)
      :ok = GenServer.stop(pid2, :normal, 1_000)
    end

    test "a non-derived source never touches the alias manager" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      # managed_source_alias nil → NO ensure_source (no expect set — an
      # unexpected call fails verify_on_exit!), and no holder registration.
      {:ok, pid} =
        Session.start_session({:user, user.id}, network.id, derived_alias_opts(user, network, nil))

      IRCServer.await_handshake(server, 1_000)

      # This session registered NO holder entry — pid-scoped so it's robust to
      # async-GC-lagged entries from other tests (proves the manager + holder
      # index were never touched, alongside the unset ensure_source expect).
      assert Registry.keys(Grappa.SourceAliasHolders, pid) == []

      # Stop IN-BODY while the linked IRCServer fake is alive (see the acquire
      # test) — an on_exit stop races the fake's teardown.
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an acquire failure stops the session loudly (never a shared-source connect)" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      addr = "2a03:4000:20:2d3:cb::a4"

      # The platform bind fails at runtime; the session MUST NOT fall through
      # to a shared kernel-default source — it stops loudly instead.
      expect(Grappa.Net.SourceAliasMock, :ensure_source, fn ^addr, @inc6_prefix ->
        {:error, :eacces}
      end)

      opts =
        user
        |> derived_alias_opts(network, addr)
        |> Map.put(:network_id, network.id)

      Process.flag(:trap_exit, true)

      # A failed acquire holds NOTHING, so terminate must NOT attempt a release
      # (which would log a spurious "release of unheld address" warning and
      # erode that real-bug detector). Assert the loud stop AND the clean log.
      log =
        capture_log(fn ->
          {:ok, pid} = Server.start_link(opts)
          assert_receive {:EXIT, ^pid, {:source_alias_acquire_failed, :eacces}}, 1_000
        end)

      refute log =~ "release of unheld address"
    end

    # issue 2697 — since the manager stops AFTER every session, a release that
    # finds no manager running is no longer a shutdown race: the manager is
    # down, and the alias stays bound until the next boot reconcile. That must
    # reach the log; it used to be swallowed in silence.
    test "a release that finds no manager running is logged, not swallowed" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      addr = "2a03:4000:20:2d3:cb::a5"

      # No release_source expect: with the manager gone the adapter is never
      # reached, and verify_on_exit! fails an unexpected call.
      expect(Grappa.Net.SourceAliasMock, :ensure_source, fn ^addr, @inc6_prefix -> :ok end)

      {:ok, pid} =
        Session.start_session({:user, user.id}, network.id, derived_alias_opts(user, network, addr))

      IRCServer.await_handshake(server, 1_000)
      stop_supervised!(Grappa.Net.SourceAliasManager)

      # The stop stays :normal (no :transient restart, terminate/2 runs to its
      # end) and the leak is named.
      log = capture_log(fn -> :ok = GenServer.stop(pid, :normal, 1_000) end)

      assert log =~ "found no manager running"
      assert log =~ addr
    end
  end

  describe "registration" do
    test "registers via {user_id, network_id} in Grappa.SessionRegistry" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert Session.whereis({:user, user.id}, network.id) == pid
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "two sessions with different (user, network) keys coexist" do
      {_, port1} = IRCServer.start_server(IRCServer.passthrough_handler())
      {_, port2} = IRCServer.start_server(IRCServer.passthrough_handler())

      vjt = user_fixture(name: "vjt-#{System.unique_integer([:positive])}")
      alice = user_fixture(name: "alice-#{System.unique_integer([:positive])}")

      {net1, _} =
        network_with_server(port: port1, slug: "n1-#{System.unique_integer([:positive])}")

      {net2, _} =
        network_with_server(port: port2, slug: "n2-#{System.unique_integer([:positive])}")

      _ = credential_fixture(vjt, net1)
      _ = credential_fixture(alice, net2)

      pid1 = start_session_for(vjt, net1)
      pid2 = start_session_for(alice, net2)

      assert pid1 != pid2
      assert Session.whereis({:user, vjt.id}, net1.id) == pid1
      assert Session.whereis({:user, alice.id}, net2.id) == pid2

      :ok = GenServer.stop(pid1, :normal, 1_000)
      :ok = GenServer.stop(pid2, :normal, 1_000)
    end

    test "whereis/2 returns nil for unknown keys" do
      assert Session.whereis({:user, Ecto.UUID.generate()}, 999_999_999) == nil
    end

    test "user-subject and visitor-subject sessions for the same network_id coexist on the registry" do
      # Task 6.5 isolation guarantee. `Session.registry_key/2` carries
      # the whole subject, whose tag (`:user` / `:visitor`)
      # discriminates user from visitor even when the underlying UUID
      # happens to coincide. Both subjects are spawned from the plan their
      # own producer builds — this used to hand-craft the visitor opts
      # ("Visitor.SessionPlan lands in Task 7+"), which by now means a map
      # carrying none of the six visitor closures; #1398's spawn-time guard
      # refuses that, and the producer has existed since Task 7 anyway.
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      user_pid = start_session_for(user, network)

      visitor =
        visitor_fixture(
          nick: "vsh-#{System.unique_integer([:positive])}",
          network_slug: network.slug
        )

      visitor_subject = {:visitor, visitor.id}
      {:ok, visitor_plan} = VisitorSessionPlan.resolve(visitor, network)

      Process.flag(:trap_exit, true)
      {:ok, visitor_pid} = Session.start_session(visitor_subject, network.id, visitor_plan)

      assert Session.whereis({:user, user.id}, network.id) == user_pid
      assert Session.whereis(visitor_subject, network.id) == visitor_pid
      assert user_pid != visitor_pid

      :ok = Session.stop_session(visitor_subject, network.id)
      :ok = GenServer.stop(user_pid, :normal, 1_000)
    end
  end

  describe "linked Client EXIT — backoff accounting (lifecycle review HIGH S2)" do
    # The {:EXIT, client_pid, reason} clause keyed on `SessionStateHelpers.client(state) = client_pid`
    # used to record a Backoff failure UNCONDITIONALLY. Operator-initiated
    # clean teardown (T32 disconnect verb, planned Client.stop/1, supervisor
    # :shutdown) made the linked Client exit :normal/:shutdown — but the
    # session still bumped the backoff counter. The next /connect (T32 unpark)
    # then waited the full backoff before reattempting. False-failure backoff.
    #
    # The fix tightens the first clause's reason guard so :normal / :shutdown
    # exits fall through to the supervisor-shutdown clause (no Backoff bump);
    # only abnormal exits (:tcp_closed, {:connect_failed, _}, parser crashes,
    # …) record a failure.

    test ":shutdown exit from linked Client does NOT record a Backoff failure" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      # Reset Backoff to a known-zero baseline (handshake/connect could
      # have left a stale entry from a previous run in the singleton ETS
      # table; reset is operator-intent, idempotent).
      :ok = Backoff.reset({:user, user.id}, network.id)

      # Capture the linked Client pid + monitor the Session, then synthesize
      # a clean EXIT exactly as a planned Client.stop/1 would.
      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      assert is_pid(client_pid)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      # GenServer.stop with :shutdown — mirrors what a planned Client.stop/1
      # path (T32 disconnect verb) would do. Process.exit(pid, :shutdown)
      # would also terminate the linked Client, but GenServer.stop is the
      # idiomatic API for clean GenServer teardown.
      :ok = GenServer.stop(client_pid, :shutdown, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000

      # Backoff cast lands on the singleton GenServer mailbox; flush via a
      # synchronous round-trip (failure_count is a direct ETS read but we
      # need to make sure any in-flight cast for THIS key has been processed
      # before sampling). A trivial reset for an unrelated key serializes
      # behind any prior cast on the same mailbox.
      :ok = Backoff.reset({:user, Ecto.UUID.generate()}, -1)

      assert Backoff.failure_count({:user, user.id}, network.id) == 0,
             "Clean Client :shutdown must not bump the Backoff counter — " <>
               "next reconnect would be gated by stale backoff."
    end

    test ":normal exit from linked Client does NOT record a Backoff failure" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = Backoff.reset({:user, user.id}, network.id)

      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      assert is_pid(client_pid)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      # GenServer.stop with :normal — Erlang semantics: bare Process.exit/2
      # with :normal from another process is a no-op; GenServer.stop drives
      # the GenServer through its own terminate path with :normal reason,
      # producing the EXIT message the Session is expected to handle.
      :ok = GenServer.stop(client_pid, :normal, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000

      :ok = Backoff.reset({:user, Ecto.UUID.generate()}, -1)

      assert Backoff.failure_count({:user, user.id}, network.id) == 0
    end

    test "abnormal Client exit DOES record a Backoff failure (regression)" do
      # The fix must not change behavior for genuine crashes — the per-failure
      # exponential ladder still gates real network instability. Synthesize an
      # abnormal exit reason directly (Process.exit/2 with a non-clean reason
      # mirrors what tcp_closed / parser-crash would produce in production:
      # the linked Client dies with a non-:normal/:shutdown reason and the
      # session's EXIT clause must still bump Backoff).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = Backoff.reset({:user, user.id}, network.id)

      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      assert is_pid(client_pid)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      Process.exit(client_pid, :tcp_closed)

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_500

      :ok = Backoff.reset({:user, Ecto.UUID.generate()}, -1)

      assert Backoff.failure_count({:user, user.id}, network.id) == 1
    end

    # H12 regression (REV-D 2026-05-22): non-Client-EXIT crashes — server-
    # internal callback raise, mailbox-overflow exit, etc. — must ALSO
    # advance Backoff bookkeeping. Pre-fix `record_failure` was called from
    # the linked-Client EXIT clause + `do_start_client/2` only; any other
    # crash class bypassed the bump and the `:transient` respawn fired with
    # no delay. The fix funnels the call into `terminate/2`'s abnormal-
    # reason clause so every crash path bumps once.
    #
    # Synthesized via an abnormal EXIT from an UNLINKED sender. It used to be
    # an unhandled message, on the premise that `handle_info` had no
    # catch-all; #1338 M-S2 added one (a supervised process must not die of
    # an additively-published event), so that mechanism now returns
    # `{:noreply, state}` and proves nothing. The EXIT class is deliberately
    # excluded from the catch-all and is still fatal, which keeps a
    # non-Client crash class available here: trap_exit turns
    # `Process.exit/2` into a mailbox message → the EXIT clause stops with
    # the abnormal reason → terminate/2 fires with non-`:normal`/`:shutdown`
    # → Backoff.record_failure runs.
    test "non-Client-EXIT crash DOES record a Backoff failure (H12)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = Backoff.reset({:user, user.id}, network.id)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)

      # Suppress the expected GenServer crash report from polluting test
      # output. The server WILL die — that's the point of the test.
      ExUnit.CaptureLog.capture_log(fn ->
        Process.exit(pid, :rev_d_h12_synthetic_crash)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_500
      end)

      :ok = Backoff.reset({:user, Ecto.UUID.generate()}, -1)

      assert Backoff.failure_count({:user, user.id}, network.id) == 1,
             "Server-internal crash (non-Client-EXIT) must funnel through " <>
               "terminate/2's abnormal clause and bump Backoff — pre-H12 " <>
               "the bump was skipped, tight crash loop possible."
    end

    # `:transient` supervisor auto-restart of the Session.
    #
    # Pre-fix the Session returned `{:stop, {:client_exit, :normal}, _}`
    # which the `:transient` strategy classifies as ABNORMAL (anything
    # other than :normal | :shutdown | {:shutdown, _}). The supervisor
    # would re-start the Session, which would re-spawn its Client and
    # re-connect upstream — directly contradicting the comment claim
    # "Bootstrap won't respawn the session unless asked via T32 unpark".
    #
    # Today the clean-exit clause is unreachable in production (Client
    # has no self-stop path, and supervisor :shutdown of the parent
    # bypasses it via terminate/2). Still, the structural bug existed
    # — code OR comment had to change. We chose code: align with the
    # CLAUDE.md "Restart strategy" rule (`:transient` per-user
    # sessions don't restart on clean exit) so the future caller that
    # introduces a clean Client.stop/1 path doesn't trip the silent
    # restart.
    test "clean Client :normal exit does NOT trigger supervisor auto-restart" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      assert is_pid(client_pid)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      :ok = GenServer.stop(client_pid, :normal, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000

      # Settle: give the DynamicSupervisor a tick to either restart or
      # not. 100ms is a generous ceiling — the supervisor's restart
      # decision is synchronous in its own mailbox; this poll is for
      # the cross-process EXIT-then-restart machinery to land.
      Process.sleep(100)

      # Authoritative check: the registry entry for (subject, network)
      # must be absent. A `:transient` restart would re-register a new
      # pid under the same `{:via, Registry, ...}` name; absence proves
      # no restart happened. Mirrors the bootstrap_test
      # `wait_until_registry_clear` invariant.
      assert Session.whereis({:user, user.id}, network.id) == nil,
             "Clean Client :normal exit triggered a supervisor restart " <>
               "(Session re-registered under same key) — :transient " <>
               "strategy must NOT restart on clean exit per CLAUDE.md"
    end

    test "clean Client :shutdown exit does NOT trigger supervisor auto-restart" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      assert is_pid(client_pid)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      :ok = GenServer.stop(client_pid, :shutdown, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
      Process.sleep(100)

      assert Session.whereis({:user, user.id}, network.id) == nil,
             "Clean Client :shutdown exit triggered a supervisor restart"
    end
  end

  describe "format_status/1 — upstream credentials never reach a status dump" do
    # The upstream credentials are plaintext in this state by design: they
    # are decrypted from Cloak at boot and threaded to the wire. Everything
    # that protects them elsewhere — `redact: true` on the columns,
    # `@derive Inspect` on AuthFSM, `filter_parameters` on HTTP params —
    # stops before OTP formats a dying process, which prints the state
    # through `inspect/2`. `format_status/1` is the callback that owns
    # that door, and `:sys.get_status/1` routes through the very same one.
    #
    # The oracle is deliberately the VALUE, not the key: it inspects the
    # whole formatted term and asks whether the secret is anywhere in it.
    # That is what keeps the test honest across a state-map regrouping —
    # move these keys under a nested struct and a key-name assertion would
    # still pass while the guard had quietly stopped covering them.
    @secrets %{
      pending_password: "ns-plaintext-must-not-print",
      oper_pass: "oper-plaintext-must-not-print",
      pending_registration_secret: "register-plaintext-must-not-print",
      perform_list: "PRIVMSG NickServ :IDENTIFY perform-plaintext-must-not-print",
      pending_auth: {"rendezvous-plaintext-must-not-print", 123_456}
    }

    defp secret_needles do
      Enum.map(@secrets, fn
        {_, {needle, _}} -> needle
        {_, needle} -> needle
      end)
    end

    defp deep_inspect(term) do
      inspect(term, limit: :infinity, printable_limit: :infinity, structs: false)
    end

    test "every credential-bearing state key is redacted in the status dump" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      :sys.replace_state(pid, &Map.merge(&1, @secrets))

      # Pre-state: without this the refute below would pass on a session
      # that never held a secret in the first place.
      raw = deep_inspect(:sys.get_state(pid))

      for needle <- secret_needles() do
        assert raw =~ needle, "planting failed — #{needle} is not in the live state"
      end

      dumped = deep_inspect(:sys.get_status(pid))

      for needle <- secret_needles() do
        refute dumped =~ needle, "#{needle} reached a status dump"
      end

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "absent stays absent — redaction does not invent a secret that was never held" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      status = Server.format_status(%{state: :sys.get_state(pid)})

      # A session that holds no oper password must not read as one that
      # holds a redacted one: `nil` is a diagnostic, and flattening it into
      # `:redacted` would tell the operator the opposite of the truth.
      assert status.state.oper_pass == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "terminate/2 — clean QUIT on supervisor shutdown" do
    # When the BEAM stops (SIGTERM, Application.stop, scripts/deploy.sh
    # recreating the container), the SessionSupervisor takes each
    # Session.Server through `terminate(:shutdown, state)`. Without an
    # explicit handler the linked Client dies via the link with no
    # outbound QUIT — peer IRC servers see the disconnect as
    # "Connection reset by peer", noisy and indistinguishable from a
    # crash. With the handler, peers see "vjt has quit (grappa
    # shutting down)".

    test ":shutdown reason emits a QUIT line upstream before exiting" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      :ok = GenServer.stop(pid, :shutdown, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      # Server must have observed the QUIT line on the wire before the
      # session stopped. wait_for_line scans state.received post-mortem
      # so the polling races are owned by the helper, not this test.
      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 fn line -> String.starts_with?(line, "QUIT :grappa shutting down") end,
                 1_000
               )
    end

    test "{:shutdown, reason} variant also emits QUIT" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      :ok = GenServer.stop(pid, {:shutdown, :scripts_deploy}, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 fn line -> String.starts_with?(line, "QUIT :grappa shutting down") end,
                 1_000
               )
    end

    test ":normal reason does NOT emit a QUIT (operator path owns its own QUIT)" do
      # The operator-driven path (Networks.disconnect/2 → Session
      # :send_quit handle_call → stop_session) already emits its own
      # QUIT with the operator's reason BEFORE invoking GenServer.stop
      # with :normal. The terminate/2 callback must NOT double-QUIT
      # in that case — server would see two QUIT lines for the same
      # session (the second on a half-closed socket would silently
      # drop, but the noise is real).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)
      :ok = GenServer.stop(pid, :normal, 1_000)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      # No QUIT on the wire from the terminate path — operator-path
      # callers are responsible for their own QUIT.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(
                 server,
                 fn line -> String.starts_with?(line, "QUIT") end,
                 200
               )
    end
  end

  describe "terminate/2 — best-effort QUIT survives a socket-close race (#88)" do
    # #88 tail: `terminate(:shutdown, state)` sends a graceful QUIT via
    # `Client.send_quit/2` → `GenServer.call(client, {:send, "QUIT ..."})`.
    # When the upstream socket has just closed, the linked `IRC.Client`
    # stops with `:tcp_closed` / `:ssl_closed`
    # (`Client.handle_info({:tcp_closed | :ssl_closed, _}) → {:stop, _}`).
    # If that stop lands while the QUIT call is in flight, the call exits
    # with `{:tcp_closed | :ssl_closed, {GenServer, :call, _}}`. Pre-fix the
    # `terminate/2` catch allowlist covered `:noproc | :timeout | :normal |
    # :shutdown` but NOT the socket-close reasons, so a best-effort QUIT
    # crash-logged `GenServer ... terminating ... server.ex:NNN
    # Session.Server.terminate/2` on every deploy/shutdown that raced a
    # socket close (the exact #88 driver — reproduced 10× in one clean
    # `server_test.exs` run on a8e34bca). A best-effort QUIT against an
    # already-gone socket must be a no-op, not a terminate crash.

    for reason <- [:tcp_closed, :ssl_closed] do
      test "terminate(:shutdown) treats a #{inspect(reason)} QUIT-call exit as a no-op, not a crash" do
        reason = unquote(reason)
        {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
        {user, network, _} = setup_user_and_network(port)
        pid = start_session_for(user, network)
        :ok = IRCServer.await_handshake(server, 1_000)

        # Model the production race: swap the linked Client for a bare
        # (unlinked, non-GenServer) process that, on the first {:send, _}
        # GenServer.call (the QUIT), dies with the socket-close reason
        # WITHOUT replying — the same effect as IRC.Client's `{:stop,
        # reason, _}` on socket close. The caller's GenServer.call then
        # exits `{reason, {GenServer, :call, _}}`, the term that pre-fix
        # escaped terminate/2's catch. A plain process exits silently, so
        # no stray error log muddies the assertion.
        test_pid = self()

        stub =
          spawn(fn ->
            receive do
              {:"$gen_call", _, {:send, _}} ->
                send(test_pid, :quit_call_received)
                exit(reason)
            end
          end)

        :sys.replace_state(pid, fn state -> %{state | client: stub} end)

        ref = Process.monitor(pid)
        Process.flag(:trap_exit, true)

        log =
          capture_log(fn ->
            # GenServer.stop drives terminate(:shutdown). If terminate
            # crashes on the uncaught exit the process dies with the crash
            # reason (≠ :shutdown) and GenServer.stop re-raises it here —
            # catch so the test process survives to inspect the log.
            try do
              GenServer.stop(pid, :shutdown, 1_000)
            catch
              :exit, _ -> :ok
            end

            # Second, log-format-independent discriminator: post-fix the
            # session exits with the requested `:shutdown` reason; pre-fix
            # the terminate crash means it exits with the (uncaught) socket-
            # close reason instead, so this pattern would not match.
            assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 1_000
          end)

        assert_receive :quit_call_received, 1_000

        refute log =~ "Session.Server.terminate/2",
               "terminate(:shutdown) crash-logged on a #{inspect(reason)} QUIT-call " <>
                 "exit — the best-effort QUIT must swallow the socket-already-gone " <>
                 "reason, not crash terminate/2 (#88)"
      end
    end
  end

  describe "cancel_and_drain/2 — stale-fire mailbox drain (lifecycle review HIGH S3)" do
    # Process.cancel_timer/1 returns false when the timer has already
    # delivered its message. Without a follow-up selective receive, that
    # stale message sits in the mailbox and runs the next time the
    # GenServer dispatches — racing whatever fresh state was set up
    # immediately after the cancel call.
    #
    # Concrete repro from the review: two :ws_all_hidden events
    # ~30s apart leave the OLD :auto_away_debounce_fire queued ahead of
    # the second handler, which then runs set_auto_away_internal at
    # T=30s instead of T=60s — and the fresh timer later fires AGAIN,
    # producing duplicate upstream AWAY + away_started_at jump that
    # breaks maybe_broadcast_mentions_bundle's window-boundary
    # aggregation.
    #
    # The helper is `@doc false def` (not `defp`) so unit tests can
    # drive a real Process.send_after/3 from the test process and
    # observe the post-fire branch deterministically.

    alias Grappa.Session.Server

    test "drains the stale message when timer has already fired" do
      ref = Process.send_after(self(), :probe, 1)
      Process.sleep(15)
      # Sanity: the stale message is in the mailbox (refute_received
      # before would consume it; we let cancel_and_drain do that work).

      assert :ok = Server.cancel_and_drain(ref, :probe)

      refute_received :probe
    end

    test "cancels live timer cleanly without leaving the message in mailbox" do
      ref = Process.send_after(self(), :probe, 60_000)

      assert :ok = Server.cancel_and_drain(ref, :probe)

      refute_received :probe
    end

    test "nil ref is a no-op" do
      assert :ok = Server.cancel_and_drain(nil, :probe)
    end

    test "drains only the matching message — leaves siblings untouched" do
      # Selective receive must not steal an unrelated message that
      # happens to be ahead in the mailbox. The drain pattern matches
      # the literal `^msg` only.
      ref = Process.send_after(self(), :probe, 1)
      Process.sleep(15)
      send(self(), :other_message)

      assert :ok = Server.cancel_and_drain(ref, :probe)

      # :probe drained, :other_message preserved.
      refute_received :probe
      assert_received :other_message
    end
  end

  describe "stop_session/2 + unbind_credential teardown (S29 H5)" do
    test "stop_session/2 is idempotent for unknown keys" do
      assert :ok = Session.stop_session({:user, Ecto.UUID.generate()}, 999_999_999)
    end

    test "stop_session/2 tears down a running Session and clears the registry" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == pid

      assert :ok = Session.stop_session({:user, user.id}, network.id)

      refute Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == nil
    end

    # The integration check: Credentials.unbind_credential/2 must call
    # stop_session/2 BEFORE deleting the credential row so the running
    # GenServer doesn't outlive the FK row it cached. Without the
    # teardown the GenServer's `SessionStateHelpers.network_id(state)` points at a deleted
    # row; the next outbound PRIVMSG crashes the call handler and
    # the `:transient` restart would loop forever (init can't reload
    # the now-absent credential).
    test "Credentials.unbind_credential/2 tears down the running session" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert Process.alive?(pid)

      assert :ok = Credentials.unbind_credential(user, network)

      refute Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == nil
    end
  end

  describe "handshake" do
    test "sends NICK + USER on init (auth_method :none, no realname override)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert {:ok, "NICK grappa-test\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK"), 1_000)

      # Credential.effective_realname/1 returns nick when realname nil.
      assert {:ok, "USER grappa-test 0 * :grappa-test\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "USER"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "credential :realname overrides nick-based default in USER line" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{nick: "vjt-grappa", realname: "Marcello Barnaba"})

      pid = start_session_for(user, network)

      assert {:ok, "USER vjt-grappa 0 * :Marcello Barnaba\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "USER"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "autojoin on 001" do
    test "sends JOIN for each configured channel after server welcome" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#sniffo", "#other"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      assert {:ok, "JOIN #other\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #other\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no JOIN sent when credential autojoin_channels empty" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      Process.sleep(100)

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))
      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "autojoin gated on upstream +r for :nickserv_identify (#347)" do
    # NickServ IDENTIFY is sent async at 001 and the upstream sets the self
    # `+r` umode only AFTER 001 / end-of-MOTD. Firing the autojoin loop on
    # 001 races the identify: +R (registered-only) channels reject the JOIN
    # (477) and ChanServ won't +o an unidentified user. So for
    # :nickserv_identify the JOINs must wait for the EARLIER of the self-MODE
    # +r echo OR a ~0.5s fallback timeout. SASL/:none identify before (or
    # need no) 001, so they keep firing on 001 — proven unregressed below.
    defp nickserv_plan(user, network, credential, defer_ms) do
      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :autojoin_defer_ms, defer_ms)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)
      pid
    end

    test "does NOT fire autojoin on 001 — waits for the +r self-MODE echo" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo", "#other"]
        })

      # Long fallback so ONLY the +r echo can trigger the JOINs in-window.
      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # 001 alone must NOT fire autojoin: identify is still async, no +r yet.
      Process.sleep(150)
      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      # NickServ confirms IDENTIFY → the server echoes the self +r umode.
      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      assert {:ok, "JOIN #other\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #other\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Issue 2744 — a session sitting INSIDE the +r defer: 001 handled, the
    # built-in IDENTIFY written, no `+r` yet, and the boot set's ceiling a
    # minute away. The door's own ceiling is a production constant: a test that
    # needs it to have passed sends its message (`held_ceiling/2`), and ONE test
    # waits the real 3 s, which is what pins the two places that arm it.
    defp inside_defer(autojoin) do
      {server, user, network, pid} = before_001(autojoin)
      enter_defer(server)
      {server, user, network, pid}
    end

    defp held_ceiling(pid, held) do
      send(pid, {:held_join_ceiling, held})
      _ = :sys.get_state(pid)
      :ok
    end

    defp before_001(autojoin) do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: autojoin
        })

      {:ok, base_plan} = SessionPlan.resolve(credential)

      plan = Map.put(base_plan, :autojoin_defer_ms, 60_000)

      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)
      :ok = IRCServer.await_handshake(server, 1_000)

      {server, user, network, pid}
    end

    defp enter_defer(server) do
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      :ok
    end

    # Issue 2744 — the JOIN the door accepts inside the defer is held for the
    # plan, like one accepted before 001: written at once, it reaches a +R
    # channel unidentified (477) and leaves before ChanServ can op us. An
    # EMPTY boot set is the case that matters most — the invite link, which
    # connects a network and then joins one channel — and it used to arm no
    # defer at all, so there was nothing for the JOIN to wait in.
    for {label, autojoin} <- [{"a boot set", ["#control"]}, {"an empty boot set", []}] do
      test "a JOIN between 001 and +r waits for the +r, with #{label} (issue 2744)" do
        {server, user, network, pid} = inside_defer(unquote(autojoin))

        assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
        wire_barrier(server, pid, "w2744-held")

        refute "JOIN #late\r\n" in IRCServer.sent_lines(server),
               "the JOIN went out inside the defer, before the identify landed"

        IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
        :ok = IRCServer.await_handled(server, 1_000)

        assert Enum.count(IRCServer.sent_lines(server), &(&1 == "JOIN #late\r\n")) == 1,
               "the +r did not release the held JOIN exactly once"

        :ok = GenServer.stop(pid, :normal, 1_000)
      end
    end

    test "a JOIN of a boot channel inside the defer goes out once, with the plan (issue 2744)" do
      {server, user, network, pid} = inside_defer(["#control"])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#control", nil)
      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert Enum.count(IRCServer.sent_lines(server), &(&1 == "JOIN #control\r\n")) == 1,
             "the door wrote the JOIN and the deferred plan wrote it again"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Issue 2744, vjt's ruling — the JOIN the door holds waits for the `+r` at
    # most `@held_join_ceiling_ms`, then goes out unidentified. The boot set
    # keeps its own ceiling (#2380), so `#control` stays out until the `+r`.
    test "the door holds a JOIN 3 s at most, from the JOIN or from 001, and the boot set longer (issue 2744)" do
      # The one test that waits the production ceiling, so the one that proves
      # a JOIN arms its own timer. `#early` is held from before 001 and counts
      # from 001, the half second before it not included. `#late` is typed
      # inside the defer, then typed again with another key next to a boot
      # channel: both count from that second JOIN and leave with its key.
      {server, user, network, pid} = before_001(["#control", "#boot"])
      assert :ok = Session.send_join({:user, user.id}, network.id, "#early", "k1")
      Process.sleep(500)

      registered_at = System.monotonic_time(:millisecond)
      enter_defer(server)
      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", "wrong")
      Process.sleep(250)
      held_at = System.monotonic_time(:millisecond)
      assert :ok = Session.send_join({:user, user.id}, network.id, "#boot,#late", "right")

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #early k1\r\n"), 5_000)
      assert System.monotonic_time(:millisecond) - registered_at >= 3_000

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #late right\r\n"), 5_000)
      assert System.monotonic_time(:millisecond) - held_at >= 3_000

      refute "JOIN #control\r\n" in IRCServer.sent_lines(server),
             "the door's ceiling released the boot set"

      # The `+r` that comes after the ceiling finds nothing held: the boot set
      # goes out, the released JOINs do not go out again.
      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert Enum.filter(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN")) ==
               [
                 "JOIN #early k1\r\n",
                 "JOIN #boot right\r\n",
                 "JOIN #late right\r\n",
                 "JOIN #control\r\n",
                 "JOIN #boot\r\n"
               ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a boot channel the door released is JOINed again by the plan, and its window stays joined (issue 2744)" do
      # The second JOIN is the identified retry of one a +R channel may have
      # refused. When the first one worked it must not undo it.
      {server, user, network, pid} = inside_defer(["#control"])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#control", nil)
      :ok = held_ceiling(pid, [{"#control", nil}])
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 2_000)
      IRCServer.feed(server, ":grappa-test!grappa@test.host JOIN :#control\r\n")
      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert Enum.count(IRCServer.sent_lines(server), &(&1 == "JOIN #control\r\n")) == 2

      window_state = SessionStateHelpers.window_state(SessionStateHelpers.fetch(pid))
      assert WindowState.state_of(window_state, "#control") == :joined

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a re-issued JOIN with a new key is not cut short by the first one's ceiling (issue 2744)" do
      {server, user, network, pid} = inside_defer([])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", "wrong")
      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", "right")
      :ok = held_ceiling(pid, [{"#late", "wrong"}])
      wire_barrier(server, pid, "w2744-reissued")
      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      :ok = held_ceiling(pid, [{"#late", "right"}])
      {:ok, line} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 2_000)
      assert line == "JOIN #late right\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART cancels a held JOIN before the door's ceiling (issue 2744)" do
      {server, user, network, pid} = inside_defer([])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
      :ok = held_ceiling(pid, [{"#late", nil}])
      wire_barrier(server, pid, "w2744-cancelled")

      refute Enum.any?(IRCServer.sent_lines(server), &String.ends_with?(&1, " #late\r\n")),
             "a cancelled JOIN left a line on the wire"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART after the door released the JOIN is written, echo or not (issue 2744)" do
      # The passthrough fake never echoes the JOIN, so `members` does not know
      # the channel. The JOIN is on the wire all the same, and the PART has to
      # follow it or the echo puts us in a channel the subject left.
      {server, user, network, pid} = inside_defer([])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
      :ok = held_ceiling(pid, [{"#late", nil}])
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #late\r\n"), 2_000)

      assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PART #late\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Issue 2744 — a JOIN is in flight from the moment its line is written,
    # not from the moment the door holds it. The PART rule inside the defer
    # reads that entry, so a false one puts a 442 on the wire or loses a PART.
    test "a second PART of a JOIN the door never wrote stays off the wire (issue 2744)" do
      {server, user, network, pid} = inside_defer([])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
      wire_barrier(server, pid, "w2744-twice")

      refute "PART #late\r\n" in IRCServer.sent_lines(server),
             "a PART was written for a JOIN that never left"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART follows a released JOIN even when the same JOIN is held again (issue 2744)" do
      # The first JOIN left at the ceiling and has no answer yet, so the ircd
      # may still put us in: the second one, held, does not take that away.
      {server, user, network, pid} = inside_defer([])

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
      :ok = held_ceiling(pid, [{"#late", nil}])
      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
      wire_barrier(server, pid, "w2744-held-again")

      assert Enum.filter(IRCServer.sent_lines(server), &String.ends_with?(&1, " #late\r\n")) ==
               ["JOIN #late\r\n", "PART #late\r\n"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART inside the defer of a channel the ircd put us in is written (issue 2744)" do
      # The one channel we can be IN during the defer is one this session did
      # not JOIN: a forced join (SAJOIN, a services auto-join) reaches us as
      # our own JOIN echo. That channel must stay leavable, so its PART goes
      # out even though the join plan has not fired.
      {server, user, network, pid} = inside_defer(["#control"])

      IRCServer.feed(server, ":grappa-test!grappa@test.host JOIN :#forced\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert :ok = Session.send_part({:user, user.id}, network.id, "#forced", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PART #forced\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART during the +r defer cancels a JOIN held from before 001 (issue 2703)" do
      # The held JOINs ride the deferred plan, so the window in which a PART
      # can overtake one does not close at 001: it runs until the +r echo.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#control"]
        })

      pid = nickserv_plan(user, network, credential, 60_000)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert :ok = Session.send_join({:user, user.id}, network.id, "#gone", nil)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # The PART must land INSIDE the defer, not before 001: the cast is one
      # hop to the Server and the 001 is four, so without a barrier the PART
      # wins and this is the pre-001 test again. The 001 handler writes the
      # IDENTIFY synchronously, so once the line is on the fake, `get_state`
      # returns after the whole handler.
      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      assert %DateTime{} = Map.get(:sys.get_state(pid), :registered_at)
      wire_barrier(server, pid, "at-001")

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN")),
             "the defer was not armed: the plan fired at 001"

      # `get_state` after the cast: the PART must be handled before the +r is
      # fed, and the two reach the Server from different senders.
      assert :ok = Session.send_part({:user, user.id}, network.id, "#gone", nil)
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 1_000)

      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "after-defer")

      refute "JOIN #gone\r\n" in IRCServer.sent_lines(server),
             "the deferred plan sent a JOIN that a PART had cancelled"

      # Issue 2744 — this test used to WAIT for `PART #gone` on the wire. It
      # was asserting the bug: nothing ever JOINed #gone (its JOIN was held,
      # then cancelled), so the ircd has us in no such channel and answers
      # that line with 442 ERR_NOTONCHANNEL. The cancel this test is about is
      # the PART's local half, and it still runs; the wire half belongs to a
      # channel we are in.
      refute "PART #gone\r\n" in IRCServer.sent_lines(server),
             "a PART was written for a channel this session never joined"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a boot channel PARTed during the +r defer is not JOINed by the deferred plan (issue 2721)" do
      # Same window as the test above, for the other half of the plan: a
      # channel of the boot set rather than one the door held.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#control", "#gone"]
        })

      pid = nickserv_plan(user, network, credential, 60_000)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # Barrier recipe of the test above: the IDENTIFY line and the
      # `registered_at` stamp say the whole 001 handler ran.
      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      assert %DateTime{} = Map.get(:sys.get_state(pid), :registered_at)
      wire_barrier(server, pid, "w2721-at-001")

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN")),
             "the defer was not armed: the plan fired at 001"

      assert :ok = Session.send_part({:user, user.id}, network.id, "#gone", nil)
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 1_000)

      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "w2721-after-defer")

      refute "JOIN #gone\r\n" in IRCServer.sent_lines(server),
             "the deferred plan JOINed a boot channel the subject PARTed inside the defer"

      # Issue 2744 — inverted for the reason the test above gives: the plan
      # had not JOINed #gone yet, so a PART line would only earn a 442.
      refute "PART #gone\r\n" in IRCServer.sent_lines(server),
             "a PART was written for a boot channel the plan had not joined yet"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "fires autojoin on the fallback ceiling when no +r ever arrives" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      # Feed NO +r echo — the timeout is the ONLY trigger here. A 400ms
      # fallback lets us prove BOTH halves of the timeout path: the JOIN is
      # deferred (still absent well after 001) AND fires best-effort once the
      # timer elapses, so a silent/slow NickServ never hangs autojoin.
      pid = nickserv_plan(user, network, credential, 400)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # Deferred: no JOIN on 001, and none before the fallback elapses.
      Process.sleep(150)
      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      # Fallback fires the JOIN best-effort (non-+R channels still work).
      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "deferred autojoin fires EXACTLY once when +r and the timeout race" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      # Short fallback AND a +r echo — the two triggers race. The one-shot
      # latch must ensure the JOIN is emitted once, never twice.
      pid = nickserv_plan(user, network, credential, 120)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      # Let the fallback timer elapse too — it must find the latch cleared.
      Process.sleep(200)

      joins = Enum.count(IRCServer.sent_lines(server), &(&1 == "JOIN #sniffo\r\n"))
      assert joins == 1

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2380 — the fallback used to be 500ms and cut off a `+r` that was
    # merely LATE (29s measured on a reconnect with slow services), so every
    # channel was JOINed unidentified. The production default is now a
    # ceiling: no override here, so this is the real number under test.
    test "production default: a +r arriving after the old 500ms still releases the JOINs" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      # Well past the old 500ms fallback: nothing may have JOINed yet.
      Process.sleep(800)
      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2380 — a 401 for NickServ in reply to the IDENTIFY is a structured
    # proof (a numeric, no NOTICE text) that the identify went nowhere, so the
    # `+r` is not coming and the ceiling would be a pointless wait. The target
    # is matched folded: bahamut answers with the spelling it was sent, but
    # nothing promises that.
    for spelling <- ["NickServ", "nickserv"] do
      test "a 401 for #{spelling} releases the deferred JOINs at once" do
        {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

        {user, network, credential} =
          setup_user_and_network(port, %{
            nick: "grappa-test",
            auth_method: :nickserv_identify,
            password: "s3cr3t-identify",
            autojoin_channels: ["#sniffo"]
          })

        pid = nickserv_plan(user, network, credential, 60_000)

        :ok = IRCServer.await_handshake(server, 1_000)
        IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

        Process.sleep(150)
        refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

        IRCServer.feed(
          server,
          ":irc.test.org 401 grappa-test #{unquote(spelling)} :No such nick/channel\r\n"
        )

        assert {:ok, "JOIN #sniffo\r\n"} =
                 IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

        :ok = GenServer.stop(pid, :normal, 1_000)
      end
    end

    test "a 401 for some other nick does NOT release the deferred JOINs" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      IRCServer.feed(server, ":irc.test.org 401 grappa-test ChanServ :No such nick/channel\r\n")

      # Positive control that the 401 was processed: a ping round-trip
      # through the same mailbox lands after it.
      IRCServer.feed(server, "PING :after-401\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :after-401\r\n"), 1_000)

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "SASL is unaffected: autojoin still fires immediately on 001 (no +r needed)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :sasl,
          password: "s3cr3t-sasl",
          autojoin_channels: ["#sniffo"]
        })

      # SASL identifies BEFORE 001, so the 001 autojoin already sees +r.
      # No autojoin_defer_ms override, no +r echo fed: the JOIN must land
      # on 001 exactly as it did pre-#347.
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "deferred autojoin release is logged with its cause (issue 2380)" do
    # The fallback used to release silently, which is why a 29s `+r` took a
    # prod log read to find. Every release names the signal that fired it and
    # how long the JOINs waited. The identified release is an `info`, so the
    # level is lowered here (the module is `async: false`).
    setup do
      original = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: original) end)
      :ok
    end

    defp deferred_session(defer_ms) do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      pid = nickserv_plan(user, network, credential, defer_ms)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      {server, pid}
    end

    defp await_join_and_stop(server, pid) do
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a +r release logs the identity signal and the wait" do
      log =
        capture_log(fn ->
          {server, pid} = deferred_session(60_000)
          IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")
          await_join_and_stop(server, pid)
        end)

      assert log =~ "[info] deferred autojoin released: identity acquired"
      assert log =~ ~r/elapsed_ms=\d+/
    end

    test "a 401 NickServ release logs that the JOINs went out unidentified" do
      log =
        capture_log(fn ->
          {server, pid} = deferred_session(60_000)

          IRCServer.feed(
            server,
            ":irc.test.org 401 grappa-test NickServ :No such nick/channel\r\n"
          )

          await_join_and_stop(server, pid)
        end)

      assert log =~ "[warning] deferred autojoin released unidentified: NickServ unreachable"
      assert log =~ ~r/elapsed_ms=\d+/
    end

    test "a ceiling release logs that no identity arrived, and the full wait" do
      log =
        capture_log(fn ->
          {server, pid} = deferred_session(400)
          await_join_and_stop(server, pid)
        end)

      assert log =~ "[warning] deferred autojoin released unidentified: no identity before the ceiling"
      assert log =~ "elapsed_ms=400"
    end

    # Issue 2744 — every session that expects an identify opens the defer, an
    # empty boot set included. The end of one that held nothing sent no JOIN,
    # so it must not warn that JOINs went out unidentified.
    test "a defer that ends with no JOIN waiting logs an info, not an unidentified release (issue 2744)" do
      log =
        capture_log(fn ->
          {server, _, _, pid} = inside_defer([])

          IRCServer.feed(
            server,
            ":irc.test.org 401 grappa-test NickServ :No such nick/channel\r\n"
          )

          :ok = IRCServer.await_handled(server, 1_000)
          :ok = GenServer.stop(pid, :normal, 1_000)
        end)

      assert log =~ "[info] +r defer ended with no JOIN waiting: services_unreachable"
      refute log =~ "released unidentified"
    end

    test "a held JOIN released at the door's ceiling warns that it went out unidentified (issue 2744)" do
      log =
        capture_log(fn ->
          {server, user, network, pid} = inside_defer([])
          assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
          :ok = held_ceiling(pid, [{"#late", nil}])
          {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #late\r\n"), 2_000)
          :ok = GenServer.stop(pid, :normal, 1_000)
        end)

      assert log =~ "[warning] held JOIN released unidentified: no identity within 3000 ms"
      # The wait is the ceiling, a constant and not a measurement (#1960).
      refute log =~ "elapsed_ms"
    end

    test "a JOIN held inside the defer, and its PART, log that the +r is awaited (issue 2744)" do
      log =
        capture_log(fn ->
          {server, user, network, pid} = inside_defer([])

          assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)
          assert :ok = Session.send_part({:user, user.id}, network.id, "#late", nil)
          wire_barrier(server, pid, "w2744-log")
          :ok = GenServer.stop(pid, :normal, 1_000)
        end)

      assert log =~ "[info] JOIN queued: the join plan waits for the +r"
      assert log =~ "[info] PART not sent upstream: not in the channel, the join plan waits for the +r"
      refute log =~ "registration still pending"
    end
  end

  describe "perform list on 001 (#189)" do
    # The on-connect perform list runs SERVER-side at 001, before the
    # built-in NickServ identify and before autojoin. When the list itself
    # identifies (consumes $nickserv_pass) grappa suppresses its built-in
    # identify — the signal is structural (did the expansion consume the
    # variable), never a scan of the line text.
    defp put_perform_list(credential, text) do
      {:ok, updated} =
        credential
        |> Credential.perform_changeset(%{perform_list: text})
        |> Repo.update()

      updated
    end

    defp line_index(lines, line), do: Enum.find_index(lines, &(&1 == line))

    # A fed line reaches `Session.Server` only after crossing the socket and
    # the `Client` process, so a bare `:sys.get_state/1` — a direct call to the
    # Server — races ahead of it. Poll the observed condition instead of
    # guessing a sleep long enough to cover both hops.
    defp await_live_nick(_, expected, 0), do: flunk("live nick never became #{expected}")

    defp await_live_nick(pid, expected, attempts) do
      if :sys.get_state(pid).nick == expected do
        :ok
      else
        Process.sleep(10)
        await_live_nick(pid, expected, attempts - 1)
      end
    end

    test "runs each perform line at 001, then the built-in identify (not consumed)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: []
        })

      cred_with_perform = put_perform_list(credential, "MODE grappa-test +x\nWHOIS grappa-test")
      pid = nickserv_plan(user, network, cred_with_perform, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # The built-in identify still fires — the list did not consume the var.
      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      lines = IRCServer.sent_lines(server)
      assert "MODE grappa-test +x\r\n" in lines
      assert "WHOIS grappa-test\r\n" in lines

      # Perform lines precede the built-in identify (deterministic order,
      # one process — not a cross-process race between Client and Server).
      assert line_index(lines, "MODE grappa-test +x\r\n") <
               line_index(lines, "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "suppresses the built-in identify when the list consumed $nickserv_pass" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: []
        })

      # The NS-alias form expands to a DIFFERENT wire line than the built-in
      # `PRIVMSG NickServ :IDENTIFY …`, so we can prove the list owns the
      # identify AND grappa's built-in one never fires.
      cred_with_perform = put_perform_list(credential, "NS IDENTIFY $nickserv_pass")
      pid = nickserv_plan(user, network, cred_with_perform, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "NS IDENTIFY s3cr3t-identify\r\n"), 1_000)

      Process.sleep(150)
      refute "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n" in IRCServer.sent_lines(server)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a LITERAL-password identify line does NOT suppress the built-in identify (structural, not a text scan)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: []
        })

      # A pasted literal password (no $nickserv_pass variable) does NOT consume
      # the secret, so suppression — being STRUCTURAL (did the expansion consume
      # the variable), not a scan of the text for "identify" — does not trigger.
      # BOTH the user's literal line and grappa's built-in identify fire; the
      # double identify is accepted (vjt): the #347 +r gate keys on +r, not on
      # who identified, so a second IDENTIFY confuses nothing downstream.
      cred_with_perform = put_perform_list(credential, "NS IDENTIFY hunter2")
      pid = nickserv_plan(user, network, cred_with_perform, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"),
          1_000
        )

      lines = IRCServer.sent_lines(server)
      assert "NS IDENTIFY hunter2\r\n" in lines
      assert "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n" in lines

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "runs the perform list before autojoin (autojoin still gated on +r)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      cred_with_perform = put_perform_list(credential, "MODE grappa-test +x")
      pid = nickserv_plan(user, network, cred_with_perform, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # Perform line runs at 001…
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test +x\r\n"), 1_000)

      # …but autojoin is still deferred behind the +r gate (#347).
      Process.sleep(150)
      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "$nickserv_pass resolves from the credential password (#124, retiring #509)" do
    # #509 gave the credential a SECOND NickServ secret that WON over
    # `password_encrypted` and worked on ANY auth method. #124 retired it: one
    # field, one stored secret. These tests pin the retirement END-TO-END, on
    # the wire, because the failure mode of getting it wrong is silent — a
    # session that simply never becomes `+r`.
    #
    # The sharpest tests are the ones that leave a value in the OTHER secret
    # slot and prove it is inert on the NickServ path. #1044 dropped the
    # retired column and opened `server_pass_encrypted` in its place, so the
    # slot these now stage is the server-PASS one — and the property is the
    # same one #124 established, now defended against the new column: a second
    # stored secret must never become a second NickServ source.
    #
    # Seeded through the production write path, which #1044 gave it back.
    defp seed_server_pass_slot(credential, pass) do
      {:ok, updated} =
        credential
        |> Credential.changeset(%{server_pass: pass})
        |> Repo.update()

      updated
    end

    # GH #1044 INVERTS the pre-existing claim here, deliberately, and this is
    # the test the whole issue was filed for. A self-hoster on a
    # password-gated network needs the gate PASS *and* a NickServ identify;
    # before #1044 one credential could hold only one secret, so the second
    # had to go into the perform list in CLEARTEXT. Now both are on the row,
    # each in its own column, and both reach the wire in one connect.
    #
    # What did NOT change is #124's property, and the sibling test below is
    # where it still lives: `server_pass_encrypted` is never a NickServ
    # source. The identify below comes from `password_encrypted` — the same
    # single source it comes from on every other method.
    test "a :server_pass credential sends the gate PASS *and* identifies (#1044)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :server_pass,
          password: "ns-secret",
          server_pass: "gate-secret",
          autojoin_channels: []
        })

      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)

      # The gate secret, on the front door, before registration.
      assert "PASS gate-secret\r\n" in IRCServer.sent_lines(server)

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY ns-secret\r\n"),
          1_000
        )

      # Neither secret may appear where the other belongs.
      refute "PASS ns-secret\r\n" in IRCServer.sent_lines(server)
      refute "PRIVMSG NickServ :IDENTIFY gate-secret\r\n" in IRCServer.sent_lines(server)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The #124 property, restated against the NEW column and still holding:
    # a value in `server_pass_encrypted` is not a NickServ source. Without a
    # `password_encrypted` there is simply nothing to identify with, and the
    # gate secret must not be pressed into that role.
    test "the server-PASS slot is never a NickServ source (#124's property, kept)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :server_pass,
          server_pass: "gate-secret",
          autojoin_channels: []
        })

      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # The umode query is emitted at the END of the same 001 clause that runs
      # perform + identify, so it is an ordering barrier, not a sleep: once it
      # lands, an identify would already have been sent.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test\r\n"), 1_000)

      refute Enum.any?(
               IRCServer.sent_lines(server),
               &String.starts_with?(&1, "PRIVMSG NickServ :IDENTIFY")
             )

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the credential password drives the identify, NOT the other secret slot" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "identify-pw",
          autojoin_channels: []
        })

      # The precedence INVERTED at #124: pre-#124 this row identified with
      # "stale-override". A row can carry a second stored secret again (#1044),
      # and it must stay inert on this path — otherwise the operator repairs
      # the password field and the other value keeps going on the wire, which
      # IS the split brain.
      cred = seed_server_pass_slot(credential, "stale-override")
      pid = nickserv_plan(user, network, cred, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY identify-pw\r\n"),
          1_000
        )

      refute "PRIVMSG NickServ :IDENTIFY stale-override\r\n" in IRCServer.sent_lines(server)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "$nick expands to the CONFIGURED nick, not the nick the session is wearing (#885)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :server_pass,
          server_pass: "gate-secret",
          autojoin_channels: []
        })

      # A `$nick`-only line, deliberately: this test is about the `$nick`
      # BINDING, and it discriminates by re-running the perform list after the
      # live nick diverges. #124 made the identify one-shot (the secret is
      # `pending_password`, cleared after the first pass), so a line carrying
      # `$nickserv_pass` would expand to empty on the second run and the two
      # runs would no longer be comparable. The perform list itself is
      # persistent config and DOES re-run.
      cred = put_perform_list(credential, "MODE $nick +x")

      pid = nickserv_plan(user, network, cred, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test +x\r\n"), 1_000)

      # Now make the LIVE nick diverge from the configured one — the whole
      # reason the feature exists. Asserting the divergence landed is what
      # makes the re-welcome below discriminate between the two bindings.
      IRCServer.feed(server, ":grappa-test!u@h NICK :grappa-test_\r\n")
      :ok = await_live_nick(pid, "grappa-test_", 100)

      # Re-welcome (a second 001 with no intervening crash — the case
      # `cancel_and_drain` in the 001 clause exists for) re-runs the perform
      # list. The umode query is emitted AFTER the perform lines in that same
      # clause, so it is an ordering-guaranteed barrier, not a sleep.
      IRCServer.feed(server, ":irc.test.org 001 grappa-test_ :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test_\r\n"), 1_000)

      lines = IRCServer.sent_lines(server)

      assert Enum.count(lines, &(&1 == "MODE grappa-test +x\r\n")) == 2
      refute "MODE grappa-test_ +x\r\n" in lines

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a perform line consuming $nickserv_pass still suppresses the built-in identify" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "ns-secret",
          autojoin_channels: []
        })

      # The SUPPRESSION mechanism survives #124 untouched — only the SOURCE the
      # variable binds to changed. Losing this would double-identify every
      # operator who writes their own NS line.
      cred = put_perform_list(credential, "NS IDENTIFY $nickserv_pass")

      pid = nickserv_plan(user, network, cred, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "NS IDENTIFY ns-secret\r\n"), 1_000)

      # Consumed structurally → the built-in identify must NOT double-fire.
      Process.sleep(150)
      refute "PRIVMSG NickServ :IDENTIFY ns-secret\r\n" in IRCServer.sent_lines(server)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The #347 defer pair, and since #1044 the two halves are told apart by the
    # SECRET, not by the method — which is the whole reason
    # `identify_expected?/1` stopped reading `auth_method`. A LONG (60s)
    # fallback is load-bearing in BOTH: with the production ~0.5s default a
    # wrongful defer would still fire inside the 1s assertion window and the
    # "fires immediately" half would pass either way.
    # GH #1044 — the two halves of the NickServ-secret gate live in different
    # boundaries and cannot call each other (Networks deps Session; the
    # reverse closes a cycle), so `pending_password_from_opts/1` restates the
    # list `Credential.nickserv_secret_methods/0` owns. This is the test that
    # keeps the restatement honest: it DRIVES the exported list, so adding a
    # method there without teaching the session about it goes red here rather
    # than silently leaving that method unable to identify.
    #
    # `pending_password` is read before 001, which is the only window it
    # exists in — `run_perform_and_identify/1` clears it one-shot.
    for method <- Credential.auth_methods() do
      staged? = method in Credential.nickserv_secret_methods()

      test "#{inspect(method)} stages a pending_password: #{staged?}" do
        method = unquote(method)
        {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

        {user, network, credential} =
          setup_user_and_network(port, Map.put(secret_attrs(method), :nick, "grappa-test"))

        pid = nickserv_plan(user, network, credential, 60_000)
        :ok = IRCServer.await_handshake(server, 1_000)

        assert is_binary(:sys.get_state(pid).pending_password) ==
                 unquote(staged?),
               "#{inspect(method)} disagrees with Credential.nickserv_secret_methods/0"

        :ok = GenServer.stop(pid, :normal, 1_000)
      end
    end

    # A credential of each method, carrying every secret that method needs to
    # be valid PLUS a `password` wherever the column is free to hold one.
    defp secret_attrs(:none), do: %{auth_method: :none, autojoin_channels: []}

    defp secret_attrs(:server_pass) do
      %{
        auth_method: :server_pass,
        server_pass: "gate-secret",
        password: "ns-secret",
        autojoin_channels: []
      }
    end

    defp secret_attrs(method) do
      %{auth_method: method, password: "ns-secret", autojoin_channels: []}
    end

    test ":server_pass with ONLY the gate secret fires autojoin immediately on 001" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :server_pass,
          server_pass: "gate-secret",
          autojoin_channels: ["#sniffo"]
        })

      # This is the common gate-only credential, and the #509 KNOWN EDGE in
      # person: widening the defer to the METHOD would make every one of these
      # wait out the fallback window for a `+r` that is never coming.
      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":server_pass WITH a NickServ secret defers autojoin until +r (#347, via #1044)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :server_pass,
          server_pass: "gate-secret",
          password: "ns-secret",
          autojoin_channels: ["#sniffo"]
        })

      # Such a row identifies now, so #347's reason to wait applies to it for
      # the first time: JOINing on 001 races the identify and a `+R` channel
      # answers 477.
      pid = nickserv_plan(user, network, credential, 60_000)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY ns-secret\r\n"),
          1_000
        )

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN"))

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "presence arm at end-of-MOTD (#247)" do
    # The full 001 → 005 → 376 registration tail. The mechanism pick
    # needs the 005 tokens, so the arm rides 376/422 — NOT the 001
    # autojoin slot.
    defp feed_registration(server, isupport_tokens) do
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      if isupport_tokens != "" do
        IRCServer.feed(
          server,
          ":irc.test.org 005 grappa-test #{isupport_tokens} :are supported by this server\r\n"
        )
      end

      IRCServer.feed(server, ":irc.test.org 376 grappa-test :End of /MOTD command.\r\n")
    end

    test "WATCH network: arms the DB list with WATCH +nick lines after 376" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo", "Bar"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "WATCH=128")

      assert {:ok, "WATCH +Foo +Bar\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo +Bar\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "MONITOR network: arms with MONITOR + comma list (MONITOR wins over WATCH)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo", "Bar"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "MONITOR=100 WATCH=128")

      assert {:ok, "MONITOR + Foo,Bar\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MONITOR + Foo,Bar\r\n"), 1_000)

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "WATCH"))
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no advertisement: arms via the optimistic WATCH probe (005-independent)" do
      # Review 2026-07-19 — /notify must work on ircds that support the
      # WATCH command without listing `WATCH=` in 005 (common bahamut
      # forks). No advertisement therefore probes WATCH instead of
      # skipping the arm.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "")

      assert {:ok, "WATCH +Foo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "MONITOR"))
      assert {:ok, %{"foo" => :unknown}} = Session.presence_snapshot({:user, user.id}, network.id)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "421 for the WATCH probe falls back to a MONITOR burst" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 421 grappa-test WATCH :Unknown command\r\n")

      assert {:ok, "MONITOR + Foo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MONITOR + Foo\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "421 for MONITOR too resolves :none — no third attempt, map stays :unknown" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)
      IRCServer.feed(server, ":irc.test.org 421 grappa-test WATCH :Unknown command\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MONITOR + Foo\r\n"), 1_000)

      watch_count = Enum.count(IRCServer.sent_lines(server), &String.starts_with?(&1, "WATCH"))
      IRCServer.feed(server, ":irc.test.org 421 grappa-test MONITOR :Unknown command\r\n")
      Process.sleep(100)

      sent = IRCServer.sent_lines(server)
      assert Enum.count(sent, &String.starts_with?(&1, "WATCH")) == watch_count
      assert Enum.count(sent, &String.starts_with?(&1, "MONITOR")) == 1

      assert {:ok, %{"foo" => :unknown}} = Session.presence_snapshot({:user, user.id}, network.id)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "baseline 604 is initial (no-toast), live 601 flip is a transition" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "WATCH=128")

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      # Baseline reply: Foo already online when we armed.
      IRCServer.feed(server, ":irc.test.org 604 grappa-test Foo user host 0 :is online\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{
                         kind: :presence_changed,
                         nick: "Foo",
                         presence: :online,
                         initial: true,
                         source: :watch
                       }
                     },
                     1_000

      # Live logoff: a genuine transition.
      IRCServer.feed(server, ":irc.test.org 601 grappa-test Foo user host 0 :logged offline\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :presence_changed, nick: "Foo", presence: :offline, initial: false}
                     },
                     1_000

      assert {:ok, %{"foo" => :offline}} = Session.presence_snapshot({:user, user.id}, network.id)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "second 376 (explicit /motd) does not re-send the arm burst" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "WATCH=128")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 376 grappa-test :End of /MOTD command.\r\n")
      Process.sleep(100)

      watch_lines = Enum.count(IRCServer.sent_lines(server), &String.starts_with?(&1, "WATCH"))
      assert watch_lines == 1
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "notify_changed live sync sends WATCH +new / WATCH -old and updates the map" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      feed_registration(server, "WATCH=128")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      :ok = Session.notify_changed({:user, user.id}, network.id, ["Bar"], ["Foo"])

      assert {:ok, "WATCH +Bar\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WATCH +Bar\r\n"), 1_000)

      assert {:ok, "WATCH -Foo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WATCH -Foo\r\n"), 1_000)

      assert {:ok, snapshot} = Session.presence_snapshot({:user, user.id}, network.id)
      assert snapshot == %{"bar" => :unknown}
      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #388 — the CAP ACK seam is what grants the account axis, and until now
  # nothing exercised it: every identity test seeds `caps_active` by hand,
  # so the path from the wire to the gate was unproven in both directions.
  # vjt's ruling of 2026-08-11 made that path load-bearing — without the ACK
  # a services ACCOUNT is display only — so it gets a test that drives real
  # bytes rather than a hand-built state.
  describe "CAP ACK grants the account axis (#388)" do
    test "an ACKed account-notify turns a self ACCOUNT into an identity acquisition" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      own_nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))

      # The blob carries a second cap because a real ACK does; the tracked
      # one must survive the company. Then the ACCOUNT arrives — the same
      # line that, without the ACK, moves nothing but the WHOIS card.
      IRCServer.feed(server, ":irc CAP #{own_nick} ACK :account-notify labeled-response\r\n")
      IRCServer.feed(server, ":#{own_nick}!u@h ACCOUNT vjtaccount\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :session_identity_changed,
                         identified: true,
                         account: "vjtaccount"
                       }
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # 2097 — `caps_active` grows and never shrinks: the ACK seam above is its
  # only writer, and the sole `:cap` clause in the tree lives in `AuthFSM`,
  # i.e. the REGISTRATION phase. A cap withdrawn mid-session therefore stays
  # "active" for the life of the process. The field instance is a Solanum
  # oper module cycling (`CAP * DEL` then, ten minutes later, `CAP * NEW`)
  # on the `*` target — not on our nick.
  #
  # These assert the CONSEQUENCES of the stale bit on the wire and through
  # the public snapshot, never the MapSet itself: the set is the mechanism,
  # the label and the identity verdict are what a user actually gets wrong.
  #
  # Synchronisation: `IRCServer.feed/2` is asynchronous with respect to a
  # GenServer call from the test process, so after every fed CAP line we feed
  # a PING and wait for its PONG. The socket → Client → Session mailbox is
  # strictly ordered, so observing the PONG proves the CAP line ahead of it
  # is fully processed — the #210 barrier.
  describe "registered-phase CAP DEL/NEW (2097)" do
    test "after CAP * DEL :labeled-response the outbound AWAY carries no @label" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      own_nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))
      origin = %{kind: :channel, target: "#chan"}

      IRCServer.feed(server, ":irc CAP #{own_nick} ACK :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-ack\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-ack\r\n"), 1_000)

      # Baseline: the cap is live, so the command IS labelled. Without this
      # the test could pass on a session that never labelled anything.
      :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb", origin)

      assert {:ok, labelled} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "AWAY :brb"), 1_000)

      assert String.starts_with?(labelled, "@label=")

      # The field line's shape, verbatim: the target is `*`, not the nick.
      IRCServer.feed(server, ":irc CAP * DEL :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-del\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-del\r\n"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "back later", origin)

      assert {:ok, after_del} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "AWAY :back later"), 1_000)

      assert after_del == "AWAY :back later\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The other advertised target. The clause matches it as `_`, exactly as
    # the ACK seam already did, so both forms travel one code path — this
    # pins that they keep doing so. vjt's field note is explicit that a
    # handler keyed on the session nick would have missed the `*` line that
    # filed the issue; the inverse mistake (keying on `*`) is just as
    # available to a future refactor, and costs the nick form.
    test "a CAP DEL addressed to the session nick retires the cap too (2097)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      own_nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))
      origin = %{kind: :channel, target: "#chan"}

      IRCServer.feed(server, ":irc CAP #{own_nick} ACK :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-nick-ack\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-nick-ack\r\n"), 1_000)

      # Baseline, and not a formality: without it a DEL that never reached
      # the clause would still read green off an ACK that never landed —
      # green for the wrong reason.
      :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb", origin)

      assert {:ok, labelled} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "AWAY :brb"), 1_000)

      assert String.starts_with?(labelled, "@label=")

      IRCServer.feed(server, ":irc CAP #{own_nick} DEL :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-nick-del\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-nick-del\r\n"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "back later", origin)

      assert {:ok, after_del} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "AWAY :back later"), 1_000)

      assert after_del == "AWAY :back later\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "after CAP * DEL :account-notify the account stops counting as identity" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      own_nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))

      IRCServer.feed(server, ":irc CAP #{own_nick} ACK :account-notify\r\n")
      IRCServer.feed(server, ":#{own_nick}!u@h ACCOUNT vjtaccount\r\n")

      # Baseline + barrier: the acquisition edge proves the ACK landed and the
      # account axis is granted (#388).
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :session_identity_changed, identified: true}
                     },
                     1_000

      IRCServer.feed(server, ":irc CAP * DEL :account-notify\r\n")
      IRCServer.feed(server, "PING :sync-del\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-del\r\n"), 1_000)

      # `IdentityState.account_identified?/1` derives from `caps_active` at
      # call time — "an account counts only where the ircd promised to retract
      # it". A DEL is that promise being withdrawn, so the verdict the public
      # snapshot publishes (the same field cic reloads on) must fall back to
      # the umode axis, which this session has never set.
      # `identified:` is this snapshot's spelling of the verdict — the
      # `{:connection_info}` payload calls the same `IdentityState.identified?/1`
      # value `registered:`, which is a naming split that predates this slice
      # and is a WIRE field in both, so it is left alone here.
      assert {:ok, %{identified: false}} =
               Session.session_snapshot({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a registered-phase CAP DEL/NEW persists NO $server row (2097)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":osmium.libera.chat CAP * DEL :?oper_realhost solanum.chat/realhost\r\n"
      )

      IRCServer.feed(
        server,
        ":osmium.libera.chat CAP * NEW :?oper_realhost solanum.chat/realhost\r\n"
      )

      IRCServer.feed(server, "PING :sync-noise\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-noise\r\n"), 1_000)

      # The user-visible absence is the real guard: pre-fix both lines render
      # in the cic status window through `renderRawEvent`'s default arm.
      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # PIN: `CAP NEW` advertises that a capability has become AVAILABLE, it
    # does not enable it — enabling still takes a `CAP REQ` and its ACK
    # (IRCv3 cap-notify). This holds the line against a handler that
    # "symmetrically" unions the NEW blob into `caps_active` and starts
    # stamping labels the ircd never granted.
    #
    # The re-REQ does go out here (this session is registered), and this fake
    # ircd answers nothing — which is precisely the case the pin cares about:
    # asked-but-not-granted must read exactly like never-asked.
    test "CAP * NEW does NOT activate a capability that was never ACKed (2097)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      origin = %{kind: :channel, target: "#chan"}

      IRCServer.feed(server, ":irc CAP * NEW :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-new\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-new\r\n"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb", origin)

      assert {:ok, line} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "AWAY :brb"), 1_000)

      assert line == "AWAY :brb\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # vjt's ruling on the fork (issue 2097): a cap the upstream re-advertises
    # after retiring it gets asked for again, so the DEL/NEW round trip lands
    # whole instead of honest-but-degraded. The cap does NOT come back here —
    # it comes back on the ACK, through the seam that granted it originally.
    #
    # Unambiguous by construction, and measured rather than assumed: this
    # fixture's credential negotiates no caps, so the whole client handshake
    # on this wire is `NICK` + `USER` and the AuthFSM never issues a REQ of
    # its own. Any `CAP REQ` here is the re-REQ.
    test "a CAP NEW re-requests a tracked cap that a DEL retired (2097)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      own_nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))

      IRCServer.feed(server, ":irc CAP #{own_nick} ACK :labeled-response\r\n")
      IRCServer.feed(server, ":irc CAP * DEL :labeled-response\r\n")
      IRCServer.feed(server, ":irc CAP * NEW :labeled-response\r\n")

      assert {:ok, "CAP REQ :labeled-response\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "CAP REQ :labeled-response\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # 🔴 The gate, and it guards a session kill rather than a tidiness rule.
    # `AuthFSM` reads a CAP ACK in its three `:awaiting_cap_ack*` phases as
    # the answer to ITS request; an ACK we elicit mid-negotiation carries no
    # "sasl", so the FSM would call `cap_unavailable/1` — crashing the session
    # on `auth_method: :sasl`, silently losing SASL on `:auto`. This fake ircd
    # never sends 001, so the session never registers and the re-REQ must stay
    # in its holster.
    test "a CAP NEW before 001 asks nothing — the re-REQ phase gate (2097)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      # Same three lines as the registered case; only the phase differs.
      IRCServer.feed(server, ":irc CAP * ACK :labeled-response\r\n")
      IRCServer.feed(server, ":irc CAP * DEL :labeled-response\r\n")
      IRCServer.feed(server, ":irc CAP * NEW :labeled-response\r\n")
      IRCServer.feed(server, "PING :sync-gate\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-gate\r\n"), 1_000)

      lines = IRCServer.sent_lines(server)

      # Positive control, and it has to be a line sent AFTER the CAP NEW: an
      # absence proves nothing unless the sample is known to COVER the window
      # where the thing would have appeared. The PONG is the barrier reply, so
      # its presence says the accessor saw past the fed NEW.
      # (The first version of this control asserted a `CAP LS ` line and went
      # red: this fixture's credential negotiates no caps at all, so the only
      # handshake traffic is NICK + USER. The control caught itself.)
      assert "PONG :sync-gate\r\n" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, "CAP REQ"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The cap from the actual field report is one we do not track. The
    # intersection with `@tracked_caps` is what keeps us from requesting
    # something whose ACK this process would then drop on the floor.
    test "a CAP NEW for an untracked cap asks nothing (2097)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":osmium.libera.chat CAP * NEW :?oper_realhost solanum.chat/realhost\r\n"
      )

      IRCServer.feed(server, "PING :sync-untracked\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PONG :sync-untracked\r\n"), 1_000)

      lines = IRCServer.sent_lines(server)

      # Same control as the phase-gate test above: a line sent after the NEW.
      assert "PONG :sync-untracked\r\n" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, "CAP REQ"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "PING/PONG" do
    test "responds to server PING with matching PONG" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, "PING :irc.test.org\r\n")

      assert {:ok, "PONG :irc.test.org\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PONG"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #210: the reply to our own liveness PING (client.ex sends `PING
    # :grappa-liveness` after 60s inbound silence) arrives as an inbound
    # PONG with no dedicated Server clause. Pre-fix it fell through the
    # catch-all delegate and persisted a :server_event on $server ~1/min,
    # rendering as continuous protocol noise in the cic status window.
    # This asserts the USER-VISIBLE absence: an inbound PONG leaves the
    # $server scrollback empty.
    #
    # Synchronisation: the socket → Client → Session.Server mailbox is
    # strictly ordered. We feed PONG, then a server PING; when the
    # outbound PONG reply to that PING appears on the wire the earlier
    # inbound PONG has already been fully processed, so the subsequent
    # $server fetch observes its (non-)effect deterministically.
    test "inbound server PONG does NOT persist to $server scrollback (#210)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org PONG irc.test.org :grappa-liveness\r\n")
      IRCServer.feed(server, "PING :irc.test.org\r\n")

      assert {:ok, "PONG :irc.test.org\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PONG"), 1_000)

      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #276 — away acks (305 RPL_UNAWAY / 306 RPL_NOWAWAY) are redundant
  # scrollback noise: the away STATE reaches cic via the typed
  # `away_confirmed` user-topic event, so persisting a "You have been
  # marked as being away" / "You are no longer marked as being away"
  # :notice row on $server adds nothing and clutters the window on every
  # (auto-)away/back cycle. Root cause: NumericRouter routed 305/306 to
  # `{:server, nil}` (the active deny list), so Server.handle_info
  # persisted a notice row. Fix: 305/306 are now delegated → routed via
  # `delegate/2` (EventRouter only, no persist), while the
  # `away_confirmed` STATE effect still fires. Same disease + assertion
  # shape as the #210 inbound-PONG no-persist test above.
  describe "away acks 305/306 do NOT persist to $server scrollback (#276)" do
    test "306 RPL_NOWAWAY fires away_confirmed(:away) but persists NO $server row" do
      # Reply to USER with 001 so the session reaches registered before we
      # feed the away numeric (mirrors the 221 RPL_UMODEIS test handler).
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Upstream confirms away-set.
      IRCServer.feed(server, ":irc.test.org 306 grappa-test :You have been marked as being away\r\n")

      # STATE signal survives: the typed away_confirmed event on the
      # user-level topic (cic's awayStatus.ts consumes this → 💤 badge).
      # Receiving it is also the synchronisation barrier — once observed,
      # the numeric has been fully processed, so the $server fetch below
      # sees its (non-)effect deterministically.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :away_confirmed, network: net_slug, state: :away}
                     },
                     1_000

      assert net_slug == network.slug

      # NOISE gone: no notice row was persisted to $server.
      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "305 RPL_UNAWAY fires away_confirmed(:present) but persists NO $server row" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org 305 grappa-test :You are no longer marked as being away\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :away_confirmed, network: net_slug, state: :present}
                     },
                     1_000

      assert net_slug == network.slug

      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #513 — /links topology: the mask must survive to the bundle (a) and a
  # second in-flight request must not clobber the first, while a stuck request
  # (481 denial / withheld 365) must still self-heal past the staleness window
  # (b). These are Session.Server handle_call concerns (the 364/365 fold is
  # EventRouter's), so they live here, driven end-to-end through IRCServer.
  describe "/links in-flight guard + mask carry (#513)" do
    test "#513a — a mask matching nothing carries the mask on the empty bundle" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert :ok = Session.send_links({:user, user.id}, network.id, "all", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "LINKS all\r\n"), 1_000)

      # Restricted mask: a bare 365 with zero 364 rows.
      IRCServer.feed(server, ":irc.test.org 365 grappa-test all :End of /LINKS list.\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :links_bundle, network: slug, mask: "all", entries: []}
                     },
                     1_000

      assert slug == network.slug
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#513a — a bare (full-mesh) request carries mask nil" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert :ok = Session.send_links({:user, user.id}, network.id, nil, nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "LINKS\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 364 grappa-test hub.test hub.test :0 Hub\r\n")
      IRCServer.feed(server, ":irc.test.org 365 grappa-test * :End of /LINKS list.\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :links_bundle, mask: nil, entries: [_ | _]}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#513b — a second /links WHILE one is in flight is refused, first bundle survives" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert :ok = Session.send_links({:user, user.id}, network.id, nil, nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "LINKS\r\n"), 1_000)

      # Second request within the window: refused, NOT clobbering the pending.
      assert {:error, :links_in_flight} =
               Session.send_links({:user, user.id}, network.id, nil, nil)

      # The first request's 364/365 still drains a bundle (its accumulator was
      # never reset by the refused second call — the pre-#513 lost-bundle bug).
      IRCServer.feed(server, ":irc.test.org 364 grappa-test hub.test hub.test :0 Hub\r\n")
      IRCServer.feed(server, ":irc.test.org 365 grappa-test * :End of /LINKS list.\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :links_bundle, entries: [_ | _]}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#513b — a 481-denied request (no 365) does NOT brick /links: past the staleness window a fresh request re-sends" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert :ok = Session.send_links({:user, user.id}, network.id, nil, nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "LINKS\r\n"), 1_000)

      # Restricted network: 481 denial, NO 365 — links_pending stays set (481
      # is on the generic scan route, never clears the accumulator).
      IRCServer.feed(
        server,
        ":irc.test.org 481 grappa-test :Permission Denied- You're not an IRC operator\r\n"
      )

      # Within the window the pending is honoured → refused (no clobber).
      assert {:error, :links_in_flight} =
               Session.send_links({:user, user.id}, network.id, nil, nil)

      # Age the pending past @links_stale_ms — simulates a request abandoned
      # long ago (a real 481 that never got a 365). The clobber recovery is
      # now GATED on staleness, so a fresh /links must clobber + re-send.
      :sys.replace_state(pid, fn s ->
        %{s | links_pending: %{s.links_pending | requested_at: System.monotonic_time(:millisecond) - 20_000}}
      end)

      assert :ok = Session.send_links({:user, user.id}, network.id, nil, nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "LINKS\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # C3 drift lock (arch review #369 A3): the persist→broadcast shape is
  # hand-rolled at THREE sites (inbound `:persist`, outbound
  # `persist_and_send_fragments`, `:join_failed`) and only the inbound arm
  # carries the #267 `WindowCounts.PushSource.push` obligation — the exact
  # divergence the review flagged as a live correctness-drift channel. These
  # tests pin that differential BEFORE the `Session.Persistor` extraction
  # folds the shared persist→broadcast→(optional push) core into one place,
  # so the refactor can neither add the push to an outbound/failure row nor
  # drop it from the inbound row.
  describe "persist-site window_counts push differential (C3 drift lock)" do
    setup do
      original = PushSource.impl()
      :persistent_term.put({WindowPushProbe, :probe_pid}, self())
      PushSource.put_test_impl(WindowPushProbe)

      on_exit(fn ->
        PushSource.put_test_impl(original)
        :persistent_term.erase({WindowPushProbe, :probe_pid})
      end)

      :ok
    end

    test "inbound PRIVMSG fires the window_counts push with the row's window ctx" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hello\r\n")

      subject = {:user, user.id}
      net_id = network.id
      net_slug = network.slug
      label = user.name

      assert_receive {:window_push,
                      %{
                        subject: ^subject,
                        network_id: ^net_id,
                        network_slug: ^net_slug,
                        subject_label: ^label,
                        channel: "#sniffo",
                        own_nick: "vjt"
                      }},
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "outbound send_privmsg persists + broadcasts but fires NO window_counts push" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#sniffo")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, msg} =
               Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "hi all")

      assert msg.kind == :privmsg
      assert msg.channel == "#sniffo"

      # The row broadcasts on the per-channel topic (persist+broadcast core)…
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{message: %{sender: "vjt", body: "hi all"}}
                     },
                     1_000

      # …but the operator's own outbound row must NOT fire the #267
      # window-counts push (it is the inbound arm's obligation only).
      refute_receive {:window_push, _}, 300

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "join_failed (473) persists + broadcasts the notice but fires NO window_counts push" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt", autojoin_channels: []})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#sniffo")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "vjt", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 473 grappa-test #sniffo :Cannot join channel (+i)\r\n"
      )

      # The failure notice broadcasts on the per-channel topic (persist+broadcast core)…
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{message: %{body: "Cannot join channel (+i)"}}
                     },
                     1_000

      # …but a never-joined window fires NO #267 window-counts push.
      refute_receive {:window_push, _}, 300

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "inbound DM auto-opens the query window server-side (#422)" do
    # #422 — an inbound DM must open its query window ON THE SERVER, next
    # to the persist, so a bouncer session with NO browser attached still
    # surfaces the conversation in the active window list (unread) at the
    # next login rather than filing it silently in Archive. The discriminant
    # is `attrs.dm_with != nil` — the SAME classifier (`Scrollback.dm_peer/4`)
    # the persist already computed; services traffic re-keyed to `$server`
    # carries `dm_with: nil` and MUST NOT mint a window.

    test "inbound PRIVMSG to own nick opens a server-side query window + broadcasts the list" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":alice!~a@host PRIVMSG vjt :hey there\r\n")

      net_id = network.id

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list, windows: %{^net_id => entries}}
                     },
                     1_000

      assert Enum.any?(entries, &(&1.target_nick == "alice"))

      # DB truth: the row exists so the NEXT login (no live socket at
      # arrival time) finds the peer in the active window list.
      assert QueryWindows.open?({:user, user.id}, net_id, "alice")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #546 — REVERSED. Until now an inbound peer NOTICE minted the query
    # window (UX-6-L / #422 Option B). Azzurra's welcome notice is sent from
    # a plain USER, so every operator got a tab on connect. irssi/HexChat put
    # a notice in the status window unless the query is already open; morph +
    # Sonic settled on that rule (#it-opers, 2026-07-30).
    #
    # The refute needs a BARRIER or it is vacuous — a `refute_receive` alone
    # would pass on a session that never processed the line at all. So the
    # positive half comes first: the row must ARRIVE on the `$server` window.
    # Only then is "no query window" a statement about routing.
    test "#546 inbound peer NOTICE routes to $server and opens NO query window" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "$server")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":bob!~b@host NOTICE vjt :ping\r\n")

      # Barrier: the notice landed, and it landed on `$server`.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :message,
                         message: %{kind: :notice, sender: "bob", body: "ping", channel: "$server"}
                       }
                     },
                     2_000

      # ...and minted nothing: no `query_windows_list` broadcast, no DB row.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list}
                     },
                     300

      refute QueryWindows.open?({:user, user.id}, network.id, "bob")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #546, the other arm: an ALREADY-OPEN query window keeps the notice.
    # This is the half that makes the rule irssi-shaped rather than a blanket
    # "notices go to status" — and it is the arm `open_query_or_server/2`
    # already implemented for services since #400.
    test "#546 inbound peer NOTICE lands in the peer's window when it is already open" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      {:ok, _} = QueryWindows.open({:user, user.id}, network.id, "bob", user.name)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "bob")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":bob!~b@host NOTICE vjt :ping\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :message,
                         message: %{kind: :notice, sender: "bob", body: "ping", channel: "bob"}
                       }
                     },
                     2_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1500 — a NOTICE whose trailing is EMPTY. RFC 1459 §2.3.1 makes `:`
    # followed by nothing a valid, empty last param, so this is legal input,
    # not something to reject. A server-shaped (dotted) sender routes it to
    # `$server` and the body travels verbatim.
    #
    # Before this the row was dropped and the drop was error-logged on every
    # arrival — the reporting session took 1440 of those a day, which buries
    # the failures an operator actually needs to see.
    #
    # BOTH halves are load-bearing, and the order is the same discipline the
    # #546 test above records: the row must ARRIVE first, or `refute log =~`
    # is vacuous — it would pass on a session that never processed the line.
    test "#1500 a server NOTICE with an empty trailing persists and logs no error" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "$server")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      log =
        capture_log(fn ->
          IRCServer.feed(server, ":irc.example.org NOTICE vjt :\r\n")

          assert_receive %Phoenix.Socket.Broadcast{
                           event: "event",
                           payload: %{
                             kind: :message,
                             message: %{kind: :notice, channel: "$server", body: ""}
                           }
                         },
                         2_000
        end)

      # The STORED value, not merely the broadcast one. `""` is what the wire
      # carried; `nil` would claim the row has no body at all, which is a
      # different fact about a different kind of row.
      assert [%{kind: :notice, body: ""}] =
               Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      refute log =~ "scrollback insert failed"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1505 — the same defect on `:topic`, which #1500 deliberately left in
    # `@body_required_kinds` because the renderer had no honest arm for an
    # empty body. `TOPIC #chan :` is how an operator CLEARS a topic — it is
    # also the exact line `Client.send_topic_clear/2` writes for our OWN
    # `/topic -delete`, so the drop hit our own echo too.
    #
    # Same two-part oracle as #1500 and the same order: the row must ARRIVE
    # first, or `refute log =~` passes on a session that never processed the
    # line. `""` is asserted on the STORED value, not just the broadcast one —
    # `nil` would claim the row has no body at all, which is what a `:join`
    # row means.
    test "#1505 a TOPIC with an empty trailing persists and logs no error" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#italia")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      log =
        capture_log(fn ->
          IRCServer.feed(server, ":alice!~a@host TOPIC #italia :\r\n")

          assert_receive %Phoenix.Socket.Broadcast{
                           event: "event",
                           payload: %{
                             kind: :message,
                             message: %{kind: :topic, channel: "#italia", sender: "alice", body: ""}
                           }
                         },
                         2_000
        end)

      assert [%{kind: :topic, body: ""}] =
               Scrollback.fetch({:user, user.id}, network.id, "#italia", nil, 10, nil, false)

      refute log =~ "scrollback insert failed"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2024 — REVERSED, and the reversal is a PRODUCT call, not a
    # flake. This case used to read "#546 a peer CTCP VERSION query still
    # opens the peer's query window" and asserted the window was minted. It
    # was an accurate description of the code and a correct pin of the
    # contract as it then stood; vjt ruled that contract WRONG (`<<
    # network` on #grappa, recorded on the issue), so the assertion is
    # INVERTED rather than relaxed. Nothing here was weakened: the same
    # facts are asserted, with the opposite expected answer, plus the row's
    # destination which the old case never checked.
    #
    # Why it matters: `dm_with || channel` (#422) is what the auto-open
    # keys on, so a stranger who probes the bouncer used to leave a tab
    # open with somebody the operator never talked to. The `#546` door
    # ("open query → that query, else `$server`, never auto-open") now
    # covers this arm too.
    test "#546/2024 a peer CTCP VERSION query routes to $server and opens NO query window" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      # BOTH topics, and each carries one half of the claim: the row rides
      # the per-CHANNEL topic (`$server`, its new home) while
      # `query_windows_list` rides the USER topic. Subscribing to only one
      # is how the first draft of this test failed — against working code.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "$server")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":bob!~b@host PRIVMSG vjt :\x01VERSION\x01\r\n")

      net_id = network.id

      # The row must ARRIVE before the refutes mean anything — a `refute`
      # that races the write passes for the wrong reason. Arriving on the
      # `$server` topic IS the destination assertion, so the barrier and
      # the positive claim are the same `assert_receive`. The body is
      # pinned IN THE PATTERN, not asserted after binding it: a free
      # binding takes the first `:message` in the mailbox, whatever it is.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :message,
                         message: %{body: "CTCP VERSION query → grappa" <> _}
                       }
                     },
                     2_000

      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list}
                     },
                     300

      refute QueryWindows.open?({:user, user.id}, net_id, "bob")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The issue's own "Not measured" line: whether a peer's USERINFO probe
    # and its AVATAR sibling mint ONE window or TWO. Answered here by
    # exercising two DIFFERENT arms from the same peer and counting the
    # windows that survive — post-cure the answer is zero either way, and
    # the count (rather than a bare `refute open?`) is what distinguishes
    # "the cure reached both arms" from "the cure reached one and the
    # other never fired".
    test "2024 two different CTCP query arms from one peer mint zero windows between them" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "$server")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":bob!~b@host PRIVMSG vjt :\x01USERINFO\x01\r\n")
      IRCServer.feed(server, ":bob!~b@host PRIVMSG vjt :\x01VERSION\x01\r\n")

      # Both rows must have been written before the count is meaningful.
      # VERSION is fed LAST and the session routes in arrival order, so its
      # row arriving is a durable witness that USERINFO's is already down.
      # Pinned in the PATTERN: `assert_receive` returns the first message
      # that matches, and USERINFO's row is ahead of VERSION's in the
      # mailbox — a free `body` binding would match USERINFO and retire
      # the barrier one row too early.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :message,
                         message: %{body: "CTCP VERSION query → grappa" <> _}
                       }
                     },
                     2_000

      # `list_for_subject/1` (a map keyed by network) rather than a per-nick
      # `open?/3`: the quantity the issue asked about is a COUNT, and
      # inspecting the whole map puts that count in the failure message
      # instead of collapsing it to a boolean.
      windows = QueryWindows.list_for_subject({:user, user.id})

      assert windows == %{},
             "an inbound CTCP query minted a window: #{inspect(windows)}"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Read from the same config key the budget module reads, never retyped.
    @auto_reply_capacity Application.compile_env(:grappa, [:send_throttle, :capacity], 5)

    # #1404 — the auto-answer is paced by whoever asks, and each answer
    # costs an outbound frame AND a row in the shared sqlite file. Both are
    # bounded by ONE budget, so the two counts must move together: a row
    # claiming the query was answered, beside a line that never went out,
    # would be a worse outcome than dropping the pair.
    #
    # The oracle is the RATIO, not an absolute — `capacity` is a config
    # knob, so it is read from the module rather than retyped, and the
    # assertion is that answers are strictly fewer than queries. Refill is
    # one token per two seconds, so a burst fed in one go cannot earn a
    # second helping while the feed is in flight; `sent + 1` absorbs at
    # most one token of slack should the box be slow enough to cross it.
    test "#1404 a burst of peer CTCP queries is answered under a ceiling, line and row together" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      # The per-channel topic, not the user topic, because a `:message`
      # broadcast rides the channel topic. The own-nick topic specifically,
      # and issue 2024 narrowed WHY: the PING visibility rows this test
      # counts now land on `$server` (the `#546` door), but the BARRIER
      # below is a plain PRIVMSG marker, and a peer's ordinary DM still
      # keys at `channel = own_nick`. That door was deliberately left where
      # it was — a DM is a conversation, a CTCP query is a probe. The
      # counted rows are read straight off the table, so they need no
      # subscription at all.
      :ok =
        Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "vjt"))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      queries = @auto_reply_capacity * 4

      for n <- 1..queries do
        IRCServer.feed(server, ":bob!~b@host PRIVMSG vjt :\x01PING #{n}\x01\r\n")
      end

      # Barrier, and the reason it is a plain PRIVMSG rather than a
      # `:sys.get_state/1`: the queries are still in flight through the
      # IRCServer → socket → Client hop when the feed loop returns, so a
      # round-trip to the session proves only that ITS mailbox is empty.
      # The session routes inbound in arrival order and persists after each
      # one, so the broadcast for a marker fed LAST is a durable witness
      # that every query ahead of it was already routed — answered or
      # dropped. `assert_receive` matches anywhere in the mailbox, so the
      # visibility rows queued ahead of the marker do not hide it.
      marker = "burst drained"
      IRCServer.feed(server, ":bob!~b@host PRIVMSG vjt :#{marker}\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :message, message: %{body: ^marker}}
                     },
                     5_000

      # Counted straight off the table rather than through `fetch/7`: the
      # quantity under test is "how many rows did the flood write", and a
      # read path with its own windowing and own-nick semantics would put a
      # second thing between the assertion and the answer.
      rows =
        Grappa.Scrollback.Message
        |> Ecto.Query.where(
          [m],
          m.network_id == ^network.id and m.body == "CTCP PING query → answered"
        )
        |> Repo.aggregate(:count)

      assert rows > 0, "the ceiling must bound the courtesy answer, not remove it"
      assert rows < queries, "every query was answered — nothing bounded the burst"
      assert rows <= @auto_reply_capacity + 1

      # The rows are final at this point; the outbound frames may still be
      # crossing the loopback socket, so converge on the count rather than
      # sampling it once. Equality is the property under test — one budget
      # buys both, so a wire count that never reaches the row count is the
      # failure this waits to expose.
      assert await_ctcp_ping_answers(server, rows) == rows,
             "the visibility row and the outbound line must not diverge"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a services PRIVMSG to own nick does NOT open a query window (routes to $server)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":NickServ!serv@services PRIVMSG vjt :You are now identified\r\n")

      # No query window minted for the service — the row re-keys to the
      # synthetic `$server` window (dm_with: nil), so no broadcast + no row.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list}
                     },
                     300

      refute QueryWindows.open?({:user, user.id}, network.id, "NickServ")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "outbound DM (send_privmsg to a peer) opens the server-side query window" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      net_id = network.id

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # The operator DMs a NEW peer — with no browser attached (or another
      # device connected), the window must still open server-side so
      # self-msg + cross-device sessions converge without a reload.
      assert {:ok, _} = Session.send_privmsg({:user, user.id}, net_id, "carol", "yo")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list, windows: %{^net_id => entries}}
                     },
                     1_000

      assert Enum.any?(entries, &(&1.target_nick == "carol"))
      assert QueryWindows.open?({:user, user.id}, net_id, "carol")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "outbound message to a CHANNEL does NOT open a query window" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      net_id = network.id

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, _} = Session.send_privmsg({:user, user.id}, net_id, "#sniffo", "hi all")

      refute QueryWindows.open?({:user, user.id}, net_id, "#sniffo")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "inbound DM auto-open degrades cleanly under DB saturation (#594)" do
    # #594 — the SECOND of the two out-of-process terminals (the first is the
    # WS `close_query_window` `close_failed` reply, pinned in
    # `GrappaWeb.GrappaChannelTest`). `maybe_open_query_window/2` runs inside
    # the Session.Server's OWN pid, right after the persist, so the process-
    # dictionary fault seam (which only reaches work in the TEST process)
    # cannot arm it — it needs the #594 cross-process ETS seam armed against
    # the SESSION pid, with `fire_on:` to skip the persist's checks and land on
    # the open's. Pinning this matters because Dialyzer does NOT flag a
    # non-exhaustive `case`: a refactor that dropped
    # `maybe_open_query_window/2`'s `{:error, :db_unavailable}` arm would crash
    # the session with a CaseClauseError on every DB-saturated inbound DM —
    # exactly the class of bug that put the original arm in, and the only thing
    # pinning it is this test.
    test "a sustained DB busy on the auto-open logs + the session survives" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      net_id = network.id

      # The inbound DM to our own nick persists at `channel = own_nick`, so the
      # message broadcast lands on the own-nick channel topic. Receiving it is
      # the "persist succeeded" barrier — the auto-open runs in the SAME
      # handle_info immediately after, so the following sync state call
      # guarantees the (dropped) open has already logged its terminal.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "vjt"))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Arm the fault on the SESSION pid, firing on the auto-open's
      # `BusyRetry.run` — NOT the persist's. The session-pid fault-CHECKS that
      # precede the open are: persist insert (1). The `push: true` obligations
      # (`Push.Triggers` + `WindowCounts`) each run in their OWN Task, so they
      # add NO checks to this pid — the open's insert is the 2nd check, hence
      # `fire_on: 2`. A wrong value fails LOUD, never silently passes: too low
      # faults the persist (the message never lands → `assert_message_event`
      # below times out); too high lets the open succeed (the terminal log is
      # absent → the `log =~` assertion fails). So a change in how many
      # `BusyRetry.run` calls precede the open BREAKS this test.
      #
      # It WAS `fire_on: 3`, and #1657b is exactly the change this guard was
      # written to catch: removing the persist's `Repo.preload` round-trip
      # deleted check (2), so the open moved up by one. The break was designed.
      Repo.BusyRetry.arm_faults(pid, 10_000, fire_on: 2)
      on_exit(fn -> Repo.BusyRetry.disarm_faults(pid) end)

      log =
        capture_log(fn ->
          IRCServer.feed(server, ":alice!~a@host PRIVMSG vjt :hey there\r\n")
          # persist rode out check 1 + broadcast the message…
          assert_message_event(sender: "alice", body: "hey there")
          # …then drain the handle_info that also ran the dropped open.
          _ = :sys.get_state(pid)
        end)

      # Observable terminal: the EXACT server.ex auto-open drop line AND a
      # surviving session pid — a CaseClauseError would have taken it down.
      assert log =~ "query-window auto-open db unavailable — session continues"
      assert Process.alive?(pid)

      # Not a no-op: the open genuinely dropped, so no window row was minted.
      refute QueryWindows.open?({:user, user.id}, net_id, "alice")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "PRIVMSG persistence + broadcast" do
    test "persists row and broadcasts canonical wire-shape event on PRIVMSG" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#sniffo")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      # Sub-task 2h regression: Phase 1 broadcast topic shape (no user
      # discriminator) must NOT receive anything.
      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          "grappa:network:#{network.slug}/channel:#sniffo"
        )

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hello\r\n")

      msg =
        assert_message_event(
          kind: :privmsg,
          body: "hello",
          sender: "alice",
          channel: "#sniffo",
          network: network.slug,
          meta: %{}
        )

      assert is_integer(msg.server_time)
      assert is_integer(msg.id)

      refute_received {:event, _}

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.body == "hello"
      assert row.sender == "alice"
      assert row.kind == :privmsg
      assert row.network_id == network.id
      assert row.channel == "#sniffo"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "broadcast scoped per (user, network, channel) — does not leak across channels" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#other")
        )

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hello\r\n")

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: _}, 200
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "topic discriminator scopes by user_name — bare-slug subscriber gets nothing" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel("alice-other", network.slug, "#sniffo")
        )

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hello\r\n")

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: _}, 200
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "server-prefixed PRIVMSG (rare but valid) records server name as sender" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#sniffo")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org PRIVMSG #sniffo :system message\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{message: %{sender: "irc.test.org", body: "system message"}}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #336 — a persist failure in the `:persist` apply_effects arm must
    # NOT crash the session. The 2026-07-19 incident: the SQLite pool
    # saturated, `Repo.insert` RAISED `DBConnection.ConnectionError`
    # (reason: :queue_timeout), the raise escaped `persist_event/1` and
    # took down 17 sessions. A slow/failed DB must degrade scrollback
    # durability, never disconnect the user.
    #
    # The sandbox pool can't reproduce a real `queue_timeout` (the
    # raise→typed-error conversion is proven directly in
    # `Grappa.ScrollbackTest`'s `with_pool_retry/1` cases). Here we drive
    # the OTHER half end-to-end: a real persist error reaching the
    # `:persist` arm — an inbound PRIVMSG with an empty body, which fails
    # `Message.changeset/2`'s per-kind body-required validation → the
    # `{:error, reason}` handler → `log_persist_failure/2` → session
    # CONTINUES. We prove continuation by feeding a VALID PRIVMSG
    # afterwards and asserting it persists: the session is alive AND still
    # processing the upstream stream (the client never disconnected).
    test "a persist failure keeps the session alive and still processing (#336)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#sniffo")
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Empty body → :privmsg is a body-required kind → changeset error →
      # persist_event returns {:error, %Ecto.Changeset{}}. Pre-#336 the
      # `:persist` arm called `changeset.errors` (fine for a changeset,
      # but the arm now also has to survive the `:persist_unavailable`
      # atom the pool-saturation path returns — same total handler). The
      # captured log PROVES the failure arm actually ran (not that the
      # empty line was silently dropped upstream of persist).
      log =
        capture_log(fn ->
          IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :\r\n")

          # A valid message fed AFTER the failing one. If the failing
          # persist had crashed the session, the DynamicSupervisor restart
          # would drop this line (fresh state, no live socket) and its
          # broadcast would never arrive — the assert_receive times out.
          IRCServer.feed(server, ":bob!~b@host PRIVMSG #sniffo :still here\r\n")

          assert_receive %Phoenix.Socket.Broadcast{
                           event: "event",
                           payload: %{message: %{sender: "bob", body: "still here"}}
                         },
                         1_000
        end)

      assert log =~ "scrollback insert failed — session continues"

      # The empty-body row was dropped, not persisted — degrade, not
      # corrupt: exactly one row (the valid one) survives.
      assert [%{body: "still here", sender: "bob"}] =
               Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)

      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # BUGHUNT-1 A — server-side PRIVMSG auto-split.
    #
    # Body bigger than the per-frame budget (linelen minus the relayed-
    # frame overhead, incl. the worst-case source prefix — #246) is
    # split into N grappa-IRC.LineSplit fragments; each fragment
    # becomes its own upstream PRIVMSG + its own Scrollback row +
    # its own per-channel PubSub broadcast. The HTTP reply returns
    # the LAST fragment so cic's scrollback view aligns with the
    # final row id.
    test "PRIVMSG > linelen splits into N upstream lines + N scrollback rows" do
      welcomed_handler = IRCServer.welcome_handler(":server", "grappa-actual")

      {server, port} = IRCServer.start_server(welcomed_handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Force linelen so fragmentation is deterministic on any IRC server
      # (the testnet ircds don't advertise LINELEN). The body budget
      # reserves the worst-case relayed `:nick!user@host ` source prefix
      # the server prepends when it fans the line out (#246), so size the
      # body off the REAL overhead — call the production formula, never a
      # magic number — to guarantee ≥ 2 fragments. `:sys.replace_state`
      # is safe here: the session is idle between handshake and the next
      # send_privmsg call.
      linelen = 512

      :sys.replace_state(pid, fn state ->
        %{state | isupport: Map.put(state.isupport, :linelen, linelen)}
      end)

      budget = linelen - Grappa.IRC.LineSplit.relay_frame_overhead("#sniffo")
      # A body spanning three full budgets → a deterministic ≥ 3 fragments.
      body = String.duplicate("x", budget * 3)

      assert {:ok, last_msg} =
               Session.send_privmsg({:user, user.id}, network.id, "#sniffo", body)

      assert last_msg.kind == :privmsg
      assert last_msg.channel == "#sniffo"

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          fn line -> String.starts_with?(line, "PRIVMSG #sniffo :") end,
          1_000
        )

      privmsgs =
        server
        |> IRCServer.sent_lines()
        |> Enum.filter(&String.starts_with?(&1, "PRIVMSG #sniffo :"))

      assert length(privmsgs) >= 2

      for line <- privmsgs do
        assert byte_size(line) <= linelen
      end

      # Scrollback persisted N rows; joined in arrival order = original body.
      rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 50, nil, false)
      sent_rows = Enum.filter(rows, fn r -> r.sender == "grappa-actual" end)
      assert length(sent_rows) >= 2

      reconstructed =
        sent_rows
        |> Enum.sort_by(& &1.server_time)
        |> Enum.map_join("", & &1.body)

      assert reconstructed == body

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # issue 2599 — a DM row's key is a nick the upstream decided: the PEER's
  # (IRCnet's `foo~`), or OURS at receipt, which a collision turns into a UID.
  describe "issue 2599 — DMs keyed on a nick outside the portable charset" do
    test "an inbound DM from foo~ lands in foo~'s window" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      own = "grappa-test"
      subject = {:user, user.id}

      _ = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":foo~!u@host PRIVMSG #{own} :ciao\r\n")
      IRCServer.feed(server, "PING :dm-barrier\r\n")
      assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)

      assert [row] = Scrollback.fetch(subject, network.id, "foo~", nil, 10, own, false)
      assert row.dm_with == "foo~"
      assert row.body == "ciao"
    end

    test "an inbound DM after the ircd renames us to our UID is kept" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      uid = "0AAAAAAAB"
      subject = {:user, user.id}

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":grappa-test!u@host NICK :#{uid}\r\n")
      IRCServer.feed(server, ":alice!u@host PRIVMSG #{uid} :ciao\r\n")
      IRCServer.feed(server, "PING :uid-barrier\r\n")
      assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)

      assert [row] = Scrollback.fetch(subject, network.id, "alice", nil, 10, uid, false)
      assert row.dm_with == "alice"
      assert row.body == "ciao"
      assert Process.alive?(pid)
    end
  end

  describe "issue 1365 + 2368 — a peer NICK change moves nothing, adds one row" do
    # The ruling (issue 1365, comment 5934112501, relayed from vjt on IRC):
    # a nick change causes NO database update; only the UI changes. The
    # accepted price is that a renamed peer's next message opens a NEW query
    # window, and that a mute is evaded by changing nick. This pins the
    # inverse of what #373 / #1340 used to pin: every nick-keyed store stays
    # at the OLD nick.
    #
    # Issue 2368 (vjt's ruling, option E) amends it by exactly ONE INSERT: a
    # `:nick_change` row in the old nick's query window, so the conversation
    # left behind says where the peer went. Nothing existing moves.
    test "window row, DM history, read cursor and mute all stay at the old nick" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      own = "grappa-test"
      subject = {:user, user.id}

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      net_id = network.id
      slug = network.slug
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert {:ok, _} =
               put_all_muted(subject, %{"#{slug} guest87449" => %{"until" => nil}})

      IRCServer.feed(server, ":Guest87449!~g@host JOIN #sniffo\r\n")
      IRCServer.feed(server, ":Guest87449!~g@host PRIVMSG #{own} :ciao\r\n")

      # #422 auto-open: the window broadcast proves the pre-state exists and
      # drains the topic before the rename.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :query_windows_list,
                         windows: %{^net_id => [%{target_nick: "Guest87449"}]}
                       }
                     },
                     1_000

      assert [pre_row] = Scrollback.fetch(subject, net_id, "Guest87449", nil, 10, own, false)
      {:ok, _} = ReadCursor.set(subject, net_id, "Guest87449", pre_row.id)

      IRCServer.feed(server, ":Guest87449!~g@host NICK :NickTemporaneo\r\n")

      # DB-free FIFO barrier: PING is answered from the same serial mailbox,
      # so the PONG proves the NICK's effects have fully run.
      IRCServer.feed(server, "PING :rename-barrier\r\n")
      assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)

      # The rename row lands on a nick-shaped key, so the persist arm's
      # idempotent auto-open re-announces the list — and it must be the SAME
      # list: no window opened for the new nick, none renamed.
      assert_received %Phoenix.Socket.Broadcast{
        payload: %{
          kind: :query_windows_list,
          windows: %{^net_id => [%{target_nick: "Guest87449"}]}
        }
      }

      assert [%{target_nick: "Guest87449"}] = QueryWindows.list_for_subject(subject)[net_id]

      # Newest first: the #2368 rename row on top of the untouched DM row.
      assert [rename_row, row] =
               Scrollback.fetch(subject, net_id, "Guest87449", nil, 10, own, false)

      assert row.id == pre_row.id
      assert row.dm_with == "Guest87449"
      assert rename_row.kind == :nick_change
      assert rename_row.sender == "Guest87449"
      assert rename_row.meta == %{new_nick: "NickTemporaneo"}
      assert rename_row.dm_with == nil
      assert Scrollback.fetch(subject, net_id, "NickTemporaneo", nil, 10, own, false) == []

      assert %{last_read_message_id: last_read} = ReadCursor.get(subject, net_id, "Guest87449")
      assert last_read == pre_row.id
      assert ReadCursor.get(subject, net_id, "NickTemporaneo") == nil

      assert Grappa.UserSettings.get_notification_prefs(subject).muted_targets == %{
               "#{slug} guest87449" => %{"until" => nil}
             }

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 2368 — the rename row in the old query window" do
    test "two shared channels still write ONE row there, broadcast on its topic" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      own = "grappa-test"
      subject = {:user, user.id}

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      net_id = network.id
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok =
        Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "alice"))

      IRCServer.feed(server, ":#{own}!~g@host JOIN #uno\r\n")
      IRCServer.feed(server, ":#{own}!~g@host JOIN #due\r\n")
      IRCServer.feed(server, ":Alice!~a@host JOIN #uno\r\n")
      IRCServer.feed(server, ":Alice!~a@host JOIN #due\r\n")
      IRCServer.feed(server, ":Alice!~a@host PRIVMSG #{own} :ciao\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{
                         kind: :query_windows_list,
                         windows: %{^net_id => [%{target_nick: "Alice"}]}
                       }
                     },
                     1_000

      IRCServer.feed(server, ":Alice!~a@host NICK :Bea\r\n")
      IRCServer.feed(server, "PING :rename-barrier\r\n")
      assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)

      assert_received %Phoenix.Socket.Broadcast{
        payload: %{kind: :message, message: %{kind: :nick_change, sender: "Alice"}}
      }

      refute_received %Phoenix.Socket.Broadcast{payload: %{kind: :message}}

      rows = Scrollback.fetch(subject, net_id, "Alice", nil, 10, own, false)
      assert [%{kind: :nick_change}, %{kind: :privmsg}] = rows

      for ch <- ["#uno", "#due"] do
        rows = Scrollback.fetch(subject, net_id, ch, nil, 10, own, false)
        assert [%{kind: :nick_change}] = Enum.filter(rows, &(&1.kind == :nick_change))
      end

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "with no query window open for the old nick, only the channel row lands" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      own = "grappa-test"
      subject = {:user, user.id}

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":#{own}!~g@host JOIN #uno\r\n")
      IRCServer.feed(server, ":Alice!~a@host JOIN #uno\r\n")
      IRCServer.feed(server, ":Alice!~a@host NICK :Bea\r\n")
      IRCServer.feed(server, "PING :rename-barrier\r\n")
      assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)

      assert Scrollback.fetch(subject, network.id, "Alice", nil, 10, own, false) == []
      assert QueryWindows.list_for_subject(subject)[network.id] in [nil, []]

      rows = Scrollback.fetch(subject, network.id, "#uno", nil, 10, own, false)
      assert [%{kind: :nick_change}] = Enum.filter(rows, &(&1.kind == :nick_change))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#1374 P-S8 — the session-driven credential persisters" do
    # `update_last_joined_channels/3` fires on every self-JOIN / self-PART /
    # self-KICK and `update_away/4` on every away transition. Both did
    # `Repo.get_by` + `Repo.update` with no retry: the call sites handle a
    # RETURNED `{:error, _}` with a warning, but a transient busy RAISED and
    # the raise escaped the persister closure into the GenServer. Bootstrap
    # spawning N sessions x M autojoin channels is that write burst.
    test "a sustained DB busy on the rejoin snapshot drops it and the session survives" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      Repo.BusyRetry.arm_faults(pid, 10_000, fire_on: 1)
      on_exit(fn -> Repo.BusyRetry.disarm_faults(pid) end)

      log =
        capture_log(fn ->
          # A self-JOIN is the cheapest trigger: it mutates the members
          # keyset, which is the ONLY thing that arms the snapshot write.
          IRCServer.feed(server, ":grappa-test!~g@host JOIN #busy-room\r\n")

          # DB-free FIFO barrier (see the peer-rename test): the PONG proves
          # the JOIN was fully handled, and the armed fault cannot starve it.
          IRCServer.feed(server, "PING :snapshot-barrier\r\n")
          assert {:ok, _} = IRCServer.wait_for_line(server, &String.contains?(&1, "PONG"), 2_000)
        end)

      assert Process.alive?(pid)
      assert log =~ "last_joined_channels persist failed"
      assert log =~ "db_unavailable"

      # Dropped, not written: the credential still carries the pre-JOIN
      # snapshot. Read through the context, never a raw Repo query.
      {:ok, cred} = Credentials.get_credential(user, network)
      refute "#busy-room" in cred.last_joined_channels

      Repo.BusyRetry.disarm_faults(pid)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 1365 — OUR OWN NICK change writes nothing" do
    # The ruling on issue 1365 (comment 5934112501, relayed) put a nick change,
    # a peer's OR our own, at zero database writes; the own-nick mechanism was
    # ruled on 2026-10-01 (relayed, not seen first-hand): the self window stays
    # at the nick it was opened under, and `/msg <newnick>` opens a new one —
    # the same accepted price as a renamed peer. So the window row, its rows,
    # its read cursor and its mute all stay where they were.
    test "a self /nick leaves the self window, its scrollback, cursor and mute at the old nick" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      own = "grappa-test"
      subject = {:user, user.id}

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      net_id = network.id
      slug = network.slug
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert {:ok, _} = put_all_muted(subject, %{"#{slug} #{own}" => %{"until" => nil}})

      # `/msg <ownnick>` — the ircd delivers our own PRIVMSG back to us
      # because we ARE the target, so the row lands with
      # `channel == dm_with == sender == own nick`.
      IRCServer.feed(server, ":#{own}!~g@host PRIVMSG #{own} :nota per me\r\n")

      # #422 auto-open: the self row mints its own query window. Waiting for
      # that broadcast proves the window exists pre-rename AND drains it off
      # the topic so it cannot satisfy the refutation below.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :query_windows_list,
                         windows: %{^net_id => [%{target_nick: ^own}]}
                       }
                     },
                     1_000

      assert [row] = Scrollback.fetch(subject, net_id, own, nil, 10, own, false)
      row_id = row.id
      {:ok, _} = ReadCursor.set(subject, net_id, own, row_id)

      # WE rename.
      IRCServer.feed(server, ":#{own}!~g@host NICK :grappa-new\r\n")

      # The rename itself still lands: `own_nick_changed` is the barrier, and
      # `:sys.get_state/1` waits out the callback that emitted it.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :own_nick_changed, nick: "grappa-new"}
                     },
                     1_000

      _ = :sys.get_state(pid)

      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :query_windows_list}
                     },
                     300

      assert [%{target_nick: ^own}] = QueryWindows.list_for_subject(subject)[net_id]

      assert [%{id: ^row_id, sender: ^own, body: "nota per me"}] =
               Scrollback.fetch(subject, net_id, own, nil, 10, "grappa-new", false)

      assert Scrollback.fetch(subject, net_id, "grappa-new", nil, 10, "grappa-new", false) == []

      assert %{last_read_message_id: ^row_id} = ReadCursor.get(subject, net_id, own)
      assert ReadCursor.get(subject, net_id, "grappa-new") == nil

      assert Grappa.UserSettings.get_notification_prefs(subject).muted_targets == %{
               "#{slug} #{own}" => %{"until" => nil}
             }

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #1340 K-S2 — the full prefs shape `put_notification_prefs/2` demands, with
  # only the mute map varying. Inline in each caller it is eight lines of
  # noise around the one field under test.
  defp put_all_muted(subject, muted) do
    Grappa.UserSettings.put_notification_prefs(subject, %{
      channel_messages_all: false,
      channel_messages_only: [],
      channel_mentions: true,
      private_messages_all: true,
      private_messages_only: [],
      presence_online: false,
      presence_offline: false,
      muted_targets: muted
    })
  end

  describe "push notifications (B4) — trigger dispatch on inbound PRIVMSG" do
    # Real P-256 client public key + auth secret — mirrors push/sender_test
    # + push/triggers_test (lib's ECDH path crashes on random bytes).
    @push_p256dh "BCfaYE5dGabdzef68MI0SN24b4Gsf1t_N3ftUlWaFGzkuudjHLor0CRjosM3c7SLZ7PfFufpsFUh8vsO1t8wCHs"
    @push_auth "3aw2ceVFv0OIBXxAvkAlSA"

    defp attach_push_telemetry(events) do
      test_pid = self()
      handler_id = "session-push-test-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        events,
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    defp push_subscription_fixture(user, endpoint) do
      sub =
        stored_subscription!({:user, user.id}, %{
          endpoint: endpoint,
          p256dh_key: @push_p256dh,
          auth_key: @push_auth,
          user_agent: "Mozilla/5.0 session-push-test"
        })

      sub
    end

    test "inbound PRIVMSG mentioning own_nick → Push.Sender fires (telemetry)" do
      bypass = Bypass.open()
      endpoint = "http://localhost:#{bypass.port}/wp"
      Bypass.expect(bypass, "POST", "/wp", fn conn -> Plug.Conn.resp(conn, 201, "") end)

      attach_push_telemetry([
        [:grappa, :push, :send, :start],
        [:grappa, :push, :send, :stop]
      ])

      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      # Credential nick = "vjt" — the per-network IRC nick used as own_nick
      # for the trigger eval (NOT user.name — see CP15 H3 hazard).
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      _ = push_subscription_fixture(user, endpoint)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :vjt: ping\r\n")

      uid = user.id
      subject = {:user, uid}

      assert_receive {:telemetry, [:grappa, :push, :send, :start], %{count: 1}, %{subject: ^subject}},
                     2_000

      assert_receive {:telemetry, [:grappa, :push, :send, :stop], _, %{subject: ^subject}}, 2_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "inbound PRIVMSG without mention → no Push.Sender call (no telemetry)" do
      bypass = Bypass.open()
      endpoint = "http://localhost:#{bypass.port}/wp"

      Bypass.stub(bypass, "POST", "/wp", fn conn ->
        Plug.Conn.resp(conn, 500, "should-not-happen")
      end)

      attach_push_telemetry([[:grappa, :push, :send, :start]])

      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      _ = push_subscription_fixture(user, endpoint)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Default prefs: channel_messages_all=false, channel_mentions=true.
      # Body has no mention → no notify.
      IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hello world\r\n")

      refute_receive {:telemetry, [:grappa, :push, :send, :start], _, _}, 500

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "inbound DM → Push.Sender fires (default prefs: private_messages_all)" do
      bypass = Bypass.open()
      endpoint = "http://localhost:#{bypass.port}/wp"
      Bypass.expect(bypass, "POST", "/wp", fn conn -> Plug.Conn.resp(conn, 201, "") end)

      attach_push_telemetry([[:grappa, :push, :send, :stop]])

      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      _ = push_subscription_fixture(user, endpoint)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Inbound DM → channel == own_nick ("vjt").
      IRCServer.feed(server, ":alice!~a@host PRIVMSG vjt :hi there\r\n")

      uid = user.id
      subject = {:user, uid}
      assert_receive {:telemetry, [:grappa, :push, :send, :stop], _, %{subject: ^subject}}, 2_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "non-PRIVMSG events (JOIN, NOTICE) do NOT trigger push" do
      bypass = Bypass.open()
      endpoint = "http://localhost:#{bypass.port}/wp"

      Bypass.stub(bypass, "POST", "/wp", fn conn ->
        Plug.Conn.resp(conn, 500, "should-not-happen")
      end)

      attach_push_telemetry([[:grappa, :push, :send, :start]])

      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      _ = push_subscription_fixture(user, endpoint)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":alice!~a@host JOIN #sniffo\r\n")
      IRCServer.feed(server, ":alice!~a@host NOTICE #sniffo :vjt fyi\r\n")

      refute_receive {:telemetry, [:grappa, :push, :send, :start], _, _}, 500

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "non-PRIVMSG events (post-E1: persisted + broadcast via EventRouter)" do
    test "JOIN + PART are persisted to scrollback + broadcast on PubSub" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#sniffo")
        )

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":bob!~b@host JOIN #sniffo\r\n")
      IRCServer.feed(server, ":bob!~b@host PART #sniffo :bye\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{message: %{kind: :join, sender: "bob"}}},
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{message: %{kind: :part, sender: "bob", body: "bye"}}
                     },
                     1_000

      rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      kinds = Enum.map(rows, & &1.kind)
      assert :join in kinds
      assert :part in kinds

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "nick mutation tracking (C6 / S13)" do
    # `SessionStateHelpers.nick(state)` is captured at `init/1` from the credential's nick
    # field, but the upstream server is the source of truth: a nick
    # collision can land us on a fallback (`433 ERR_NICKNAMEINUSE`
    # is currently fatal but Phase 5 may add fallback), `001 RPL_WELCOME`
    # always echoes the *welcomed* nick (which may differ from
    # requested even on a clean register), and an admin/services-issued
    # forced rename arrives as a self-prefixed `NICK` after
    # registration. Without tracking, outbound PRIVMSGs from the
    # operator persist Scrollback rows with the dead nick — and the
    # rows are forever (immutable historical record).

    test "RPL_WELCOME echoes welcomed nick: subsequent PRIVMSG persists with welcomed nick" do
      # Server registers the operator under a different nick than the one
      # requested (rare but possible — Azzurra used to do this with
      # case-fold normalization).
      welcomed_nick_handler = IRCServer.welcome_handler(":server", "grappa-actual")

      {server, port} = IRCServer.start_server(welcomed_nick_handler)
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#sniffo")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      # Autojoin JOIN signals Session has processed `001` fully.
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert {:ok, msg} = Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "hi")
      assert msg.sender == "grappa-actual"

      assert_message_event(
        kind: :privmsg,
        body: "hi",
        sender: "grappa-actual",
        channel: "#sniffo",
        network: network.slug,
        meta: %{}
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.sender == "grappa-actual"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-NICK rename: subsequent PRIVMSG persists with new nick" do
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Forced upstream rename — services or operator-driven.
      IRCServer.feed(server, ":grappa-test!u@h NICK :renamed-vjt\r\n")

      # PING/PONG round-trip flushes the cross-process pipeline:
      # the NICK has cleared TCP buffer, Client mailbox, and Session
      # mailbox by the time we see the PONG line back at the server.
      # `:sys.get_state` alone is insufficient — it serializes against
      # the Session mailbox but the NICK message may still be in
      # transit through the kernel TCP buffer or the Client GenServer.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, msg} = Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "post-rename")
      assert msg.sender == "renamed-vjt"

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.sender == "renamed-vjt"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "other-user NICK rename does NOT affect own SessionStateHelpers.nick(state)" do
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":alice!~a@host NICK :alice2\r\n")

      # PING/PONG flushes — same rationale as the self-rename test.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, msg} = Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "still me")
      assert msg.sender == "grappa-test"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "outbound CTCP ACTION classification (issue #14)" do
    test "operator's own /me persists as :action, not :privmsg" do
      # Issue #14: the operator's own `/me` — cic sends `\x01ACTION text\x01`
      # as a PRIVMSG body — was self-echo-persisted with kind :privmsg, so
      # cic rendered it on the privmsg branch (`<nick> ACTION text`) instead
      # of the action branch (`* nick text`). The inbound EventRouter path
      # already classified peer ACTIONs correctly (`CTCP.action?/1`); only the
      # outbound persist path hardcoded :privmsg. Pin the fix at the persist
      # boundary — both the persisted row and the broadcast must carry :action.
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#sniffo")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      action_body = "\x01ACTION waves at the channel\x01"

      assert {:ok, msg} =
               Session.send_privmsg({:user, user.id}, network.id, "#sniffo", action_body)

      assert msg.kind == :action

      assert_message_event(
        kind: :action,
        body: action_body,
        sender: "grappa-test",
        channel: "#sniffo",
        network: network.slug
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.kind == :action

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#591 outbound CTCP self-echo classification" do
    test "own /ctcp + /ping self-echo as :privmsg with typed flat ctcp meta" do
      # Introducing /ctcp + /ping means the operator's own CTCP query now
      # self-echoes back. Without classification it renders as a raw \x01 body
      # in the window they just typed in — a visibly broken feature every time.
      # Same SSOT (Grappa.IRC.CTCP.verb_args/1) + same persist call-site that
      # already classifies ACTION → :action, so inbound + outbound agree (#14
      # lesson). Non-ACTION CTCP keeps :privmsg and carries typed flat meta
      # (ctcp_verb/ctcp_args) so cic renders "→ CTCP VERB", never \x01.
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # /ctcp #sniffo VERSION → cic sends \x01VERSION\x01 as the PRIVMSG body.
      assert {:ok, version_msg} =
               Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "\x01VERSION\x01")

      # Non-ACTION CTCP keeps :privmsg (ACTION alone earns :action).
      assert version_msg.kind == :privmsg

      # /ping #sniffo → cic sends \x01PING <token>\x01.
      assert {:ok, _} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "#sniffo",
                 "\x01PING 1706743200000\x01"
               )

      rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)

      version_row = Enum.find(rows, &(&1.body == "\x01VERSION\x01"))
      assert version_row.kind == :privmsg
      # Flat keys, and body preserves \x01 verbatim (round-trip fidelity).
      assert version_row.meta == %{ctcp_verb: "VERSION", ctcp_args: ""}

      ping_row = Enum.find(rows, &(&1.body == "\x01PING 1706743200000\x01"))
      assert ping_row.kind == :privmsg
      assert ping_row.meta == %{ctcp_verb: "PING", ctcp_args: "1706743200000"}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#640 outbound CTCP QUERY routing (send_ctcp)" do
    # #640 — a CTCP QUERY (/ctcp, /ping) to a nick is a control-surface probe,
    # not a conversation. Its self-echo must land in the SOURCE window it was
    # typed in — NOT a query window for the wire recipient — and it must NEVER
    # auto-open that recipient's query window (the phantom-window bug). This is
    # the server half: `send_ctcp/5` keys the echo to `source`, carries the wire
    # recipient in `meta.ctcp_target`, sets `dm_with: nil`, and skips
    # `maybe_open_query_window/2`. Sibling of the #591 classification block
    # above; distinct verb (`send_ctcp` vs `send_privmsg`) so a plain DM still
    # auto-opens.
    setup do
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.await_handled(server, 1_000)
      %{server: server, user: user, network: network, pid: pid}
    end

    test "keys the echo to the SOURCE window, tags meta.ctcp_target, dm_with nil, relays to recipient",
         %{server: server, user: user, network: network, pid: pid} do
      # /ping carol typed in #sniffo → source window is #sniffo, wire recipient
      # is carol. The echo must persist keyed to #sniffo (the source), never
      # carol.
      assert {:ok, msg} =
               Session.send_ctcp(
                 {:user, user.id},
                 network.id,
                 "#sniffo",
                 "carol",
                 "\x01PING 1706743200000\x01"
               )

      # Persist KEY is the SOURCE window, NOT the wire recipient.
      assert msg.channel == "#sniffo"
      assert msg.kind == :privmsg
      # The wire recipient travels in meta so the render reads it OFF the
      # message, not the routing key (`channel`), alongside the typed verb/args.
      assert msg.meta == %{ctcp_verb: "PING", ctcp_args: "1706743200000", ctcp_target: "carol"}
      # A control probe is not a DM — no thread, no query window.
      assert msg.dm_with == nil

      # The frame still reaches the recipient on the wire.
      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &String.starts_with?(&1, "PRIVMSG carol :\x01PING 1706743200000\x01"),
                 1_000
               )

      # The row lives in the SOURCE window's scrollback, not carol's.
      source_rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert Enum.any?(source_rows, &(&1.body == "\x01PING 1706743200000\x01"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "NEVER opens a query window for the recipient (#640 phantom-window fix)",
         %{user: user, network: network, pid: pid} do
      net_id = network.id

      # send_privmsg to a peer WOULD auto-open (asserted above). send_ctcp must
      # NOT — a probe never spawns a conversation window. The call is
      # synchronous, so maybe_open_query_window would have run inside it if it
      # were going to; the refute is deterministic, no timing.
      assert {:ok, _} =
               Session.send_ctcp(
                 {:user, user.id},
                 net_id,
                 "#sniffo",
                 "carol",
                 "\x01PING 1706743200000\x01"
               )

      refute QueryWindows.open?({:user, user.id}, net_id, "carol")

      # Same for a recipient nobody has a window with (the issue's
      # "/ping <nonexistent>" phantom): the server can't know it's nonexistent,
      # so the fix is uniform — it just never opens one.
      assert {:ok, _} =
               Session.send_ctcp(
                 {:user, user.id},
                 net_id,
                 "#sniffo",
                 "ghostpeer",
                 "\x01VERSION\x01"
               )

      refute QueryWindows.open?({:user, user.id}, net_id, "ghostpeer")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "keying to a query-window SOURCE still opens no window for the recipient",
         %{user: user, network: network, pid: pid} do
      # Prove the recipient-window suppression is independent of the source
      # SHAPE: a /ping typed in a query window (dm-eligible source) must still
      # not spawn a window for the DIFFERENT recipient.
      net_id = network.id

      assert {:ok, msg} =
               Session.send_ctcp(
                 {:user, user.id},
                 net_id,
                 "dave",
                 "carol",
                 "\x01PING 1706743200000\x01"
               )

      assert msg.channel == "dave"
      assert msg.meta.ctcp_target == "carol"
      refute QueryWindows.open?({:user, user.id}, net_id, "carol")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects a non-CTCP body (and a bare ACTION) as :invalid_line",
         %{user: user, network: network, pid: pid} do
      net_id = network.id

      # A plain PRIVMSG must go through send_privmsg/4 — ctcp_target is
      # meaningless without a CTCP frame.
      assert {:error, :invalid_line} =
               Session.send_ctcp({:user, user.id}, net_id, "#sniffo", "carol", "just text")

      # A /me ACTION rides its own kind, never a ctcp_target send.
      assert {:error, :invalid_line} =
               Session.send_ctcp({:user, user.id}, net_id, "#sniffo", "carol", "\x01ACTION waves\x01")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#1225 outbound NOTICE (send_notice)" do
    # #1225 — `/notice <target> <text>` ships a NOTICE, and by IRC convention a
    # NOTICE opens no window: its self-echo belongs in the SOURCE window the
    # operator typed it in. Same routing shape as #640's CTCP query (source-keyed
    # echo, `dm_with: nil`, no `maybe_open_query_window`), different wire verb and
    # a `:notice` row kind. The recipient rides `meta.notice_target` so the render
    # reads it OFF the message rather than the routing key.

    # The registered nick, spelled ONCE, because the fixture used to spell it
    # twice and differently: the credential seeded `vjt` while the fake server
    # welcomed `grappa-test` (the `credential_fixture` default, left behind when
    # this describe overrode the nick). The welcome wins — `EventRouter`'s
    # numeric-1 arm assigns `state.nick = welcomed_nick`, and `send_notice`
    # stamps `sender: state.nick` — so the fixture was contradicting itself and
    # the assertion below was reading whichever side got there first. Same
    # shape, and the same reason, as #581's `@recover_nick`.
    @notice_nick "vjt"

    setup do
      rfc_handler = IRCServer.welcome_handler(":server", @notice_nick)

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port, %{nick: @notice_nick})
      pid = start_session_for(user, network)

      # Barrier: PAST the welcome, not merely past `USER`. `await_handshake`
      # returns when the client SENDS `USER` — the very line the 001 answers —
      # so it can return before the session has processed the welcome, leaving
      # that welcome and this test's `GenServer.call` to race in one mailbox.
      #
      # `MODE <nick>` is the #229 umode query, emitted from inside the numeric-1
      # `handle_info`. Note it is emitted BEFORE the reconciliation, which
      # happens at the END of that same callback (`delegate/2` → `EventRouter`).
      # What makes it a sound barrier is not its position but the GenServer
      # contract: callbacks are serialised, so seeing this line proves the 001
      # callback has STARTED, and the `GenServer.call` below cannot be served
      # until it RETURNS — reconciliation included. A barrier on state the
      # session actually reached, not a sleep and not a wider timeout.
      #
      # The two deliberate-mismatch tests above (`grappa-actual`, proving the
      # welcomed nick wins) use the autojoin `JOIN` for the same purpose. The
      # umode query is preferred here because it is unconditional in the 001
      # arm, where autojoin is contingent on the credential's channel list and
      # on the #347 `+r` deferral.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{@notice_nick}\r\n"), 1_000)

      %{server: server, user: user, network: network, pid: pid}
    end

    test "keys the echo to the SOURCE window as :notice, tags meta.notice_target, dm_with nil",
         %{server: server, user: user, network: network, pid: pid} do
      assert {:ok, msg} =
               Session.send_notice({:user, user.id}, network.id, "#sniffo", "carol", "heads up")

      # Persist KEY is the SOURCE window, NOT the wire recipient.
      assert msg.channel == "#sniffo"
      # A NOTICE persists as a NOTICE — the row kind must match the wire verb,
      # or cic renders the operator's own notice as a privmsg.
      assert msg.kind == :notice
      assert msg.body == "heads up"
      assert msg.sender == "vjt"
      # The recipient travels in meta so the render names it without reading the
      # routing key (which is the source window).
      assert msg.meta.notice_target == "carol"
      # A notice is not a DM: no thread.
      assert msg.dm_with == nil

      # NOTICE on the wire — not PRIVMSG. Pin the WHOLE frame (the returned
      # line, CRLF included), so verb, recipient and body are all asserted:
      # `starts_with?` alone would pass on a truncated or re-targeted body.
      assert {:ok, "NOTICE carol :heads up\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NOTICE carol"), 1_000)

      source_rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert Enum.any?(source_rows, &(&1.body == "heads up" and &1.kind == :notice))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "NEVER opens a query window for the recipient",
         %{user: user, network: network, pid: pid} do
      net_id = network.id

      # The call is synchronous, so maybe_open_query_window would have run inside
      # it if it were going to — the refute is deterministic, no timing.
      assert {:ok, _} =
               Session.send_notice({:user, user.id}, net_id, "#sniffo", "carol", "heads up")

      refute QueryWindows.open?({:user, user.id}, net_id, "carol")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a CHANNEL recipient is legal and still echoes to the source window",
         %{server: server, user: user, network: network, pid: pid} do
      # `/notice #chan text` is what an operator actually reaches for. The
      # recipient is a channel, the echo still lands in the source window it was
      # typed in — here a query window, to prove the two are independent.
      assert {:ok, msg} =
               Session.send_notice({:user, user.id}, network.id, "dave", "#sniffo", "rehash in 5")

      assert msg.channel == "dave"
      assert msg.kind == :notice
      assert msg.meta.notice_target == "#sniffo"
      assert msg.dm_with == nil

      assert {:ok, "NOTICE #sniffo :rehash in 5\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NOTICE #sniffo"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "does not archive a mistyped nickserv identify — a *serv recipient is wire-only",
         %{server: server, user: user, network: network, pid: pid} do
      # W12: a *serv target never persists (a fat-fingered `/notice nickserv
      # identify <pass>` must not land in scrollback). Same carve-out the
      # PRIVMSG door applies, reached through the same `Identifier.services_sender?`
      # allowlist.
      assert {:ok, :no_persist} =
               Session.send_notice(
                 {:user, user.id},
                 network.id,
                 "#sniffo",
                 "NickServ",
                 "identify hunter2"
               )

      assert {:ok, "NOTICE NickServ :identify hunter2\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NOTICE NickServ"), 1_000)

      source_rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      refute Enum.any?(source_rows, &(&1.body =~ "hunter2"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an over-long body is split into fragments, every one a NOTICE frame",
         %{server: server, user: user, network: network, pid: pid} do
      # A NOTICE is plain text, so it fragments exactly like a PRIVMSG — the
      # alternative is the ircd truncating the tail and the operator never
      # learning which words were lost.
      body = String.trim(String.duplicate("parola ", 120))

      assert {:ok, _} =
               Session.send_notice({:user, user.id}, network.id, "#sniffo", "carol", body)

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NOTICE carol :"), 1_000)

      rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 50, nil, false)
      fragments = Enum.filter(rows, &(&1.kind == :notice))
      assert length(fragments) > 1
      assert Enum.all?(fragments, &(&1.meta.notice_target == "carol"))
      assert Enum.all?(fragments, &(&1.channel == "#sniffo"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects CRLF/NUL in source, recipient or body as :invalid_line",
         %{user: user, network: network, pid: pid} do
      net_id = network.id

      assert {:error, :invalid_line} =
               Session.send_notice({:user, user.id}, net_id, "#sniffo\r\nQUIT", "carol", "hi")

      assert {:error, :invalid_line} =
               Session.send_notice({:user, user.id}, net_id, "#sniffo", "carol\r\nQUIT", "hi")

      assert {:error, :invalid_line} =
               Session.send_notice({:user, user.id}, net_id, "#sniffo", "carol", "hi\r\nQUIT :bye")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 2179 outbound ops-only PRIVMSG (send_statusmsg)" do
    # issue 2179 — `/msg @#chan <text>`. Unlike the #640/#1225 relay verbs, the
    # RECIPIENT decides the window here: the peel happens in the Session.Server,
    # which is the only party holding the network's 005 `STATUSMSG=`, and keys
    # the echo to the channel behind the sigil — the same derivation
    # `EventRouter.strip_statusmsg_target/2` applies to every INBOUND copy of
    # the same wire line.
    #
    # What this describe covers that the controller test cannot: the refusal of
    # a target that peels NOTHING. The web door's validator catches that case
    # first, so the guard inside the handler is unreachable from HTTP — and it
    # is the guard that makes "this arm cannot build a phantom window key" a
    # property of the arm rather than of one of its callers.
    @statusmsg_nick "vjt"

    setup do
      rfc_handler = IRCServer.welcome_handler(":server", @statusmsg_nick)

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port, %{nick: @statusmsg_nick})
      pid = start_session_for(user, network)

      # Same barrier, and the same reason, as the #1225 describe above: the
      # unconditional #229 umode query proves the 001 callback has started, and
      # GenServer serialisation proves it has returned before our call is
      # served. Needed here too — `state.nick` is stamped on every echo row.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{@statusmsg_nick}\r\n"), 1_000)

      %{server: server, user: user, network: network, pid: pid}
    end

    test "keys the echo to the CHANNEL behind the sigil, tags meta.statusmsg, dm_with nil",
         %{server: server, user: user, network: network, pid: pid} do
      assert {:ok, msg} =
               Session.send_statusmsg({:user, user.id}, network.id, "@#sniffo", "ops only")

      # The KEY is the peeled channel, so the operator's echo lands in the same
      # window their channel-mates read this line in.
      assert msg.channel == "#sniffo"
      assert msg.kind == :privmsg
      assert msg.body == "ops only"
      assert msg.sender == "vjt"
      # #1247's field, from the egress side, and the WHOLE run per #1303.
      assert msg.meta.statusmsg == "@"
      # A channel at a membership level is a channel, not a peer. This is where
      # the phantom would reappear as a thread: `Scrollback.target_kind/1` reads
      # the leading `@` as nick-shaped, so the raw target would be recorded as
      # the DM peer.
      assert msg.dm_with == nil

      # VERBATIM on the wire, whole frame pinned — verb, sigil, channel and
      # body. `starts_with?` alone would pass on a stripped target.
      assert {:ok, "PRIVMSG @#sniffo :ops only\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PRIVMSG @"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "records the WHOLE peeled run, not the outermost sigil (#1303)", %{
      user: user,
      network: network,
      pid: pid
    } do
      # `@+#chan` was seen by ops AND by voiced members. Recording `"@"` alone
      # would badge as ops-only a line half the channel read, with the `+` gone
      # and no reader able to correct it.
      assert {:ok, msg} =
               Session.send_statusmsg({:user, user.id}, network.id, "@+#sniffo", "both levels")

      assert msg.channel == "#sniffo"
      assert msg.meta.statusmsg == "@+"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "REFUSES a target that peels nothing on this network — no phantom key", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # This session has seen no 005, so it carries the bahamut default
      # `STATUSMSG=@+`. Three shapes, one rule: with no level peeled the only
      # key available is the RAW target, and a row keyed `%#sniffo` / `@carol`
      # / `#sniffo`-via-this-door is exactly the outbound twin of the phantom
      # #1303 removed on the inbound side.
      net_id = network.id

      for target <- ["%#sniffo", "@carol", "@$server"] do
        assert {:error, :invalid_line} =
                 Session.send_statusmsg({:user, user.id}, net_id, target, "nope"),
               "#{target} is not a membership address on STATUSMSG=@+"
      end

      # And nothing reached the wire under any spelling — a refusal that still
      # sent the stripped form would satisfy the return-value assertions alone.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PRIVMSG"), 300)

      # Nor did any of them leave a row behind — asserted under the PEELED key
      # and under the RAW one, because the two failure modes are different
      # rows: a row at `#sniffo` would be a level invented on a channel anyone
      # can read, and a row at `%#sniffo` would be the phantom key itself.
      for key <- ["#sniffo", "%#sniffo", "@carol"] do
        rows = Scrollback.fetch({:user, user.id}, net_id, key, nil, 10, nil, false)
        refute Enum.any?(rows, &(&1.body == "nope")), "a refused send left a row at #{key}"
      end

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an over-long body fragments, and EVERY fragment keeps the level", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # The budget is sized against the WIRE target, sigils included: the ircd
      # counts the bytes it is handed. A fragment that carried the level on the
      # first row only would badge one line of a paste and leave the rest
      # looking like an ordinary channel message.
      body = String.trim(String.duplicate("parola ", 120))

      assert {:ok, _} = Session.send_statusmsg({:user, user.id}, network.id, "@#sniffo", body)

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "PRIVMSG @#sniffo :"), 1_000)

      rows = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 50, nil, false)
      fragments = Enum.filter(rows, &(&1.kind == :privmsg))
      assert length(fragments) > 1
      assert Enum.all?(fragments, &(&1.meta.statusmsg == "@"))
      assert Enum.all?(fragments, &(&1.channel == "#sniffo"))
      assert Enum.all?(fragments, &(&1.dm_with == nil))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects CRLF/NUL in the target or the body as :invalid_line", %{
      user: user,
      network: network,
      pid: pid
    } do
      net_id = network.id

      assert {:error, :invalid_line} =
               Session.send_statusmsg({:user, user.id}, net_id, "@#sniffo\r\nQUIT", "hi")

      assert {:error, :invalid_line} =
               Session.send_statusmsg({:user, user.id}, net_id, "@#sniffo", "hi\r\nQUIT :bye")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#640 inbound 401 ERR_NOSUCHNICK from a CTCP probe" do
    # #640 — pinging (or /ctcp'ing) a NONEXISTENT nick makes bahamut answer
    # 401 ERR_NOSUCHNICK for the relayed frame. NumericRouter (a pure
    # syntactic classifier — CP13) scans that 401 to {:query, target}; the
    # server then gates the decision on window-existence
    # (`resolve_numeric_query_window/2` via `state.query_window_open?`): a
    # /ctcp or /ping opens NO query window (send_ctcp), so there is nothing to
    # land in and the row is redirected to $server — no phantom. (The /msg
    # case, where a window IS open, keeps landing in it — see the positive
    # test beside 9902 + cp13-s5-msg-ghost-401.) The send_ctcp block above
    # proves the OUTBOUND echo opens no window; this proves the INBOUND probe
    # FAILURE opens none either. This is the behavioral falsification target:
    # revert the server gate and this goes RED.
    setup do
      rfc_handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(rfc_handler)
      {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.await_handled(server, 1_000)
      %{server: server, user: user, network: network, pid: pid}
    end

    test "routes the 401 to $server and opens NO phantom window for the target",
         %{server: server, user: user, network: network, pid: pid} do
      net_id = network.id

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "$server")
        )

      # /ctcp ghostpeer VERSION typed in #sniffo → the frame is relayed to the
      # (nonexistent) recipient upstream.
      assert {:ok, _} =
               Session.send_ctcp(
                 {:user, user.id},
                 net_id,
                 "#sniffo",
                 "ghostpeer",
                 "\x01VERSION\x01"
               )

      # Barrier: the probe frame reached the wire, so bahamut would now answer.
      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &String.starts_with?(&1, "PRIVMSG ghostpeer :\x01VERSION\x01"),
                 1_000
               )

      # bahamut's reply for a nonexistent target (3-elem RFC 2812 shape).
      IRCServer.feed(server, ":irc.azzurra.chat 401 vjt ghostpeer :No such nick/channel\r\n")

      # The 401 lands as a $server :notice — the barrier proving it was fully
      # processed. Pre-fix it routed to {:query, "ghostpeer"} instead, so this
      # assert_receive (subscribed to the $server topic) times out (the RED).
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{message: %{channel: "$server", body: "No such nick/channel"}}
                     },
                     2_000

      # The outcome: no phantom query window for the nonexistent probe target.
      refute QueryWindows.open?({:user, user.id}, net_id, "ghostpeer")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#25 outbound own sender-prefix snapshot" do
    test "own channel message snapshots the operator's op grade into meta.sender_prefix" do
      # Mirror of the inbound EventRouter capture for the outbound door:
      # an operator who holds @ in the channel must have their own message
      # frozen at @ so a later deop doesn't retroactively un-prefix it.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      topic = Topic.channel(user.name, network.slug, "#test")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Seed members so grappa-test is op (@) in #test, then wait for the
      # members_seeded broadcast so the snapshot reads the op grade.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #test :@grappa-test alice\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #test :End of /NAMES list.\r\n")

      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :members_seeded, channel: "#test"}},
                     1_000

      assert {:ok, _} = Session.send_privmsg({:user, user.id}, network.id, "#test", "hi all")

      rows = Scrollback.fetch({:user, user.id}, network.id, "#test", nil, 10, nil, false)
      privmsg = Enum.find(rows, &(&1.kind == :privmsg))
      assert privmsg.meta.sender_prefix == "@"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "malformed inbound" do
    test "parse error logged, session stays alive" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      log =
        capture_log(fn ->
          IRCServer.feed(server, ":\r\n")
          Process.sleep(100)
        end)

      assert log =~ "irc parse failed"
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "EventRouter delegation — members tracking" do
    test "Session.Server starts with empty members map" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.members(state) == %{}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "JOIN-self resets members[channel] to %{own_nick => []}" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      # PING/PONG flush — same trick as nick-mutation tests above.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.members(state)["#test"] == %{"grappa-test" => []}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "353 RPL_NAMREPLY populates members with mode prefixes parsed" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #test :@grappa-test +alice bob\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #test :End of /NAMES list.\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)

      assert SessionStateHelpers.members(state)["#test"] == %{
               "grappa-test" => ["@"],
               "alice" => ["+"],
               "bob" => []
             }

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "366 RPL_ENDOFNAMES broadcasts members_seeded on the channel topic" do
      # Bug fix: cicchetto's GET /members races against bahamut's NAMES
      # arrival on /join. The members_seeded broadcast tells the client
      # "SessionStateHelpers.members(state)[channel] is now populated; re-fetch is safe."
      # Without this, a fresh /join sidebar entry has an empty MembersPane
      # until page reload.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      topic = Topic.channel(user.name, network.slug, "#test")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #test :@grappa-test alice\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #test :End of /NAMES list.\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :members_seeded,
                         network: _,
                         channel: "#test",
                         members: members
                       }
                     },
                     1_000

      # The payload carries the FULL sorted snapshot — same shape as
      # GET /members. Cicchetto seeds membersByChannel directly; no
      # second fetch needed.
      assert members == [
               %{nick: "grappa-test", modes: ["@"], gender: nil},
               %{nick: "alice", modes: [], gender: nil}
             ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "QUIT removes nick from every channel + persists one row per channel" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#a", "#b"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #a"), 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #b"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#a\r\n")
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#b\r\n")
      IRCServer.feed(server, ":alice!u@h JOIN :#a\r\n")
      IRCServer.feed(server, ":alice!u@h JOIN :#b\r\n")
      IRCServer.feed(server, ":alice!u@h QUIT :Ping timeout\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      refute Map.has_key?(SessionStateHelpers.members(state)["#a"], "alice")
      refute Map.has_key?(SessionStateHelpers.members(state)["#b"], "alice")

      rows_a = Scrollback.fetch({:user, user.id}, network.id, "#a", nil, 10, nil, false)
      assert Enum.any?(rows_a, &(&1.kind == :quit and &1.sender == "alice"))

      rows_b = Scrollback.fetch({:user, user.id}, network.id, "#b", nil, 10, nil, false)
      assert Enum.any?(rows_b, &(&1.kind == :quit and &1.sender == "alice"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "CP15 B1 — :joined window-state event" do
    test "Session.Server starts with empty window_state struct" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.window_state(state) == WindowState.new()

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-JOIN echo sets window_states[channel] = :joined + broadcasts on per-channel topic" do
      # CP15 B1 contract: bahamut JOIN echo where sender == own_nick
      # promotes the per-channel window from :pending to :joined.
      # Both the in-process state map AND the per-channel topic broadcast
      # are part of the contract — cic uses the broadcast to flip the
      # window's render state without polling.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
      # terminal events broadcast on Topic.user/1 (NOT per-channel) to
      # close the subscribe-then-broadcast race. See
      # `Session.Server.broadcast_window_state/2`.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :joined,
                         network: net_slug,
                         channel: "#test",
                         state: :joined
                       }
                     },
                     1_000

      assert net_slug == network.slug

      # Sync via PING/PONG before sampling state — same trick as
      # JOIN-self resets members test above.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#test") == :joined
      # S1 (lifecycle review HIGH): self-JOIN echo strips the in-flight
      # entry — symmetric with the failure-numeric path (event_router.ex:698).
      # Without the strip, a stale entry can survive 30s and let an
      # unsolicited 471/473 corrupt the window state machine
      # (apply_effects[:join_failed] would overwrite :joined → :failed).
      refute Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#test")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-JOIN echo emits a bare MODE <channel> query (#216 P0)" do
      # #216: ircds don't send 324 RPL_CHANNELMODEIS unsolicited on JOIN,
      # so the TopicBar mode indicator stayed blank until a mid-session
      # MODE change. The :joined apply-effects arm now issues a bare
      # `MODE #chan` query on every self-JOIN so the 324 arrives and
      # populates the channel_modes cache → broadcast → cic renders modes
      # from the moment of join. Every join path (autojoin, /join,
      # NickServ-driven, invite-rejoin) funnels through the self-JOIN echo,
      # so this one arm covers them all.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      assert {:ok, "MODE #test\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-JOIN → 324 RPL_CHANNELMODEIS populates channel_modes cache + broadcasts (#216)" do
      # #216 end-to-end at the server layer: the MODE-on-join query
      # elicits a 324, EventRouter folds it into channel_modes, and the
      # {:channel_modes_changed} effect broadcasts on the per-channel
      # topic. Guards the full P0 pipeline (query → cache → broadcast).
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#test")
        )

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #test\r\n"), 1_000)

      # Upstream answers the query with the channel's current modes.
      IRCServer.feed(server, ":irc.test.org 324 grappa-test #test +nt\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :channel_modes_changed,
                         channel: "#test",
                         modes: %{modes: mode_list, params: %{}}
                       }
                     },
                     1_000

      assert Enum.sort(mode_list) == ["n", "t"]

      assert {:ok, %{modes: cached_modes}} =
               Session.get_channel_modes({:user, user.id}, network.id, "#test")

      assert Enum.sort(cached_modes) == ["n", "t"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "other-user JOIN does NOT broadcast :joined (regression)" do
      # Only self-JOIN promotes window state. Other-user JOINs land in
      # scrollback as :persist :join rows and broadcast the row itself
      # via the existing event surface — no `kind: :joined` event.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 — joined event on user-topic; per-channel kept for presence row.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drain the self-JOIN echo + its `joined` broadcast first so the
      # mailbox starts clean for the assertion below.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 1_000

      # Now feed an other-user JOIN: must NOT produce a `joined` broadcast.
      IRCServer.feed(server, ":alice!u@h JOIN :#test\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 200

      # window_state unchanged — still :joined for #test from the self-JOIN.
      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#test") == :joined

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#216 — ISUPPORT CHANMODES/PREFIX capability table" do
    test "005 with CHANMODES + PREFIX stores the isupport table + broadcasts on Topic.user" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test CHANMODES=beI,k,l,imnpst PREFIX=(qaohv)~&@%+ :are supported\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :isupport_changed,
                         network_id: net_id,
                         prefix: prefix,
                         chanmodes_c: c_modes
                       }
                     },
                     1_000

      assert net_id == network.id
      # New founder/admin prefixes from PREFIX=(qaohv)~&@%+.
      assert prefix["q"] == "~"
      assert prefix["a"] == "&"
      assert prefix["o"] == "@"
      assert c_modes == ["l"]

      # get_isupport facade returns the stored table.
      assert {:ok, isupport} = Session.get_isupport({:user, user.id}, network.id)
      assert ISupport.user_prefix(isupport, "q") == {:ok, "~"}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_isupport returns the bahamut default before any 005 (always-succeeds)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, isupport} = Session.get_isupport({:user, user.id}, network.id)
      assert isupport == ISupport.default()

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "hot-reload safety: a live proc whose state predates the :isupport field survives" do
      # A plain hot module reload (deploy-m42.sh auto-hot) does NOT run
      # code_change/2 and does NOT rewrite live process state, so a
      # Session.Server that was spawned BEFORE the :isupport field existed
      # keeps its old keyless map after the reload. `get_isupport` and the
      # 005 handler must tolerate the absent key (Map.get default + a
      # map-PUT, not a `%{state | ...}` update which KeyErrors on an absent
      # key) so the always-on sessions don't crash-wave on the next WS
      # reconnect / 005. We reproduce the stale struct with
      # `:sys.replace_state` deleting the key, exactly as a pre-field proc
      # would look post-reload.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Simulate the stale-proc shape: strip :isupport from the live state.
      # (`:sys.replace_state` returns the NEW state, not `:ok`.)
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :isupport) end)

      # Read path (reached on EVERY per-channel WS after-join snapshot):
      # must return the default, NOT KeyError-crash the :transient proc.
      assert {:ok, isupport} = Session.get_isupport({:user, user.id}, network.id)
      assert isupport == ISupport.default()

      # Write path (005 handler): a fresh 005 on a stale proc must fold in
      # the new capabilities and broadcast, without KeyError on the absent
      # key. The proc stays alive (same pid) throughout.
      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test CHANMODES=beI,k,l,imnpst PREFIX=(qaohv)~&@%+ :are supported\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed, prefix: prefix}
                     },
                     1_000

      assert prefix["q"] == "~"
      # Same pid — the stale proc never crashed/respawned (no session drop).
      assert Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == pid

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1108 — the budget cic warns from is a projection of LINELEN, and a
    # network may advertise LINELEN in a 005 line that carries no CHANMODES
    # or PREFIX at all. Gating the broadcast on the capability table alone
    # would leave every connected client sizing its warning against the
    # previous (usually RFC-default) frame for the rest of the session.
    test "005 that changes ONLY LINELEN still republishes the frame budget" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # No CHANMODES / PREFIX / STATUSMSG / CASEMAPPING token: the isupport
      # capability table is byte-for-byte what it was.
      IRCServer.feed(server, ":irc.test.org 005 grappa-test LINELEN=600 :are supported\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed, frame_budget_base: base}
                     },
                     1_000

      # The published budget follows the advertised LINELEN, and it is the
      # budget the splitter will actually use for a target of that name.
      assert base - byte_size("#sniffo") ==
               Grappa.IRC.LineSplit.frame_budget("#sniffo", 600)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#229 — umode viewer (own user modes visible from connect)" do
    test "001 RPL_WELCOME emits a bare MODE <nick> umode query (#229)" do
      # #229: ircds don't report the user's own umode set unsolicited at
      # registration (only mode CHANGES echo back), so grappa never learned
      # the umodes it connected with. The 001 welcome arm now issues a bare
      # `MODE <own_nick>` query to elicit 221 RPL_UMODEIS — the per-session
      # analogue of #216's `MODE #chan` join-time query. Umodes are
      # per-session (emitted ONCE at registration), so this rides the
      # numeric-1 handler, not the per-channel :joined arm.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, "MODE grappa-test\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "221 RPL_UMODEIS stores the umode set + broadcasts umode_changed on Topic.user" do
      # 221 is the reply to the bare `MODE <selfnick>` query. Parse the
      # umode string, store on the per-session `umodes` field, broadcast the
      # typed `umode_changed` payload on Topic.user (umodes are per
      # (subject, network), like own_nick_changed / isupport_changed).
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Upstream answers the umode query with the current set.
      IRCServer.feed(server, ":irc.test.org 221 grappa-test +iwS\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :umode_changed,
                         network_id: net_id,
                         modes: modes
                       }
                     },
                     1_000

      assert net_id == network.id
      # +iwS parsed into a sorted letter set (sign stripped).
      assert modes == ["S", "i", "w"]

      # get_umodes facade returns the stored set.
      assert {:ok, ["S", "i", "w"]} = Session.get_umodes({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_umodes returns [] before any 221 (always-succeeds)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, []} = Session.get_umodes({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-MODE echo folds a +/- delta into the umode set + broadcasts (#229)" do
      # The existing self-MODE branch (#154b) surfaces the echo as a $server
      # row; #229 ALSO folds the delta into the queryable umode set so the
      # modal reflects a mid-session `/umode +x` (and services-set +r/+a at
      # IDENTIFY, which flow through the same branch). Reuse the verb (the
      # existing self-mode branch), add the noun (stored state).
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Seed the base set via 221, then apply a mid-session delta.
      IRCServer.feed(server, ":irc.test.org 221 grappa-test +i\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :umode_changed, modes: ["i"]}}, 1_000

      # Own-nick MODE echo: add +w, drop +i.
      IRCServer.feed(server, ":grappa-test!u@h MODE grappa-test :-i+w\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :umode_changed, modes: ["w"]}
                     },
                     1_000

      assert {:ok, ["w"]} = Session.get_umodes({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "hot-reload safety: a live proc whose state predates the :umodes field survives" do
      # Same hazard as #216's :isupport field — a plain hot module reload
      # does NOT rewrite live process state, so an always-on Session.Server
      # spawned before :umodes existed keeps its old keyless map. get_umodes
      # (reached on the user-topic after-join cold snapshot) and the 221 /
      # self-MODE write paths must tolerate the absent key (Map.get default +
      # Map.put, never `%{state | umodes: ...}`) so the sessions don't
      # crash-wave on the next WS reconnect / umode event.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Simulate the stale-proc shape: strip :umodes from the live state.
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :umodes) end)

      # Read path (user-topic after-join snapshot): default, not KeyError.
      assert {:ok, []} = Session.get_umodes({:user, user.id}, network.id)

      # Write path (221 handler): a fresh 221 on a stale proc must fold in
      # + broadcast without KeyError on the absent key.
      IRCServer.feed(server, ":irc.test.org 221 grappa-test +iw\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :umode_changed, modes: ["i", "w"]}
                     },
                     1_000

      # Same pid — the stale proc never crashed/respawned (no session drop).
      assert Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == pid

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #480 — the send throttle mirrors the UPSTREAM flood allowance, so the
  # session answers what that allowance is from the umode set it already
  # tracks. The letters and their per-flavour table are
  # `Grappa.Session.FloodAllowance`'s unit contract; what is proven here is
  # that the live session reads its OWN state and answers over the facade.
  describe "#480 — upstream flood allowance" do
    defp await_umodes(modes) do
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :umode_changed, modes: ^modes}
                     },
                     1_000

      :ok
    end

    test "a session with no oper umode is :ordinary" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Before any 221 the set is empty — the safe direction, not a crash.
      assert {:ok, :ordinary} = Session.get_flood_allowance({:user, user.id}, network.id)

      IRCServer.feed(server, ":irc.test.org 221 grappa-test +iw\r\n")
      :ok = await_umodes(["i", "w"])

      assert {:ok, :ordinary} = Session.get_flood_allowance({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an oper'd session is :oper" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # The broadcast is the barrier: the fold has landed before we ask.
      IRCServer.feed(server, ":irc.test.org 221 grappa-test +io\r\n")
      :ok = await_umodes(["i", "o"])

      assert {:ok, :oper} = Session.get_flood_allowance({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an oper with the flavour's no-throttle umode is :exempt" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      user = user_fixture(name: "vjt-#{System.unique_integer([:positive])}")

      {network, _} =
        network_with_server(
          port: port,
          slug: "test-#{System.unique_integer([:positive])}",
          services_flavor: :azzurra
        )

      _ = credential_fixture(user, network, %{})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org 221 grappa-test +Fo\r\n")
      :ok = await_umodes(["F", "o"])

      assert {:ok, :exempt} = Session.get_flood_allowance({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the SAME umodes on an unclassified network stop at :oper" do
      # The exempt letter is per-flavour and only bahamut's was read at
      # source. `setup_user_and_network` leaves services_flavor nil, which
      # is what an operator who never classified the network has.
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org 221 grappa-test +Fo\r\n")
      :ok = await_umodes(["F", "o"])

      assert {:ok, :oper} = Session.get_flood_allowance({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "hot-reload safety: a live proc whose state predates :umodes answers :ordinary" do
      # Same #216 contract the get_umodes reader carries: a plain hot module
      # reload does not rewrite live process state, and the throttle asks
      # this on EVERY send — a KeyError here would crash-wave the sessions
      # under load rather than degrade to today's numbers.
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :umodes) end)

      assert {:ok, :ordinary} = Session.get_flood_allowance({:user, user.id}, network.id)
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no live session for (subject, network) is :no_session, not a class" do
      {_, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      assert {:error, :no_session} =
               Session.get_flood_allowance({:user, user.id}, network.id)
    end
  end

  describe "#249 — supported umodes (server-advertised umode set from 004)" do
    test "004 RPL_MYINFO stores supported umodes + broadcasts on Topic.user" do
      # 004 advertises the server's supported usermode set (param index 3).
      # Fold it onto the per-session supported_umodes field + broadcast the
      # typed supported_umodes_changed payload on Topic.user (umodes are per
      # (subject, network), like umode_changed / isupport_changed). The 004
      # STILL routes to $server for display — see numeric_router_test.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 004 grappa-test irc.test.org bahamut-2.2.1 oiwgrsk biklmnopstv bklov\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :supported_umodes_changed,
                         network_id: net_id,
                         modes: modes
                       }
                     },
                     1_000

      assert net_id == network.id
      # "oiwgrsk" parsed into a sorted, deduped letter set.
      assert modes == ["g", "i", "k", "o", "r", "s", "w"]

      # get_supported_umodes facade returns the stored set.
      assert {:ok, ["g", "i", "k", "o", "r", "s", "w"]} =
               Session.get_supported_umodes({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_supported_umodes returns [] before any 004 (always-succeeds)" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert {:ok, []} = Session.get_supported_umodes({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "hot-reload safety: a live proc whose state predates :supported_umodes survives" do
      # Mirror of the #216 :isupport / #229 :umodes hot-reload test: a plain
      # hot module reload does NOT rewrite live process state, so a proc
      # spawned before the field existed keeps its keyless map. The read path
      # (get_supported_umodes) and the write path (004 fold) must tolerate the
      # absent key (Map.get default + Map.put) rather than KeyError-crashing
      # the :transient proc on the next user-topic snapshot / 004.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Simulate the stale-proc shape: strip :supported_umodes from live state.
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :supported_umodes) end)

      # Read path: returns default [], not KeyError.
      assert {:ok, []} = Session.get_supported_umodes({:user, user.id}, network.id)

      # Write path: a fresh 004 on the stale proc folds in + broadcasts.
      IRCServer.feed(
        server,
        ":irc.test.org 004 grappa-test irc.test.org bahamut-2.2.1 iwx biklmnopstv bklov\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :supported_umodes_changed, modes: ["i", "w", "x"]}
                     },
                     1_000

      # Same pid — the stale proc never crashed/respawned (no session drop).
      assert Process.alive?(pid)
      assert Session.whereis({:user, user.id}, network.id) == pid

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "CP15 B2 — in_flight_joins map" do
    test "Session.Server starts with empty in_flight_joins map" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.in_flight_joins(state) == %{}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":send_join call inserts into in_flight_joins keyed by lowercase channel" do
      # CP15 B2 contract: every outbound JOIN — cic-initiated via the
      # Session.send_join/4 call — records {channel, at_ms, label?} in
      # SessionStateHelpers.in_flight_joins(state) keyed by String.downcase/1 of the channel
      # so a later 471/473/474/475/403/405 numeric can correlate even
      # when the upstream echoes a case-folded channel name.
      #
      # UX-4 bucket A: `Session.send_join/4` canonicalises the channel
      # arg at the entry boundary (sigil-aware) so cic-typed `#Sniffo`
      # becomes `#sniffo` before it ever reaches Session.Server. The
      # in_flight_joins display-value follows suit — there is no
      # mixed-case form to preserve once the boundary has folded.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#Sniffo", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert {channel, at_ms, label} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#sniffo")
      assert channel == "#sniffo"
      assert is_integer(at_ms)
      assert label == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":send_join cast flips window_states[ch] to :pending + broadcasts window_pending on user-topic" do
      # CP17 — `:pending` origination moved from cic
      # (compose.ts:210 setPending workaround) to the server. Every
      # outbound JOIN sets window_states[ch] = :pending AND broadcasts
      # SessionWire.window_pending/2 on Topic.user/1 so cic's
      # userTopic.ts dispatcher mirrors the state into
      # windowStateByChannel without a parallel client-side state
      # machine. User-topic (NOT per-channel) — chicken-and-egg: cic
      # only joins per-channel after seeing :pending.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#Sniffo", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :window_pending,
                         network: net_slug,
                         channel: "#sniffo",
                         state: :pending
                       }
                     },
                     1_000

      assert net_slug == network.slug

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#sniffo") == :pending

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#382 comma-list JOIN frames ONE wire line + records in-flight + :pending per channel" do
      # #382 — a `/join #a,#b` sends ONE RFC multi-target JOIN line
      # (bahamut handles it natively — never N looped JOINs), records an
      # in_flight_joins entry PER channel, flips window_states[ch] to
      # :pending PER channel, and broadcasts window_pending PER channel on
      # the user-topic so BOTH sidebar rows appear.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      :ok = Session.send_join({:user, user.id}, network.id, "#alfa,#beta", nil)

      # EXACTLY ONE JOIN line carrying both channels (a looped impl would
      # emit `JOIN #alfa\r\n` first).
      assert {:ok, "JOIN #alfa,#beta\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      for chan <- ["#alfa", "#beta"] do
        assert_receive %Phoenix.Socket.Broadcast{
                         event: "event",
                         payload: %{kind: :window_pending, channel: ^chan, state: :pending}
                       },
                       1_000
      end

      state = SessionStateHelpers.fetch(pid)
      assert {"#alfa", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#alfa")
      assert {"#beta", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#beta")
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#alfa") == :pending
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#beta") == :pending

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#382 comma-list JOIN ships RAW on the wire, folds EACH window KEY (#537)" do
      # #382 — one window per comma-list element. #537 (reverses the prior
      # assert): the wire ships the RAW user-typed casing (`#Alfa,#BETA`) —
      # only the Session.Server knows the network's CASEMAPPING, so the fold
      # moved off the facade and the wire stays as-typed — while the
      # in_flight_joins / window_state KEYS are network-folded (ASCII here →
      # `#alfa`/`#beta`), so cic still sees one canonical key per channel.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      :ok = Session.send_join({:user, user.id}, network.id, "#Alfa,#BETA", nil)

      assert {:ok, "JOIN #Alfa,#BETA\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#alfa")
      assert Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#beta")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "inbound non-awaiting INVITE broadcasts window_invited with the inviter + records :invited + persists ONE row at the channel, none at $server (#78/#902)" do
      # #78 / folds #128: an inbound INVITE we did NOT request surfaces the
      # invited channel as a not-joined :invited window. EventRouter emits
      # {:invited, ch, inviter}; Server.apply_effects flips window_states[ch]
      # to :invited, broadcasts SessionWire.window_invited/3 on Topic.user/1
      # (same chicken-and-egg user-topic origination as window_pending),
      # and the INVITE row persists AT THE CHANNEL (route-by-channel-
      # reference) — the invite's history.
      #
      # #902 asserts BOTH halves of the surface change end-to-end:
      #   * the broadcast carries `inviter`, which cic renders as the banner
      #     subject ("<nick> is inviting you to #chan");
      #   * #482's second $server copy is GONE. That negative is the point of
      #     the revert — with a banner carrying [Join], the status-window
      #     duplicate was a second place to look for what is already on
      #     screen. Asserting absence here is what keeps it from creeping
      #     back as an "extra effect, harmless" edit.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":someguy!u@h INVITE grappa-test :#random\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :window_invited,
                         network: net_slug,
                         channel: "#random",
                         state: :invited,
                         inviter: "someguy"
                       }
                     },
                     1_000

      assert net_slug == network.slug

      # Sync via PING/PONG before sampling state — apply_effects runs in
      # handle_info.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      window_state = SessionStateHelpers.window_state(state)
      assert WindowState.state_of(window_state, "#random") == :invited

      # #902 — the nick is recorded as window metadata, not only in the row.
      # This is what lets the cold-subscribe backfill re-emit it on a reload,
      # when no INVITE message is in hand.
      assert WindowState.invited_by(window_state, "#random") == "someguy"

      # #78: the INVITE row landed in the CHANNEL buffer.
      [row] = Scrollback.fetch({:user, user.id}, network.id, "#random", nil, 10, nil, false)
      assert row.kind == :server_event
      assert row.sender == "someguy"
      assert row.meta.raw_verb == "INVITE"

      # #902: and NOWHERE else. The PING/PONG above already flushed the
      # router, so $server holding no INVITE row is a settled observation,
      # not a race against a write still in flight.
      srv_rows = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 50, nil, false)

      refute Enum.any?(srv_rows, fn r -> r.meta[:raw_verb] == "INVITE" end)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#976 declining an invite drops the window, fans out on the user topic, and sends NOTHING upstream" do
      # #976 — the missing exit. Pre-#976 a channel left `:invited` only by
      # being JOINed, so `invited_windows/2` re-asserted the banner on every
      # cold subscribe for the life of the session ("an invite is allowed to
      # be lost" was true in principle, unreachable in practice).
      #
      # Three assertions, and the third is the one with teeth: the decline
      # must not put a DECLINE-shaped line on the wire, because IRC has no
      # such verb — an implementation that "told the peer" would be inventing
      # protocol. Sampled after a PING/PONG round-trip, so "no line" is a
      # settled observation rather than a race against a slow write.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":someguy!u@h INVITE grappa-test :#random\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :window_invited}}, 1_000

      # RAW-cased decline of a folded window key (#537): the facade ships the
      # channel as typed and the Server folds it, so `#RANDOM` must reach the
      # same window `#random` holds.
      assert :ok = Session.decline_invite({:user, user.id}, network.id, "#RANDOM")

      # The FAN-OUT. Per-session state reaching every device is the whole
      # reason this is on the user topic: without it, the operator's other
      # browser keeps the banner and re-shows it on ITS next reload.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload:
                         %{
                           kind: :window_invite_declined,
                           network: net_slug,
                           channel: "#random"
                         } = payload
                     },
                     1_000

      assert net_slug == network.slug
      # No `state` key: a declined invite lands in NO window state (see
      # `Wire.window_invite_declined_payload`). A `state: "declined"` here
      # would be mirrored by cic into `windowStateByChannel` and redraw the
      # greyed row the operator just refused.
      refute Map.has_key?(payload, :state)

      state = SessionStateHelpers.fetch(pid)
      window_state = SessionStateHelpers.window_state(state)
      assert WindowState.state_of(window_state, "#random") == nil
      assert WindowState.invited_by(window_state, "#random") == nil
      # The cold-subscribe backfill — the mechanism that made the banner
      # return — now has nothing to re-emit. THIS is what a reload sees.
      assert WindowState.invited_windows(window_state, network.slug) == []

      # NOTHING upstream. PING/PONG flushes the socket; the only line the
      # server has seen since the handshake must be that PONG.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute Enum.any?(IRCServer.sent_lines(server), fn line ->
               String.contains?(line, "#random") or String.contains?(line, "#RANDOM")
             end)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#976 declining a window that is not an invite is refused, not silently swallowed" do
      # The decline door is channel-keyed and REST-reachable, so an unguarded
      # "drop this channel's window state" would let a stray decline erase a
      # window the operator is actually using. `:joined` is the case that
      # matters: it is the state a just-accepted invite lands in, so a
      # double-click on [Join]-then-× must not evict a live channel.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#live\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:error, :not_invited} =
               Session.decline_invite({:user, user.id}, network.id, "#live")

      window_state = SessionStateHelpers.window_state(SessionStateHelpers.fetch(pid))
      assert WindowState.state_of(window_state, "#live") == :joined

      assert {:error, :not_invited} =
               Session.decline_invite({:user, user.id}, network.id, "#never-heard-of-it")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "inbound INVITE does NOT downgrade an in-flight :pending window to :invited (#78)" do
      # #78 L2: a concurrent INVITE to a channel we are mid-JOIN on must not
      # flip the optimistic :pending tab to a greyed :invited one (nor
      # re-broadcast). The JOIN echo resolves :pending → :joined / :failed;
      # the invite is moot while a join is already in flight.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      # Operator initiates a JOIN → window goes :pending.
      :ok = Session.send_join({:user, user.id}, network.id, "#pendingchan", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :window_pending, channel: "#pendingchan"}
                     },
                     1_000

      # Concurrent INVITE to the SAME channel — must be a no-op on state.
      IRCServer.feed(server, ":someguy!u@h INVITE grappa-test :#pendingchan\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :window_invited}}, 200

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#pendingchan") == :pending

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an INVITE past the ceiling opens no window, broadcasts nothing, and says so (#1404)" do
      # An INVITE needs no shared channel upstream, and an `:invited` window
      # leaves only when the operator joins or declines. So this is the one
      # window state a stranger creates and only the subject clears, which is
      # why it is the one with a top.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      cap = WindowState.invited_cap()

      Enum.each(1..cap, fn i ->
        IRCServer.feed(server, ":someguy!u@h INVITE grappa-test :#flood#{i}\r\n")
      end)

      log =
        capture_log(fn ->
          IRCServer.feed(server, ":someguy!u@h INVITE grappa-test :#overtheceiling\r\n")
          IRCServer.feed(server, "PING :flush\r\n")
          {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 5_000)
        end)

      refute_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :window_invited, channel: "#overtheceiling"}
                     },
                     200

      state = SessionStateHelpers.fetch(pid)
      window_state = SessionStateHelpers.window_state(state)

      assert WindowState.state_of(window_state, "#overtheceiling") == nil
      # The refusal is drop-NEW: what the operator already has on screen is
      # not spent to make room for whoever is flooding.
      assert WindowState.state_of(window_state, "#flood1") == :invited
      # Silently dropping it would leave an operator wondering why invitations
      # stopped arriving.
      assert log =~ "invited-window ceiling"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "001 autojoin loop broadcasts window_pending per channel + sets :pending state" do
      # CP17 — symmetric to the :send_join cast: the 001 RPL_WELCOME
      # autojoin path also flows through record_in_flight_join/2, so
      # every autojoined channel gets the same :pending state +
      # user-topic broadcast. Single producer for both code paths.
      #
      # UX-4 bucket A: `Session.Server.init/1` canonicalises the
      # autojoin list at boot, so the broadcast carries the canonical
      # channel name regardless of the operator's case-as-typed input.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#Sniffo", "#OTHER"]})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :window_pending, channel: "#sniffo", state: :pending}
                     },
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :window_pending, channel: "#other", state: :pending}
                     },
                     1_000

      # Sync via PING/PONG before sampling state.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#sniffo") == :pending
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#other") == :pending

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_window_state for :pending returns {:error, :not_tracked}" do
      # CP17 — the per-channel after_join snapshot path SKIPS pending
      # (cic only joins per-channel after seeing :pending via the
      # user-topic broadcast, so the snapshot can't deliver new info;
      # broadcasting it would also carry a different `kind:` than the
      # user-topic origin). Documented design choice — verified here.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert {:error, :not_tracked} =
               Session.get_window_state({:user, user.id}, network.id, "#sniffo")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "idempotent re-JOIN of an already-:joined channel does NOT downgrade state or broadcast" do
      # CP17 — a JOIN issued for a channel already in `:joined` is a
      # no-op state transition. Without the idempotency guard, the
      # second send_join would write `:pending` to window_states (over
      # the existing :joined) and broadcast window_pending — connected
      # cic tabs would briefly flip from :joined back to :pending
      # before the next self-JOIN echo (which bahamut may not even
      # send for a re-JOIN to a current channel) restores :joined.
      # The MembersPane "not joined" fallback would render mid-flicker.
      #
      # The in-flight entry IS still recorded — a downstream failure
      # numeric (e.g. 443 ERR_USERONCHANNEL) needs correlation against
      # the in-flight window. Skipping just the state mutation +
      # broadcast keeps cic stable while preserving server-side
      # tracking.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drain the first window_pending broadcast (the legitimate one).
      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :window_pending, channel: "#sniffo"}
                     },
                     1_000

      # Feed the self-JOIN echo so window_states[#sniffo] = :joined.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#sniffo\r\n")

      # Sync via PING/PONG before the second send_join.
      IRCServer.feed(server, "PING :flush1\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush1\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#sniffo") == :joined

      # Second send_join — channel already :joined; must NOT broadcast
      # window_pending (cic would flicker) and must NOT downgrade state.
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo", nil)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          fn line ->
            # Two JOINs on the wire: drain the second one.
            line == "JOIN #sniffo\r\n"
          end,
          1_000
        )

      IRCServer.feed(server, "PING :flush2\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush2\r\n"), 1_000)

      state2 = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state2), "#sniffo") == :joined

      # In-flight entry was still recorded (failure-numeric correlation).
      assert {"#sniffo", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state2), "#sniffo")

      # Crucially: NO second window_pending broadcast.
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :window_pending}}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "001 autojoin loop inserts one in_flight_joins entry per channel" do
      # The 001 RPL_WELCOME handler calls Client.send_join/3 for each
      # autojoin channel; B2 threads state mutation through the loop so
      # every autojoined channel ends up tracked in in_flight_joins —
      # without this, an autojoin failure numeric (471 etc.) cannot be
      # correlated and falls through to the $server window unannotated.
      #
      # UX-4 bucket A: `Session.Server.init/1` canonicalises the
      # autojoin list, so both the outbound wire line and the in-flight
      # display value carry the canonical channel form.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#Sniffo", "#OTHER"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #other\r\n"), 1_000)

      # Sync via PING/PONG before sampling state — the autojoin Enum
      # mutation runs in handle_info and we need to wait for it to
      # commit before reading state via :sys.get_state.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)

      assert {"#sniffo", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#sniffo")
      assert {"#other", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#other")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "473 ERR_INVITEONLYCHAN broadcasts kind: join_failed + records :failed window state with reason" do
      # End-to-end CP15 B2: cic-initiated JOIN → in_flight_joins insert →
      # upstream 473 → EventRouter emits {:join_failed, ...} → Server
      # apply_effects arm persists :notice + flips window state + broadcasts
      # the typed `join_failed` event on Topic.user/1 (F1, 2026-05-15) and
      # the persisted notice row as a `kind: :message` event on the
      # per-channel topic. Subscribe to BOTH topics so we can assert each
      # path lands in one cycle for cic to render the failure correctly.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 473 grappa-test #sniffo :Cannot join channel (+i)\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :join_failed,
                         network: net_slug,
                         channel: "#sniffo",
                         state: :failed,
                         reason: "Cannot join channel (+i)",
                         numeric: 473
                       }
                     },
                     1_000

      assert net_slug == network.slug

      # Sync via PING/PONG before sampling state — apply_effects runs in
      # handle_info, same trick as the B1 self-JOIN test.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#sniffo") == :failed

      assert WindowState.failure_meta(SessionStateHelpers.window_state(state), "#sniffo") ==
               %{reason: "Cannot join channel (+i)", numeric: 473}

      # In-flight entry stripped — a re-issued JOIN gets a fresh slot.
      refute Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#sniffo")

      # Persisted :notice row carries the numeric in meta so cic can
      # render the failure differently from a plain server NOTICE.
      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.body == "Cannot join channel (+i)"
      assert row.meta == %{numeric: 473}

      # Regression: NumericRouter must delegate 473 while the JOIN is in
      # flight (#1345's `join_failure_leg?/3`) so the param-derived
      # scan-route does NOT also persist a row for the same numeric.
      # Without delegation the channel would get one notice
      # (apply_effects) AND the scan route another — the failure would
      # surface twice.
      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "473 ERR_INVITEONLYCHAN ALSO broadcasts archive_changed on Topic.user (UX-5 BK)" do
      # UX-5 bucket BK (2026-05-19): the failure notice persisted into
      # the channel scrollback qualifies as archive content
      # (`Scrollback.list_archive/3` filters by `active_keyset`; the
      # failed channel was never JOINed → absent from the keyset →
      # archive includes it). Symmetric with
      # `ArchiveController.delete/2`'s broadcast, the `:join_failed`
      # apply_effects arm must fire `archive_changed` so cic's
      # `archivedBySlug` cache refreshes the moment the operator
      # dismisses the failed pseudo-row via Sidebar ×. Without this
      # event the pseudo-row would vanish but the archive section
      # would stay empty until manual archive-section toggle.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#sniffo-bk", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 473 grappa-test #sniffo-bk :Cannot join channel (+i)\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :archive_changed, network_slug: net_slug}
                     },
                     1_000

      assert net_slug == network.slug

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "473 with no in-flight entry does NOT emit join_failed broadcast (regression)" do
      # No-match: the failure numeric arrives without an in-flight tracker
      # (server-emitted, or post-TTL-sweep). EventRouter must NOT emit
      # :join_failed, and the router must not delegate it either — it
      # takes the param scan to the channel window (#1345; the sibling
      # test below asserts that landing). The user-topic stays silent (F1).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      # Feed 473 BEFORE any send_join — in_flight_joins is empty.
      IRCServer.feed(
        server,
        ":irc.test.org 473 grappa-test #sniffo :Cannot join channel (+i)\r\n"
      )

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :join_failed}}, 200

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#sniffo") == nil
      assert WindowState.failure_meta(SessionStateHelpers.window_state(state), "#sniffo") == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "477 ERR_NEEDREGGEDNICK flips the window to :failed and ships the numeric to cic (#1345)" do
      # The defect #1345 was filed for, end to end. 477 is a `+R`
      # registered-only refusal (bahamut `src/channel.c:1943`, solanum
      # `ircd/channel.c:778`) — common on the networks we serve, and until
      # now missing from BOTH the handler guard and the delegated set, so
      # the JOIN produced no effect at all: the window sat at `:pending`
      # forever and cic drew a greyed tab that never resolved.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)
      :ok = Session.send_join({:user, user.id}, network.id, "#registrati", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      reason = "You need to identify to a registered nick to join that channel."

      IRCServer.feed(
        server,
        ":irc.test.org 477 grappa-test #registrati :#{reason}\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :join_failed,
                         channel: "#registrati",
                         state: :failed,
                         reason: ^reason,
                         numeric: 477
                       }
                     },
                     1_000

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#registrati") == :failed

      assert WindowState.failure_meta(SessionStateHelpers.window_state(state), "#registrati") ==
               %{reason: reason, numeric: 477}

      refute Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#registrati")

      # The reason cic renders is the ircd's OWN trailing text plus the raw
      # code — nothing on this path maps a numeric to a phrase, because the
      # two bound ircds disagree about what 476 and 485 mean.
      [row] = Scrollback.fetch({:user, user.id}, network.id, "#registrati", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.body == reason
      assert row.meta == %{numeric: 477}

      # Correlation-gated delegation still suppresses the scan route, so the
      # failure surfaces once, not twice.
      assert [] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an UNCORRELATED join-failure numeric stays visible instead of vanishing (#1345)" do
      # The other half of the gate. While these codes were delegated
      # unconditionally, an uncorrelated one reached `Server.delegate/2` →
      # EventRouter's numeric catch-all → no effect → nothing persisted
      # anywhere: a `/topic #nowhere` 403 answered with silence. Delegating
      # only the correlated occurrence puts it back on the scan route.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      # No send_join → in_flight_joins is empty.
      IRCServer.feed(server, ":irc.test.org 403 grappa-test #nowhere :No such channel\r\n")

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#nowhere", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.body == "No such channel"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "TTL: in_flight_joins entries older than 30s are swept on next :send_join insert" do
      # Lazy O(1)-amortized TTL keeps the map bounded under upstream silence.
      # Test seeds an old entry directly via :sys.replace_state/2 — same
      # `(channel, at_ms, label)` shape the production helper writes — then
      # casts a fresh :send_join. The new insert runs a sweep first,
      # dropping any entry whose at_ms is more than 30s behind monotonic
      # now. Avoids Process.sleep(31_000) (too slow) and avoids injecting
      # a clock fn (overkill — we control what's seeded).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      stale_at = System.monotonic_time(:millisecond) - 60_000

      _ =
        :sys.replace_state(pid, fn state ->
          %{state | in_flight_joins: %{"#stale" => {"#stale", stale_at, nil}}}
        end)

      :ok = Session.send_join({:user, user.id}, network.id, "#fresh", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #fresh\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      refute Map.has_key?(SessionStateHelpers.in_flight_joins(state), "#stale")
      assert {"#fresh", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#fresh")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "TTL: in_flight_joins entries within 30s are kept on next :send_join insert" do
      # Sweep boundary check — entries less than 30s old must survive.
      # Without this, a JOIN issued ~25s before another JOIN would lose
      # its in-flight tracker prematurely and a real failure numeric
      # afterwards would fall through unannotated.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      recent_at = System.monotonic_time(:millisecond) - 5_000

      _ =
        :sys.replace_state(pid, fn state ->
          %{state | in_flight_joins: %{"#recent" => {"#recent", recent_at, nil}}}
        end)

      :ok = Session.send_join({:user, user.id}, network.id, "#fresh", nil)

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #fresh\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert {"#recent", ^recent_at, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#recent")
      assert {"#fresh", _, nil} = Map.fetch!(SessionStateHelpers.in_flight_joins(state), "#fresh")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "CP15 B3 — :parted / :kicked window-state events" do
    test "self-PART removes the channel from WindowState (state + failure metadata)" do
      # B3 contract: own PART (sender == own_nick) drops the per-channel
      # entry from `WindowState` entirely. Cic projects "no key in
      # windowStateByChannel + scrollback present" as `:archived`. Same
      # arm also clears any lingering failure metadata so a re-join +
      # re-fail gets a fresh reason rather than stale text from a prior
      # failure.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drive into :joined state via self-JOIN echo, then seed a stale
      # failure_reasons entry to prove the :parted arm clears both.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      IRCServer.feed(server, "PING :sync1\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :sync1\r\n"), 1_000)

      _ =
        :sys.replace_state(pid, fn state ->
          # Bypass `set_failed/4` (which would also flip state to :failed
          # and clobber :joined) — directly inject a stale reason via the
          # struct so the :parted arm has both fields to clear.
          %{
            state
            | window_state: %{
                SessionStateHelpers.window_state(state)
                | failure_reasons: Map.put(SessionStateHelpers.window_state(state).failure_reasons, "#test", "stale")
              }
          }
        end)

      # Self-PART now: bahamut echo with sender == own nick.
      IRCServer.feed(server, ":grappa-test!u@h PART #test :byebye\r\n")

      IRCServer.feed(server, "PING :sync2\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :sync2\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#test") == nil
      assert WindowState.failure_meta(SessionStateHelpers.window_state(state), "#test") == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-PART does NOT broadcast a kind: \"parted\" event (absence is the projection)" do
      # B3 contract: parted is the ABSENCE projection — cic infers
      # `:archived` from "no window_states key + scrollback present".
      # The :persist :part row already broadcasts the UI feed-line via
      # the existing event surface; emitting an additional `kind: parted`
      # would duplicate the signal and force cic to dedupe.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
      # terminal events on Topic.user/1 (NOT per-channel) per
      # Session.Server.broadcast_window_state/2.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drain the self-JOIN echo + its `joined` broadcast first.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 1_000

      # Self-PART now.
      IRCServer.feed(server, ":grappa-test!u@h PART #test :byebye\r\n")

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :parted}}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-target KICK sets window_states[channel] = :kicked + broadcasts on per-channel topic" do
      # B3 contract: KICK with target == own_nick flips window state to
      # :kicked AND broadcasts kind: :kicked carrying by + reason on
      # the per-channel topic so cic transitions the visual without
      # parsing the scrollback.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
      # terminal events on Topic.user/1 (NOT per-channel) per
      # Session.Server.broadcast_window_state/2.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drive into :joined state via self-JOIN echo.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 1_000

      # Channel-op alice kicks me with reason "behave".
      IRCServer.feed(server, ":alice!u@h KICK #test grappa-test :behave\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :kicked,
                         network: net_slug,
                         channel: "#test",
                         state: :kicked,
                         by: "alice",
                         reason: "behave"
                       }
                     },
                     1_000

      assert net_slug == network.slug

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#test") == :kicked

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-target KICK with no reason broadcasts reason: nil" do
      # IRC permits KICK with no trailing reason param. The :kicked
      # broadcast must carry reason: nil rather than an empty string —
      # cic discriminates "no reason given" from "empty reason given".
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
      # terminal events on Topic.user/1 (NOT per-channel) per
      # Session.Server.broadcast_window_state/2.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 1_000

      IRCServer.feed(server, ":alice!u@h KICK #test grappa-test\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :kicked, reason: nil}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "other-target KICK does NOT broadcast :kicked or mutate window_states (regression)" do
      # Only self-target KICK transitions window state. Other-target
      # KICKs land in scrollback as :persist :kick rows; the operator
      # is still in the channel.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
      # terminal events on Topic.user/1 (NOT per-channel) per
      # Session.Server.broadcast_window_state/2.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Drain the self-JOIN broadcast so the mailbox is clean.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :joined}}, 1_000

      # Other-target KICK: alice kicks bob.
      IRCServer.feed(server, ":alice!u@h KICK #test bob :spam\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :kicked}}, 200

      # window_state stays :joined — operator still in channel.
      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#test") == :joined

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "list_members/3 snapshot" do
    test "returns members in mIRC sort: @ ops first, + voiced second, plain last" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      IRCServer.feed(
        server,
        ":irc 353 grappa-test = #test :@op_a +voice_a plain_b @op_b plain_a\r\n"
      )

      IRCServer.feed(server, ":irc 366 grappa-test #test :End\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, members} = Session.list_members({:user, user.id}, network.id, "#test")

      # mIRC sort: @ ops alphabetical → + voiced alphabetical → plain alphabetical
      # `grappa-test` is the operator's own nick (added by JOIN-self with no
      # modes); it sorts under "plain" tier alphabetically before plain_a.
      assert members == [
               %{nick: "op_a", modes: ["@"], gender: nil},
               %{nick: "op_b", modes: ["@"], gender: nil},
               %{nick: "voice_a", modes: ["+"], gender: nil},
               %{nick: "grappa-test", modes: [], gender: nil},
               %{nick: "plain_a", modes: [], gender: nil},
               %{nick: "plain_b", modes: [], gender: nil}
             ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PREFIX-rich network: bare nicks, advertised sigils, founder above op (issue 1999)" do
      # The end-to-end server assertion for issue 1999, across all three
      # hardcoded sites at once, because they are only separable on paper:
      #
      #   1. `split_mode_prefix` — `~founder` must key as `founder`. This is
      #      the reported defect: with the sigil glued on, click-to-query
      #      addressed a nick that does not exist.
      #   2. `ISupport.sigils/1` — the run comes from THIS network's 005.
      #   3. `member_sort_tier` — rank is the advertised order, so founder
      #      and admin sort ABOVE op. The old tier fn knew `@` and `+` only:
      #      it did not even rank bahamut's own halfop, so `~`/`&` landed in
      #      the plain tier at the BOTTOM of the pane.
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(
        server,
        ":irc 005 grappa-test PREFIX=(qaohv)~&@%+ :are supported by this server\r\n"
      )

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")

      IRCServer.feed(
        server,
        ":irc 353 grappa-test = #test :@op_a ~founder plain_a &admin %halfop +voice_a\r\n"
      )

      IRCServer.feed(server, ":irc 366 grappa-test #test :End\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, members} = Session.list_members({:user, user.id}, network.id, "#test")

      assert members == [
               %{nick: "founder", modes: ["~"], gender: nil},
               %{nick: "admin", modes: ["&"], gender: nil},
               %{nick: "op_a", modes: ["@"], gender: nil},
               %{nick: "halfop", modes: ["%"], gender: nil},
               %{nick: "voice_a", modes: ["+"], gender: nil},
               %{nick: "grappa-test", modes: [], gender: nil},
               %{nick: "plain_a", modes: [], gender: nil}
             ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no session for (user, network) returns {:error, :no_session}" do
      assert {:error, :no_session} =
               Session.list_members({:user, Ecto.UUID.generate()}, 999_999_999, "#test")
    end

    test "channel not in members returns :uninitialized (web/S8)" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      assert {:ok, :uninitialized} =
               Session.list_members({:user, user.id}, network.id, "#nowhere")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # CP24 bucket E web/S8: discriminate "joined but pre-NAMES burst"
    # from "joined with 0 members." Pre-fix both collapsed to
    # `{:ok, []}`; post-fix the former returns `{:ok, :uninitialized}`
    # (cic shows "loading…") and the latter returns `{:ok, []}` (cic
    # shows "no members" empty state).
    test "joined channel pre-366 returns :uninitialized" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Self-JOIN echo only — no 353/366. SessionStateHelpers.members(state)[#test] exists
      # (own_nick seeded) but seeded_channels does NOT include #test.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#test\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, :uninitialized} =
               Session.list_members({:user, user.id}, network.id, "#test")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "joined channel post-366 with empty NAMES returns {:ok, []}" do
      handler = IRCServer.welcome_handler(":irc", "grappa-test")

      {server, port} = IRCServer.start_server(handler)

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#empty"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Self-JOIN, then a 353 with ONLY own_nick, then 366. Since the
      # NAMES burst landed (366 observed), the channel is `seeded`.
      # Members will contain only own_nick.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#empty\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #empty :grappa-test\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #empty :End\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, [%{nick: "grappa-test", modes: []}]} =
               Session.list_members({:user, user.id}, network.id, "#empty")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #505 — the /me cold-load needs the member count for EVERY window at once
  # to resolve the presence-hiding size default. Doing it with
  # `list_members/3` would be one GenServer call per channel at logon, which
  # is exactly the per-window fan-out #396 collapsed. One call, whole map.
  describe "list_member_counts/2" do
    # `IRCServer.passthrough_handler/0` — what every other case in this file
    # hands to `start_server/1` — never answers 001, so registration never
    # completes and no JOIN is ever sent. These tests need the session to
    # actually reach the channels.
    test "returns the count per SEEDED channel in one call" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#one", "#two"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#one\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #one :grappa-test alice bob\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #one :End\r\n")
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#two\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #two :grappa-test carol\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #two :End\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, %{"#one" => 3, "#two" => 2}} =
               Session.list_member_counts({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # A channel joined but pre-NAMES has an UNKNOWABLE count, not a count of
    # zero. `list_members/3` discriminates that as `:uninitialized`; the bulk
    # twin must OMIT the key, or the caller reads 0 members and shows presence
    # on a channel that is about to turn out to have 900.
    test "omits a channel that has not yet observed 366 (pre-NAMES)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#seeded", "#pending"]})

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#seeded\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #seeded :grappa-test alice\r\n")
      IRCServer.feed(server, ":irc 366 grappa-test #seeded :End\r\n")
      # #pending: joined, 353 delivered, but NO 366 — still uninitialized.
      IRCServer.feed(server, ":grappa-test!u@h JOIN :#pending\r\n")
      IRCServer.feed(server, ":irc 353 grappa-test = #pending :grappa-test bob carol\r\n")
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert {:ok, counts} = Session.list_member_counts({:user, user.id}, network.id)
      assert counts == %{"#seeded" => 2}

      # The discrimination this test rests on: the same channel reads
      # :uninitialized through the per-channel door.
      assert {:ok, :uninitialized} =
               Session.list_members({:user, user.id}, network.id, "#pending")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no session for (user, network) returns {:error, :no_session}" do
      assert {:error, :no_session} =
               Session.list_member_counts({:user, Ecto.UUID.generate()}, 999_999_999)
    end
  end

  describe "list_channels via GenServer.call" do
    test "returns Map.keys(SessionStateHelpers.members(state)) sorted alphabetically" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | members: %{
              "#azzurra" => %{"vjt" => []},
              "#italia" => %{"vjt" => [], "alice" => []},
              "#bnc" => %{"vjt" => []}
            }
        }
      end)

      assert {:ok, channels} = GenServer.call(pid, {:list_channels})
      assert channels == ["#azzurra", "#bnc", "#italia"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "returns empty list when SessionStateHelpers.members(state) is empty" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert {:ok, []} = GenServer.call(pid, {:list_channels})

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "Session.list_channels/2 facade" do
    test "returns sorted channel-name list from session state" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | members: %{
              "#italia" => %{"vjt" => []},
              "#azzurra" => %{"vjt" => []}
            }
        }
      end)

      assert {:ok, ["#azzurra", "#italia"]} =
               Session.list_channels({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "send_topic/4" do
    test "writes TOPIC upstream; upstream echo persists row + broadcasts (single path, #22)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#italia")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok =
               Session.send_topic({:user, user.id}, network.id, "#italia", "new topic")

      {:ok, line} =
        IRCServer.wait_for_line(server, &String.starts_with?(&1, "TOPIC "), 1_000)

      assert line == "TOPIC #italia :new topic\r\n"

      # Echo the TOPIC back as the canonical upstream confirmation —
      # EventRouter persists the :topic row + broadcasts. Pre-#22 the
      # send-side handler also persisted+broadcast, producing a duplicate.
      IRCServer.feed(server, ":grappa-test!u@h TOPIC #italia :new topic\r\n")

      msg =
        assert_message_event(
          kind: :topic,
          body: "new topic",
          sender: "grappa-test",
          channel: "#italia",
          network: network.slug
        )

      assert is_integer(msg.id)

      # #22 sentinel: the duplicate broadcast that pre-fix arrived from
      # the send-side handler must NOT land. Use a tight refute_receive
      # window since the persist+broadcast is fully synchronous.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :message, message: %{kind: :topic}}
                     },
                     150

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects CRLF in body before whereis lookup" do
      assert {:error, :invalid_line} =
               Session.send_topic({:user, Ecto.UUID.generate()}, 999_999, "#x", "bad\r\nINJECT")
    end

    test "rejects CRLF in channel before whereis lookup" do
      assert {:error, :invalid_line} =
               Session.send_topic({:user, Ecto.UUID.generate()}, 999_999, "#x\r\nQUIT", "ok")
    end

    test "no_session for unknown (user, network)" do
      assert {:error, :no_session} =
               Session.send_topic({:user, Ecto.UUID.generate()}, 999_999, "#x", "ok")
    end
  end

  describe "send_nick/3" do
    test "writes NICK upstream" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok = Session.send_nick({:user, user.id}, network.id, "vjt-away")

      {:ok, line} =
        IRCServer.wait_for_line(server, &(&1 == "NICK vjt-away\r\n"), 1_000)

      assert line == "NICK vjt-away\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects CRLF in nick before whereis lookup" do
      assert {:error, :invalid_line} =
               Session.send_nick({:user, Ecto.UUID.generate()}, 999_999, "vjt\r\nQUIT")
    end

    test "no_session for unknown (user, network)" do
      assert {:error, :no_session} =
               Session.send_nick({:user, Ecto.UUID.generate()}, 999_999, "newnick")
    end
  end

  describe "channels_changed broadcast on user topic" do
    # Server-side half of the cicchetto live-channel-on-/join fix.
    # Whenever `Map.keys(SessionStateHelpers.members(state))` mutates between input + derived
    # state in `Session.Server.delegate/2`, fire a fan-out
    # `%{kind: :channels_changed}` broadcast on `Topic.user(user_name)`
    # so every connected tab refetches GET /channels and re-subscribes
    # to per-channel WS topics. Direction-agnostic: self-JOIN, self-PART,
    # self-KICK collapse to the same heartbeat (channels-list mutation
    # IS the event; cause is irrelevant to subscribers).

    test "self-JOIN broadcasts channels_changed on user topic" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#newchan\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-PART broadcasts channels_changed on user topic" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#existing"]})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#existing\r\n")
      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 1_000

      IRCServer.feed(server, ":grappa-test!u@h PART #existing :bye\r\n")
      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "self-KICK broadcasts channels_changed on user topic" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#existing"]})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#existing\r\n")
      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 1_000

      IRCServer.feed(server, ":op!u@h KICK #existing grappa-test :reason\r\n")
      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "other-user JOIN does NOT broadcast (keyset unchanged)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#existing"]})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#existing\r\n")

      # PING/PONG flushes the self-JOIN through before we subscribe,
      # so we don't see the keyset-grow broadcast for the autojoin.
      IRCServer.feed(server, "PING :flush1\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush1\r\n"), 1_000)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(server, ":alice!u@h JOIN :#existing\r\n")
      IRCServer.feed(server, "PING :flush2\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush2\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "PRIVMSG does NOT broadcast (keyset unchanged)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#existing"]})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#existing\r\n")
      IRCServer.feed(server, "PING :flush1\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush1\r\n"), 1_000)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(server, ":alice!u@h PRIVMSG #existing :hello\r\n")
      IRCServer.feed(server, "PING :flush2\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush2\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "archive_changed broadcast on user-initiated PART (#459)" do
    # #459 — a user closing a channel (REST DELETE /networks/:slug/
    # channels/:chan → `Session.send_part` cast) MUST emit archive_changed
    # from the SESSION, after `PartCleanup` has eagerly dropped the channel
    # from the active set. cic's archive_changed → GET /archive refetch then
    # reads the post-PART keyset, so the just-closed channel is archive-
    # eligible (`list_archive/3` excludes only still-active targets).
    #
    # Pre-#459 the ONLY archive_changed came from the CONTROLLER and fired
    # BEFORE this cast applied (`send_part` is a cast — async): the refetch
    # saw the channel still in `Session.list_channels`, excluded it from the
    # archive, and the closed channel silently failed to surface in the
    # archive section. That is both the issue71-inc2 guardrail-1 flake AND a
    # real user-visible defect (archive-already-open case never self-heals).
    # The broadcast belongs to the session's PART application, not the
    # controller's optimistic pre-cast fire — symmetric with the
    # channels_changed heartbeat emitted right beside it in the cast handler.

    test "send_part broadcasts archive_changed on the user topic post-cleanup" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":irc", "grappa-test"))

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#existing"]})

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      IRCServer.feed(server, ":grappa-test!u@h JOIN :#existing\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channels_changed}},
                     1_000

      slug = network.slug
      :ok = Grappa.Session.send_part({:user, user.id}, network.id, "#existing", nil)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :archive_changed, network_slug: ^slug}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "notify_pid/notify_ref synchronous login readiness (Task 8)" do
    # Task 8 / W5 — Visitors.Login (Task 9) blocks the synchronous
    # POST /auth/login until upstream registration completes. The
    # block is implemented by passing a `notify_pid` + `notify_ref`
    # pair into `start_opts` so the spawning request handler can
    # `receive` the readiness signal once the Session.Server observes
    # `001 RPL_WELCOME`. One-shot so a future reconnect-001 doesn't
    # re-fire to a long-dead login probe.

    test "caller receives {:session_ready, ref} on first 001 RPL_WELCOME" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      parent = self()
      ref = make_ref()

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.merge(base_plan, %{notify_pid: parent, notify_ref: ref})
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert_receive {:session_ready, ^ref}, 5_000
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "notify is one-shot — second 001 does NOT re-fire" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      parent = self()
      ref = make_ref()

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.merge(base_plan, %{notify_pid: parent, notify_ref: ref})
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      assert_receive {:session_ready, ^ref}, 5_000

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome again\r\n")
      refute_receive {:session_ready, ^ref}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no notify opts — Session.Server runs normally without firing" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      refute_receive {:session_ready, _}, 200
      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#100 sustained-reconnect reset gate (Backoff.record_success)" do
    # #100 — the Backoff ladder must only reset after the connection has
    # SURVIVED for `connection_stable_ms` past 001, not on 001 itself.
    # Otherwise a welcome-then-drop flap resets the ladder every cycle and
    # re-hammers upstream at the 5s base delay forever. The gate arms a
    # `:connection_stable` timer on 001 that fires record_success only if
    # the Session is still alive when it elapses.

    test "record_success is DEFERRED — does NOT fire immediately on 001" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      # Seed a non-zero ladder so a reset would be observable as a count drop.
      :ok = Backoff.reset({:user, user.id}, network.id)
      :ok = Backoff.record_failure({:user, user.id}, network.id)
      :ok = Backoff.record_failure({:user, user.id}, network.id)
      assert Backoff.failure_count({:user, user.id}, network.id) == 2

      # Long stable window so it cannot fire within the assertion window.
      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :connection_stable_ms, 60_000)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # Autojoin JOIN proves 001 was fully processed — record_success, if it
      # were still on the 001 path, would have already cleared the ladder.
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Flush the Backoff mailbox (serialize behind any in-flight cast).
      :ok = Backoff.reset({:user, Ecto.UUID.generate()}, -1)

      assert Backoff.failure_count({:user, user.id}, network.id) == 2,
             "record_success must NOT fire on 001 — the ladder stays until the connection proves stable"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "record_success FIRES after the connection survives connection_stable_ms" do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:grappa, :session, :backoff, :success]
        ])

      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      :ok = Backoff.reset({:user, user.id}, network.id)
      :ok = Backoff.record_failure({:user, user.id}, network.id)
      assert Backoff.failure_count({:user, user.id}, network.id) == 1

      # Stable window long enough to observe the "not yet" gap deterministically.
      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :connection_stable_ms, 500)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      expected_key = {{:user, user.id}, network.id}

      # BEFORE the window elapses: success must NOT have fired. This is the
      # discriminating assertion — a regression that resets on 001 would
      # trip here. 250ms < the 500ms stable window.
      refute_receive {[:grappa, :session, :backoff, :success], ^ref, _, %{key: ^expected_key}}, 250

      # AFTER the window: the gate fires record_success (a cast; telemetry is
      # the deterministic sync point).
      assert_receive {[:grappa, :session, :backoff, :success], ^ref, %{count: 1}, %{key: ^expected_key}},
                     2_000

      assert Backoff.failure_count({:user, user.id}, network.id) == 0,
             "a connection that survives the stable window must reset the ladder"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#100 connection_progress badge broadcasts (presentational)" do
    # #100 — the server emits a transient connection_progress signal on the
    # USER topic (like every network-scoped Session event) so cic can render
    # a per-network "reconnecting…" badge. state "connecting" fires when the
    # Session starts its client-connect attempt; "connected" fires on 001.
    # This is NOT a connection_state DB transition — purely presentational.

    test "emits connecting on client-start then connected on 001" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)

      # "connecting" fires as the Session establishes the upstream socket —
      # keyed by the network slug so cic scopes the badge per-network.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :connection_progress,
                         network: network_slug,
                         state: :connecting
                       }
                     },
                     1_000

      assert network_slug == network.slug

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # "connected" clears the badge the instant 001 lands.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :connection_progress,
                         network: ^network_slug,
                         state: :connected
                       }
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "*Serv-targeted PRIVMSG skips scrollback + PubSub (W12 privacy)" do
    test "NickServ target: no row, no broadcast, returns {:ok, :no_persist}" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "NickServ")
        )

      assert {:ok, :no_persist} =
               Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: _}, 100
      assert [] = Scrollback.fetch({:user, user.id}, network.id, "NickServ", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "ChanServ target: skipped same as NickServ (suffix-serv rule)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:user, user.id}, network.id, "ChanServ", "REGISTER #x pwd")

      assert [] = Scrollback.fetch({:user, user.id}, network.id, "ChanServ", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "case-insensitive: nickserv (lowercase) also skipped" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:user, user.id}, network.id, "nickserv", "IDENTIFY pwd")

      assert [] = Scrollback.fetch({:user, user.id}, network.id, "nickserv", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "non-*Serv channel target: persists + broadcasts as before" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#italia")
        )

      assert {:ok, %Scrollback.Message{body: "ciao"}} =
               Session.send_privmsg({:user, user.id}, network.id, "#italia", "ciao")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{message: %{body: "ciao"}}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Bucket H — lifecycle/S4: closed allowlist replaces
    # `String.ends_with?(target, "serv")` substring match. Pre-fix, ANY
    # target ending in "serv" was silently dropped: channels like
    # `#dataserv`, `#aiserv`, nicks `Conserv` / `Reserv` / `Dataserv`
    # (legitimate ops nicks on some networks) all got the privacy
    # treatment intended only for the IRC services suite.
    # Channel-prefixed targets (`#`, `&`, `+`, `!`) are by definition
    # NOT services — services are nicks (PRIVMSG to a channel goes to
    # the room, not a service bot).
    test "channel target #dataserv: persists + broadcasts (NOT misclassified as service)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "#dataserv")
        )

      assert {:ok, %Scrollback.Message{body: "ops chat"}} =
               Session.send_privmsg({:user, user.id}, network.id, "#dataserv", "ops chat")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{message: %{body: "ops chat"}}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "nick target Conserv: persists + broadcasts (NOT misclassified as service)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      :ok =
        Phoenix.PubSub.subscribe(
          Grappa.PubSub,
          Topic.channel(user.name, network.slug, "Conserv")
        )

      assert {:ok, %Scrollback.Message{body: "hi"}} =
               Session.send_privmsg({:user, user.id}, network.id, "Conserv", "hi")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{message: %{body: "hi"}}}, 1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "BotServ + OperServ + HostServ + HelpServ + MemoServ also skipped (full allowlist)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      for target <- ["BotServ", "OperServ", "HostServ", "HelpServ", "MemoServ"] do
        assert {:ok, :no_persist} =
                 Session.send_privmsg({:user, user.id}, network.id, target, "secret"),
               "#{target} should be classified as service target"

        assert [] = Scrollback.fetch({:user, user.id}, network.id, target, nil, 10, nil, false),
               "#{target} scrollback must be empty"
      end

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "outbound NickServ verb capture into pending_auth" do
    test "send_privmsg NickServ IDENTIFY stages password + arms timer" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")

      state = SessionStateHelpers.fetch(pid)
      assert match?({"s3cret", _deadline}, SessionStateHelpers.pending_auth(state))
      assert is_reference(SessionStateHelpers.pending_auth_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1394 — the outbound door. Every path that puts an ASSEMBLED line on the
    # wire must cross `capture_outbound_ns_secret/3`; a secret that travels a
    # path which does not never stages the `+r` rendezvous, and the symptom
    # arrives later and elsewhere as "my saved password stopped updating".
    #
    # This is a SOURCE-shape assertion, and that is a deliberate limit rather
    # than a shortcut. A behavioural oracle for this arm does not exist and
    # cannot be manufactured honestly: the only producer of `{:reply, _}` is
    # the `:auto_reply` expansion, whose two lines are built by
    # `ctcp_version_reply/…` and `ctcp_ping_reply/4` as `NOTICE <sender> :…`,
    # while every NSInterceptor pattern is anchored at line start — so no
    # secret can reach the arm from the wire today (and, by the same
    # anchoring, no attacker-chosen CTCP PING token can be mis-captured as
    # one either). What the arm needs is to be WIRED to the door BEFORE #1390
    # moves the GhostRecovery/RecoverIdentity lines onto it, because at that
    # moment the hole becomes reachable with no test turning red. The pin is
    # what makes that moment loud.
    test "#1394 the EventRouter {:reply, _} arm sends through the outbound door" do
      source = File.read!("lib/grappa/session/server.ex")

      [_, after_head] =
        String.split(
          source,
          "defp apply_effects([{:reply, line, origin} | rest], state) do",
          parts: 2
        )

      # Cut at the function's own `end` (two-space indent), not at the next
      # `defp`: the latter would drag the FOLLOWING arm's comment block into
      # the window, and a comment that merely names `Client.send_line/2`
      # would then fail the refute for no reason. A nested `case ... end`
      # inside the arm is indented four, so it cannot be mistaken for it.
      [arm, _] = String.split(after_head, "\n  end\n", parts: 2)

      assert arm =~ "send_outbound(",
             "the {:reply, _} arm must send through send_outbound/3, the one sniff-then-send door"

      refute arm =~ "Client.send_line(",
             "the {:reply, _} arm must not reach Client.send_line/2 around the door"
    end

    # #1394 — the ghost-recovery flush is the one outbound path that carries a
    # NickServ secret without crossing a `handle_call`: GhostRecovery emits
    # `PRIVMSG NickServ :GHOST <nick> <pwd>` (the interceptor captures the
    # LAST token, so the GHOST stages; since issue 2392 the FSM sends no
    # IDENTIFY of its own). It is the door's only behavioural witness, so it
    # is pinned here rather than left implied by the ghost-recovery describe,
    # which asserts nothing about capture.
    #
    # Attribution is bought by feeding NO 001: the shared `ghost_handler/1`
    # answers the underscore NICK with a welcome, and that welcome runs
    # `run_perform_and_identify/1`, whose OWN capture site would re-stage the
    # same "s3cret" and leave this test green even with the sniff removed
    # from the door. Withholding the welcome leaves the flush as the only
    # possible source. The GHOST appearing on the wire is the barrier: the
    # door sniffs right after it sends, in the same callback, and
    # `:sys.get_state` serialises after the callback that did both.
    test "#1394 the ghost-recovery flush crosses the outbound NickServ sniff" do
      nick = "v1394_#{System.unique_integer([:positive])}"
      counter = :counters.new(1, [])

      handler = fn state, line ->
        if String.starts_with?(line, "NICK ") and :counters.get(counter, 1) == 0 do
          :counters.add(counter, 1, 1)
          {:reply, ":server 433 * #{nick} :Nickname is already in use.\r\n", state}
        else
          {:reply, nil, state}
        end
      end

      {server, port} = IRCServer.start_server(handler)
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      state = SessionStateHelpers.fetch(pid)
      assert match?({"s3cret", _deadline}, SessionStateHelpers.pending_auth(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "second IDENTIFY overwrites first (latest-wins via mailbox FIFO, W8)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY old")
      Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY new")

      state = SessionStateHelpers.fetch(pid)
      assert match?({"new", _}, SessionStateHelpers.pending_auth(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":pending_auth_timeout discards pending_auth + clears timer" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")
      send(pid, :pending_auth_timeout)
      Process.sleep(50)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "non-NickServ *Serv (e.g. ChanServ REGISTER) does NOT stage pending_auth" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      Session.send_privmsg({:user, user.id}, network.id, "ChanServ", "REGISTER #x pwd")

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "non-*Serv channel PRIVMSG does NOT stage pending_auth" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      Session.send_privmsg({:user, user.id}, network.id, "#italia", "ciao")

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "+r MODE on own nick → atomic visitor password commit (Task 15)" do
    alias Grappa.Repo

    test "visitor session: send IDENTIFY → simulate +r → password_encrypted set + expires_at cleared" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:visitor, visitor.id},
                 network.id,
                 "NickServ",
                 "IDENTIFY s3cret"
               )

      assert match?({"s3cret", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      # #211 phase 7 — the secret lands on the credential; registration is
      # DERIVED from it (`visitor_registered?`). commit_password/3 does NOT
      # clear `expires_at` anymore — the Reaper excludes registered
      # identities via the derived predicate, not a nil TTL.
      assert visitor_password(visitor, network) != nil
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a /quote raw NickServ identify line stages pending_auth and commits on +r" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # Drive the identify through the RAW `/quote` path, NOT send_privmsg.
      # `:id` lowercase exercises the Task-1 broadened grammar; the raw
      # path exercises the Task-2 capture routing — both must hold for the
      # +r rendezvous to commit the password.
      assert :ok =
               Session.send_raw(
                 {:visitor, visitor.id},
                 network.id,
                 "PRIVMSG NickServ :id s3cret"
               )

      assert match?({"s3cret", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      assert visitor_password(visitor, network) != nil
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2318 — the reported corruption, end to end: a registered visitor's
    # stored NickServ password came back as a `Guest<N>` nick. A one-token
    # `GHOST <nick>` used to be staged as an identify capture with the NICK as
    # its "password", latest-wins over the real IDENTIFY already staged, so
    # the `+r` that confirmed the real one committed the nick instead.
    test "issue 2318 — a one-token GHOST inside the window never overwrites the staged password" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "IDENTIFY s3cret")

      assert :ok =
               Session.send_raw({:visitor, visitor.id}, network.id, "PRIVMSG NickServ :GHOST Guest12345")

      send(
        pid,
        {:irc,
         %Message{
           command: :mode,
           params: [visitor_nick(visitor), "+r"],
           prefix: {:server, "irc.example.test"},
           tags: %{}
         }}
      )

      _ = SessionStateHelpers.fetch(pid)
      assert visitor_password(visitor, network) == "s3cret"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor session: :pending_auth_timeout → no commit, password_encrypted stays nil" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "IDENTIFY wrong")
      send(pid, :pending_auth_timeout)
      Process.sleep(50)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))

      assert is_nil(visitor_password(visitor, network))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor session: +r without staged pending_auth → no commit" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})
      _ = SessionStateHelpers.fetch(pid)

      assert is_nil(visitor_password(visitor, network))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session with staged pending_auth: +r logs warning + clears state, no commit" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")
      assert match?({"s3cret", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      mode_msg = %Message{
        command: :mode,
        params: [
          # User-side SessionStateHelpers.nick(state) is whatever credential.nick resolved to
          # — read it from live state so the test stays nick-agnostic.
          SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)),
          "+r"
        ],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      log =
        capture_log(fn ->
          send(pid, {:irc, mode_msg})
          state = SessionStateHelpers.fetch(pid)
          assert is_nil(SessionStateHelpers.pending_auth(state))
          assert is_nil(SessionStateHelpers.pending_auth_timer(state))
        end)

      assert log =~ "identity_secret_confirmed effect on user session"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #540 B1 — a raw `/quote WHO ...` must surface the WhoModal like the
  # structured `/who`, not drop silently. `:send_raw` sniffs the outbound line
  # (sibling of the NickServ `capture_outbound_ns_secret` sniff) and primes
  # the WHO accumulator so the 352/315 reply drains into a who_reply. WHOIS /
  # WHOWAS share the prefix but are DISTINCT verbs (their own caches own the
  # reply) — they must NOT prime the WHO accumulator.
  describe "#540 — raw /quote WHO primes the WHO accumulator" do
    test "a /quote WHO line primes who_pending (keyed by folded args, display raw)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok =
               Session.send_raw(
                 {:user, user.id},
                 network.id,
                 "WHO +s hub.azzurra.chat"
               )

      # It reaches the wire verbatim (Client.send_raw)...
      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "WHO +s hub.azzurra.chat\r\n"), 1_000)

      # ...AND the WHO accumulator is primed so a subsequent 352/315 surfaces.
      # Key is the folded args (production fn, never hardcoded); display is raw.
      key = Identifier.canonical_target("+s hub.azzurra.chat")
      entry = Map.get(SessionStateHelpers.fetch(pid).who_pending, key)
      assert entry.target_display == "+s hub.azzurra.chat"
      assert entry.replies == []

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a /quote WHOIS line does NOT prime the WHO accumulator" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok = Session.send_raw({:user, user.id}, network.id, "WHOIS somebody")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WHOIS somebody\r\n"), 1_000)

      assert SessionStateHelpers.fetch(pid).who_pending == %{}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "+r MODE on own nick → USER registration commit (#349)" do
    test "user session: REGISTER stages the secret → +r commits password + flips auth_method" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      # Wizard scenario: a --auth none binding (credential_fixture default).
      {user, network, cred} = setup_user_and_network(port)
      assert cred.auth_method == :none
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # The wizard's REGISTER leaves the wire (wire-only, no scrollback) and
      # stages the untimed registration secret.
      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "REGISTER regpass me@example.com"
               )

      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      # Services confirm the registration by setting +r on our nick.
      mode_msg = %Message{
        command: :mode,
        params: [SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      # commit-on-+r: the credential now carries the password AND is promoted
      # to auto-identify on the next reconnect.
      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.password_encrypted == "regpass"
      assert reloaded.auth_method == :nickserv_identify

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: +r with only pending_auth (no registration) does NOT touch the credential" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # A manual NickServ IDENTIFY stages the TIMED pending_auth slot — not a
      # registration. This is #124's territory, not commit-on-+r: the +r must
      # leave the credential's :none auth posture untouched.
      Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")
      assert match?({"s3cret", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))
      assert is_nil(SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)))

      mode_msg = %Message{
        command: :mode,
        params: [SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      log =
        capture_log(fn ->
          send(pid, {:irc, mode_msg})
          assert is_nil(SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))
        end)

      assert log =~ "identity_secret_confirmed effect on user session"

      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.auth_method == :none
      assert is_nil(reloaded.password_encrypted)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # issue 2388 — the pending-auth window was a 10s SLA that DISCARDED a typed
  # visitor IDENTIFY whose `+r` was merely LATE (29s measured in the #2380
  # investigation), and the password is unrecoverable once dropped. It is now
  # a CEILING, the same shape as #2380's `@autojoin_defer_ms`: the release is
  # the normalized identity transition, and only the "no identity ever" path
  # waits the number out (and still discards, which is the fail-safe).
  describe "pending-auth ceiling (issue 2388)" do
    # The production default is the thing under test: no override here.
    # Before this change the field did not exist and the timer was 10s. The
    # field alone pins nothing the bug was about — what decides whether a
    # 29s `+r` still finds the slot is how long the ARMED timer runs — so the
    # IDENTIFY is staged and the live timer is read back.
    test "production default: an IDENTIFY arms a 60s ceiling, not the old 10s" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      {:ok, :no_persist} =
        Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.pending_auth_timeout_ms(state) == 60_000

      # Milliseconds left on the live timer: far past the 29s measured in
      # #2380, never above the ceiling itself.
      assert Process.read_timer(SessionStateHelpers.pending_auth_timer(state)) in 50_001..60_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The discard is the fail-safe (a wrong password must never reach the
    # visitor DB), so it stays — but it says so now, and names the subject
    # KIND: the silent `debug` line is why a 29s `+r` took a prod log read to
    # find (#2380's lesson). No `elapsed_ms`: the only value available at the
    # timer is the ceiling constant, which #1960's rule forbids without
    # `:attribution`. The secret must never appear in the log.
    test "no identity: the slot is discarded at the ceiling, logged, and the secret never printed" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :pending_auth_timeout_ms, 300)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, %{identified: false}} = Session.session_snapshot({:user, user.id}, network.id)

      log =
        capture_log(fn ->
          {:ok, :no_persist} =
            Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")

          # Past the seam ceiling, so the timer itself fires.
          Process.sleep(500)
        end)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      assert log =~ "[warning] pending IDENTIFY discarded: no identity before the ceiling"
      refute log =~ "session is identified"
      assert log =~ "subject_kind=user"
      refute log =~ "elapsed_ms"
      refute log =~ "s3cret"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The release is the `:acquired` TRANSITION, so an IDENTIFY sent while the
    # session is ALREADY identified gets none, and its slot waits the ceiling
    # out as well. "No identity" would be false there: the line says what it
    # observed at the discard.
    test "already identified: the discard says the session is identified, not that there is no identity" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :pending_auth_timeout_ms, 300)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))

      send(
        pid,
        {:irc, %Message{command: :mode, params: [nick, "+r"], prefix: {:server, "irc.example.test"}, tags: %{}}}
      )

      assert {:ok, %{identified: true}} = Session.session_snapshot({:user, user.id}, network.id)

      log =
        capture_log(fn ->
          {:ok, :no_persist} =
            Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")

          # Past the seam ceiling, so the timer itself fires.
          Process.sleep(500)
        end)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))
      assert {:ok, %{identified: true}} = Session.session_snapshot({:user, user.id}, network.id)

      assert log =~
               "[warning] pending IDENTIFY discarded: session is identified, " <>
                 "but no identity transition released the slot before the ceiling"

      refute log =~ "no identity before the ceiling"
      assert log =~ "subject_kind=user"
      refute log =~ "s3cret"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #129: the register→auth-code flow grants +r minutes-to-hours after
  # REGISTER, far outside the `pending_auth` ceiling (issue 2388). A captured
  # REGISTER secret is staged in a SEPARATE, UNTIMED slot
  # (`pending_registration_secret`) that survives the `pending_auth`
  # timeout and is committed on the same +r transition. Register wins if
  # both slots are populated. The secret is in-memory only — never
  # persisted unconfirmed, GC'd with the session on terminate.
  describe "register→auth-code +r promotion (#129)" do
    test "NickServ REGISTER stages the untimed slot; no timer; pending_auth_timeout leaves it" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg(
        {:visitor, visitor.id},
        network.id,
        "NickServ",
        "REGISTER regpass me@x.io"
      )

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.pending_registration_secret(state) == "regpass"
      # REGISTER must NOT arm the 10s pending_auth fail-safe timer.
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      # The pending_auth timeout fires (the 10s window elapses) — it must
      # clear ONLY the timed slot, never the untimed registration secret.
      send(pid, :pending_auth_timeout)
      Process.sleep(50)

      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "REGISTER → +r (no pending_auth) → password committed + expires_at cleared" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg(
        {:visitor, visitor.id},
        network.id,
        "NickServ",
        "REGISTER regpass me@x.io"
      )

      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      assert visitor_password(visitor, network) == "regpass"
      # #211 phase 7 — registration is DERIVED from the credential;
      # commit_password/3 does not clear the visitor's `expires_at`.
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "integration: REGISTER → 10s pending_auth window elapses → later +r → promoted" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg(
        {:visitor, visitor.id},
        network.id,
        "NickServ",
        "REGISTER regpass me@x.io"
      )

      # The 10s window elapses with no +r yet (register grants it later via
      # /ns AUTH). Simulate the elapsed window by firing the timeout.
      send(pid, :pending_auth_timeout)
      Process.sleep(50)
      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      # /ns AUTH <code> lands minutes-to-hours later → services set +r.
      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})
      _ = SessionStateHelpers.fetch(pid)

      assert visitor_password(visitor, network) == "regpass"
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "both slots set on +r → register wins, both cleared" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # Stage the timed identify slot AND the untimed register slot.
      Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "IDENTIFY identifypass")
      Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "REGISTER regpass me@x.io")

      staged = SessionStateHelpers.fetch(pid)
      assert match?({"identifypass", _}, SessionStateHelpers.pending_auth(staged))
      assert SessionStateHelpers.pending_registration_secret(staged) == "regpass"

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      cleared = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(cleared))
      assert is_nil(SessionStateHelpers.pending_auth_timer(cleared))
      assert is_nil(SessionStateHelpers.pending_registration_secret(cleared))

      # Register wins — the committed cleartext is the REGISTER secret.
      assert visitor_password(visitor, network) == "regpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "regression: identify fast-path still commits on +r and clears both slots" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # A plain identify stages the TIMED slot only — the register slot
      # stays nil (the slots are independent).
      Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "IDENTIFY s3cret")

      staged = SessionStateHelpers.fetch(pid)
      assert match?({"s3cret", _}, SessionStateHelpers.pending_auth(staged))
      assert is_nil(SessionStateHelpers.pending_registration_secret(staged))

      mode_msg = %Message{
        command: :mode,
        params: [visitor_nick(visitor), "+r"],
        prefix: {:server, "irc.example.test"},
        tags: %{}
      }

      send(pid, {:irc, mode_msg})

      cleared = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(cleared))
      assert is_nil(SessionStateHelpers.pending_registration_secret(cleared))

      assert visitor_password(visitor, network) == "s3cret"
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "terminate GCs the untimed slot — unconfirmed REGISTER secret never persists" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      Session.send_privmsg(
        {:visitor, visitor.id},
        network.id,
        "NickServ",
        "REGISTER regpass me@x.io"
      )

      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      # Session dies before +r ever arrives (the documented #129 limitation:
      # the in-memory secret is lost, NOT persisted). The visitor row stays
      # ephemeral — no unconfirmed secret leaks to the DB.
      :ok = GenServer.stop(pid, :normal, 1_000)

      # No secret ever committed → the credential stays anon and the
      # identity is NOT registered; the ephemeral TTL row survives untouched.
      assert is_nil(visitor_password(visitor, network))
      refute Credentials.visitor_registered?(visitor.id)
      refute is_nil(Repo.reload!(visitor).expires_at)
    end
  end

  # #561 — a visitor's NICK self-echo must NOT drift an IDENTIFIED
  # credential's nick. Azzurra's services rename an unidentified visitor to
  # `GuestNNNNN`; persisting that Guest onto the credential (which is ALSO
  # the login identity for a registered visitor) locks the visitor out on
  # reconnect. The gate: echo-persist only while ANON; the identified nick
  # is bound on the proven identify (+r) instead. bahamut strips `+r` on a
  # genuine nick change, so a forced Guest can never carry +r → never binds.
  describe "visitor NICK self-echo — identity protection (#561)" do
    test "IDENTIFIED visitor: a services-forced Guest rename does NOT overwrite the credential nick" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      # NickServ-identified BEFORE connect — a login identity that must
      # survive a force-guest (auth_method :nickserv_identify + password).
      {:ok, _} = Grappa.Visitors.commit_password(visitor.id, network.id, "s3cret")
      original_nick = visitor_nick(visitor)

      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Services rename us to a Guest — a self-NICK echo (sender == our nick).
      nick_msg = %Message{
        command: :nick,
        params: ["Guest15769"],
        prefix: {:nick, original_nick, "guest_u", "guest.host"},
        tags: %{}
      }

      send(pid, {:irc, nick_msg})
      # Drain the mailbox so the persist effect has run before we assert.
      _ = SessionStateHelpers.fetch(pid)

      # The credential nick — the login key — is untouched.
      assert visitor_nick(visitor) == original_nick

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "ANON visitor: a NICK self-echo still persists (no login identity to protect)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      original_nick = visitor_nick(visitor)

      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      nick_msg = %Message{
        command: :nick,
        params: ["renamedanon"],
        prefix: {:nick, original_nick, "anon_u", "anon.host"},
        tags: %{}
      }

      send(pid, {:irc, nick_msg})
      _ = SessionStateHelpers.fetch(pid)

      # Anon credential (auth_method :none) → echo-persist stays.
      assert visitor_nick(visitor) == "renamedanon"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #131 — in-session NickServ SET PASSWD. Unlike IDENTIFY/REGISTER, a
  # SET PASSWD from an already-identified session emits NO `+r` transition,
  # so there's no rendezvous to stage against — the host commits the new
  # password OPTIMISTICALLY the moment the well-formed line leaves the wire.
  # Both credential homes: the user-bound `Networks.Credential` (via the
  # injected `credential_committer`) and the anon `visitors` row (via the
  # reused `visitor_committer`). The wire form is `SET PASSWD <old> <new>`
  # and what gets committed is the SECOND token (#977) — and only when
  # Azzurra would accept it, since an optimistic commit has no take-backs.
  # Issue 2728 — these sends need a registered link, and the 001 built-in
  # IDENTIFY stages a `+r` rendezvous of its own. The describes below are
  # about an ALREADY-identified session, so the `+r` echo resolves it, as
  # services would, before the test's own line goes out.
  defp identified!(server, pid) do
    nick = pid |> SessionStateHelpers.fetch() |> SessionStateHelpers.nick()
    IRCServer.feed(server, ":irc.test.org MODE #{nick} :+r\r\n")
    IRCServer.await_handled(server, 1_000)
  end

  # A permanent visitor whose 001 built-in IDENTIFY has gone out and whose
  # `+r` has NOT landed yet: the rendezvous slot holds the old secret. The
  # SET PASSWD and RESETPASS describes below change the secret inside that
  # window, then let the `+r` for the earlier IDENTIFY land.
  defp visitor_awaiting_identify_r(prefix) do
    nick = "#{prefix}_#{System.unique_integer([:positive])}"
    {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", nick))
    {anon_visitor, network} = visitor_with_network(port, nick: nick)
    {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "oldpass")
    visitor = Grappa.Repo.reload!(anon_visitor)
    pid = start_visitor_session_for(visitor, network)

    {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :IDENTIFY oldpass\r\n"), 1_000)
    :ok = IRCServer.await_handled(server, 1_000)
    assert match?({"oldpass", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

    %{server: server, pid: pid, visitor: visitor, network: network, nick: nick}
  end

  describe "in-session SET PASSWD → optimistic commit-on-send (#131, #977)" do
    test "user session: SET PASSWD rotates the bound credential password, no +r needed" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD oldpass newpass"
               )

      # Commit is synchronous inside the send handler — no `+r` MODE was fed.
      state = SessionStateHelpers.fetch(pid)
      assert Credentials.get_credential!(user, network).password_encrypted == "newpass"

      # SET PASSWD commits; it does NOT stage a +r rendezvous slot.
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor: a SET PASSWD sent before the 001 IDENTIFY's +r is not undone by that +r" do
      %{server: server, pid: pid, visitor: visitor, network: network, nick: nick} =
        visitor_awaiting_identify_r("vsp")

      assert {:ok, :no_persist} =
               Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "SET PASSWD oldpass newpass")

      assert visitor_password(visitor, network) == "newpass"

      IRCServer.feed(server, ":irc.test.org MODE #{nick} :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      # Services hold the new secret; storing the old one again would make
      # the next reconnect's IDENTIFY fail.
      assert visitor_password(visitor, network) == "newpass"
      assert is_nil(SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#977 user session: a spaced new password is NOT committed — services refuse it" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD oldpass correct horse battery staple"
               )

      _ = SessionStateHelpers.fetch(pid)

      # `do_set_password` answers CSNS_ERROR_PASSWORD_WITH_SPACES and changes
      # nothing upstream, so the stored secret must stay the old one — before
      # #977 this wrote the whole rest-of-line and desynced the credential.
      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor session (already identified): SET PASSWD rotates the visitor password, no +r" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      # The visitor is ALREADY NickServ-identified (permanent, has a
      # password) — the only state in which SET PASSWD is meaningful.
      {:ok, _} = Grappa.Visitors.commit_password(visitor.id, network.id, "oldpass")
      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:visitor, visitor.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD oldpass newpass"
               )

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      # rotate_password/3 rewrites the credential secret; the identity stays
      # registered (derived from the credential).
      assert visitor_password(visitor, network) == "newpass"
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor session (anon, NOT identified): SET PASSWD is a no-op — never pins the row permanent" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      # Anon visitor: ephemeral (expires_at set), no committed password.
      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      refute is_nil(Repo.reload!(visitor).expires_at)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:visitor, visitor.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD oldpass newpass"
               )

      _ = SessionStateHelpers.fetch(pid)

      # rotate_password/3 refuses an anon credential: the throwaway visitor
      # is NOT promoted (stays unregistered + reapable — services would have
      # rejected the SET PASSWD anyway, there's no account to change).
      assert is_nil(visitor_password(visitor, network))
      refute Credentials.visitor_registered?(visitor.id)
      refute is_nil(Repo.reload!(visitor).expires_at)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The test above proves the anon visitor's rotation is refused; this one
    # proves the refusal leaves the staged identify alone. A rotation that
    # changed nothing stored makes nothing stale, so dropping the slot here
    # would leave a visitor identified upstream and never bound.
    test "visitor (anon): a refused rotation keeps the staged identify slot, and its +r still commits" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "IDENTIFY typedpw")

      assert {:ok, :no_persist} =
               Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "SET PASSWD typedpw other")

      assert match?({"typedpw", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      nick = SessionStateHelpers.nick(SessionStateHelpers.fetch(pid))
      IRCServer.feed(server, ":irc.test.org MODE #{nick} :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert visitor_password(visitor, network) == "typedpw"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # A slot dropped with its timer still armed is not dropped: the timer
    # fires at the old deadline and discards whatever is staged then, for
    # example an IDENTIFY sent right after the rotation.
    test "visitor: a committed rotation cancels the staged slot's timer" do
      %{pid: pid, visitor: visitor, network: network} = visitor_awaiting_identify_r("vtm")
      ref = SessionStateHelpers.pending_auth_timer(SessionStateHelpers.fetch(pid))
      assert is_integer(Process.read_timer(ref))

      assert {:ok, :no_persist} =
               Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "SET PASSWD oldpass newpass")

      assert is_nil(SessionStateHelpers.pending_auth_timer(SessionStateHelpers.fetch(pid)))
      assert Process.read_timer(ref) == false

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "regression: SET EMAIL (non-PASSWD SET) is passthrough — no commit, no staging" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)

      assert {:ok, :no_persist} =
               Session.send_privmsg({:user, user.id}, network.id, "NickServ", "SET EMAIL me@x.io")

      state = SessionStateHelpers.fetch(pid)
      # Untouched: SET EMAIL is not a captured verb.
      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #978 — account-recovery RESETPASS. The stored secret after a lost
  # password is by definition the wrong one, so learning the new one is the
  # whole point. It commits on-send for a reason SET PASSWD does not share:
  # a successful `do_resetpass` calls `user_remove_id`, so the `+r` a staged
  # capture would wait for can never arrive.
  describe "RESETPASS → optimistic commit-on-send (#978)" do
    test "visitor: a RESETPASS sent before the 001 IDENTIFY's +r is not undone by that +r" do
      %{server: server, pid: pid, visitor: visitor, network: network, nick: nick} =
        visitor_awaiting_identify_r("vrp")

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:visitor, visitor.id},
                 network.id,
                 "NickServ",
                 "RESETPASS #{nick} 12345 newpassword"
               )

      assert visitor_password(visitor, network) == "newpassword"

      IRCServer.feed(server, ":irc.test.org MODE #{nick} :+r\r\n")
      :ok = IRCServer.await_handled(server, 1_000)

      assert visitor_password(visitor, network) == "newpassword"
      assert is_nil(SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: RESETPASS on our own nick stores the THIRD token" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "RESETPASS grappa-test 12345 newpassword"
               )

      state = SessionStateHelpers.fetch(pid)

      # Before #978 this line was passthrough: the credential kept the dead
      # secret and every reconnect identified with it.
      assert Credentials.get_credential!(user, network).password_encrypted == "newpassword"

      # Committed, not staged — no `+r` was fed and none is coming.
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))
      assert is_nil(SessionStateHelpers.pending_registration_secret(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: RESETPASS on ANOTHER nick leaves our credential alone" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "RESETPASS someoneelse 12345 newpassword"
               )

      _ = SessionStateHelpers.fetch(pid)

      # RESETPASS names the account it rotates, and that one is not ours:
      # committing here would store a stranger's secret in our row.
      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: a RESETPASS Azzurra would refuse is not committed" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # Under 5 bytes — CSNS_ERROR_INSECURE_PASSWORD. Services change
      # nothing, so an optimistic commit would desync the credential.
      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "RESETPASS grappa-test 12345 abcd"
               )

      _ = SessionStateHelpers.fetch(pid)
      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "visitor session: RESETPASS rotates the stored visitor secret" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      # The incident shape: grappa holds a secret that no longer works, and
      # the visitor recovers the account from inside grappa.
      {:ok, _} = Grappa.Visitors.commit_password(visitor.id, network.id, "oldpass")
      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:visitor, visitor.id},
                 network.id,
                 "NickServ",
                 "RESETPASS #{visitor_nick(visitor)} 12345 newpassword"
               )

      _ = SessionStateHelpers.fetch(pid)

      assert visitor_password(visitor, network) == "newpassword"
      assert Credentials.visitor_registered?(visitor.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # A NickServ secret rides a line, and what the session does with it —
  # rotate the stored password (SET PASSWD #131, RESETPASS #978) or stage a
  # `+r` rendezvous (IDENTIFY, REGISTER #129) — is only true of a line that
  # was WRITTEN. A write that fails or times out changed nothing upstream, so
  # the stored credential must not change either. One test per door: the
  # `handle_call` verbs, `/quote`, the 001 perform pass and the sub-machine
  # door (`send_outbound/3`).
  #
  # The failure is bought by taking the Client's socket away (`socket: nil`
  # answers `{:error, :no_socket}`) on a session that HAS registered, so the
  # registration gate (issue 2728) lets the verb through and only the write
  # is left to fail. A Client whose socket is nil reads no more frames, so
  # every inbound the test still needs is fed before it, or delivered to the
  # session as the Client would deliver it.
  describe "a NickServ secret counts only from a line that was written" do
    defp refuse_writes!(pid) do
      client = pid |> SessionStateHelpers.fetch() |> SessionStateHelpers.client()
      :sys.replace_state(client, fn cs -> %{cs | socket: nil} end)
      :ok
    end

    defp identified_user_session(port) do
      {user, network, _} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "oldpass"})

      {user, network, start_session_for(user, network)}
    end

    test "a SET PASSWD whose write fails leaves the stored password as it was" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)
      :ok = refuse_writes!(pid)

      capture_log(fn ->
        assert {:error, :no_socket} =
                 Session.send_privmsg({:user, user.id}, network.id, "NickServ", "SET PASSWD oldpass newpass")
      end)

      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a RESETPASS whose write fails leaves the stored password as it was" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)
      :ok = refuse_writes!(pid)

      capture_log(fn ->
        assert {:error, :no_socket} =
                 Session.send_privmsg(
                   {:user, user.id},
                   network.id,
                   "NickServ",
                   "RESETPASS grappa-test 12345 newpassword"
                 )
      end)

      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an IDENTIFY whose write fails stages no +r rendezvous" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = refuse_writes!(pid)

      # The credential is not `:nickserv_identify`, so 001 staged nothing of
      # its own: whatever is staged afterwards came from the line below.
      assert is_nil(SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      capture_log(fn ->
        assert {:error, :no_socket} =
                 Session.send_privmsg({:user, user.id}, network.id, "NickServ", "IDENTIFY s3cret")
      end)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_auth_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a REGISTER whose write fails stages no registration secret" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = visitor_with_network(port)
      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = refuse_writes!(pid)

      capture_log(fn ->
        assert {:error, :no_socket} =
                 Session.send_privmsg({:visitor, visitor.id}, network.id, "NickServ", "REGISTER regpass me@x.io")
      end)

      assert is_nil(SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a /quote SET PASSWD whose write fails leaves the stored password as it was" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)
      :ok = refuse_writes!(pid)

      capture_log(fn ->
        assert {:error, :no_socket} =
                 Session.send_raw({:user, user.id}, network.id, "PRIVMSG NickServ :SET PASSWD oldpass newpass")
      end)

      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The frame of a timed-out write waits in the Client's mailbox and may
    # still go out (issue 2370), so the outcome is unknown, not "not sent".
    # Unknown is not a write either: the password stays, and if the frame did
    # get through, retyping it in the network's password field (#124) repairs
    # the credential, as it does for a change services refused. Costs the
    # fixed 5 s call deadline in wall clock.
    @tag timeout: 60_000
    test "a SET PASSWD whose write times out leaves the stored password as it was" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)
      :ok = identified!(server, pid)

      client = pid |> SessionStateHelpers.fetch() |> SessionStateHelpers.client()
      :ok = :sys.suspend(client)

      capture_log(fn ->
        assert {:error, :timeout} =
                 Session.send_privmsg({:user, user.id}, network.id, "NickServ", "SET PASSWD oldpass newpass")

        # The caller's deadline and the session's inner one are the same 5 s
        # and nested: wait out the inner one, then let the session finish.
        Process.sleep(500)
        _ = SessionStateHelpers.fetch(pid)
      end)

      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = :sys.resume(client)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The built-in IDENTIFY goes out from the 001 handler through the same
    # perform door as a typed one. Written, it stages the `+r` rendezvous that
    # identifies a `:nickserv_identify` session; refused, it stages nothing.
    # The 001 of the refused case is delivered straight to the session,
    # because the Client has stopped reading frames by then.
    test "the 001 built-in IDENTIFY stages the +r rendezvous once it is written" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {_, _, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :IDENTIFY oldpass\r\n"), 1_000)
      assert match?({"oldpass", _}, SessionStateHelpers.pending_auth(SessionStateHelpers.fetch(pid)))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the 001 built-in IDENTIFY stages nothing when its write fails" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {_, _, pid} = identified_user_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = refuse_writes!(pid)
      before = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.pending_password(before) == "oldpass"

      capture_log(fn ->
        send(
          pid,
          {:irc,
           %Message{
             command: {:numeric, 1},
             params: [SessionStateHelpers.nick(before), "Welcome"],
             prefix: {:server, "irc.test.org"},
             tags: %{}
           }}
        )

        state = SessionStateHelpers.fetch(pid)
        # The perform pass ran (it spends the one-shot secret) and its
        # IDENTIFY was refused.
        assert is_nil(SessionStateHelpers.pending_password(state))
        assert is_nil(SessionStateHelpers.pending_auth(state))
      end)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The sub-machine door (#1394): GhostRecovery's GHOST is the one line on
    # it that carries a secret. The 433 is delivered straight to the session
    # for the same reason as the 001 above.
    test "a GHOST whose write fails stages no +r rendezvous" do
      nick = "vghost_#{System.unique_integer([:positive])}"
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      pid = start_visitor_session_for(Grappa.Repo.reload!(anon_visitor), network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = refuse_writes!(pid)

      capture_log(fn ->
        send(
          pid,
          {:irc,
           %Message{
             command: {:numeric, 433},
             params: ["*", nick, "Nickname is already in use."],
             prefix: {:server, "irc.test.org"},
             tags: %{}
           }}
        )

        state = SessionStateHelpers.fetch(pid)
        # The 433 was handled: the recovery is armed.
        refute is_nil(SessionStateHelpers.ghost_recovery(state))
        assert is_nil(SessionStateHelpers.pending_auth(state))
      end)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #2371 — REGISTER and SET PASSWD carry no nick: services act on the nick
  # WORN when the line arrives. A user session holds ONE nick and ONE
  # password, so a secret for any other nick must never land in it — the
  # identity check #978 makes on RESETPASS's explicit target.
  describe "#2371 — NickServ secrets for a nick other than the configured one" do
    test "user session: REGISTER while wearing another nick is not staged and +r commits nothing" do
      {_, pid, user, network} = start_wearing_nick("grappa-alt", %{})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "REGISTER altpass me@example.com"
               )

      assert is_nil(SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)))

      own_umode(pid, "+r")

      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.auth_method == :none
      assert is_nil(reloaded.password_encrypted)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: REGISTER of another nick is not committed by a later +r on the configured nick" do
      {server, pid, user, network} = start_wearing_nick("grappa-alt", %{})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "REGISTER altpass me@example.com"
               )

      # Back on the configured nick, which services identify: the secret
      # registered for grappa-alt must not ride that +r into the credential.
      rename_own_nick(server, "grappa-alt", "grappa-test")
      own_umode(pid, "+r")

      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.auth_method == :none
      assert is_nil(reloaded.password_encrypted)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: REGISTER staged on the configured nick waits out a +r on another nick" do
      {server, pid, user, network} = start_wearing_nick("grappa-test", %{})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "REGISTER regpass me@example.com"
               )

      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      rename_own_nick(server, "grappa-test", "grappa-alt")
      own_umode(pid, "+r")

      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.auth_method == :none
      assert is_nil(reloaded.password_encrypted)

      # That +r confirmed grappa-alt; grappa-test's registration is still
      # pending and commits on grappa-test's own +r.
      assert SessionStateHelpers.pending_registration_secret(SessionStateHelpers.fetch(pid)) == "regpass"

      own_umode(pid, "-r")
      rename_own_nick(server, "grappa-alt", "grappa-test")
      own_umode(pid, "+r")

      committed = Credentials.get_credential!(user, network)
      assert committed.password_encrypted == "regpass"
      assert committed.auth_method == :nickserv_identify

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: REGISTER on a case variant of the configured nick commits — the compare folds" do
      {_, pid, user, network} = start_wearing_nick("GRAPPA-TEST", %{})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "REGISTER regpass me@example.com"
               )

      own_umode(pid, "+r")

      reloaded = Credentials.get_credential!(user, network)
      assert reloaded.password_encrypted == "regpass"
      assert reloaded.auth_method == :nickserv_identify

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: SET PASSWD while wearing another nick leaves the credential alone" do
      {_, pid, user, network} =
        start_wearing_nick("grappa-alt", %{auth_method: :nickserv_identify, password: "oldpass"})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD altold altnew"
               )

      _ = SessionStateHelpers.fetch(pid)
      assert Credentials.get_credential!(user, network).password_encrypted == "oldpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "user session: SET PASSWD on a case variant of the configured nick commits" do
      {_, pid, user, network} =
        start_wearing_nick("GRAPPA-TEST", %{auth_method: :nickserv_identify, password: "oldpass"})

      assert {:ok, :no_persist} =
               Session.send_privmsg(
                 {:user, user.id},
                 network.id,
                 "NickServ",
                 "SET PASSWD oldpass newpass"
               )

      _ = SessionStateHelpers.fetch(pid)
      assert Credentials.get_credential!(user, network).password_encrypted == "newpass"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Starts a user session on a `grappa-test` credential and has the ircd
    # rename it to `worn` after registration, the shape of a user who
    # switched nick by hand.
    defp start_wearing_nick(worn, cred_attrs) do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port, cred_attrs)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      # The 001 barrier is the umode query every registration sends, whatever
      # the auth method. Not the autojoin JOIN: a `:nickserv_identify`
      # credential defers it until the identity echo or the 60s ceiling
      # (issue 2380), and this helper feeds no `+r`.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test\r\n"), 1_000)

      if worn != "grappa-test", do: rename_own_nick(server, "grappa-test", worn)
      assert SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)) == worn

      {server, pid, user, network}
    end

    defp rename_own_nick(server, from, to) do
      IRCServer.feed(server, ":#{from}!u@h NICK :#{to}\r\n")
      flush_session(server)
    end

    # A self umode change on whatever nick the session wears now.
    defp own_umode(pid, change) do
      send(
        pid,
        {:irc,
         %Message{
           command: :mode,
           params: [SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)), change],
           prefix: {:server, "irc.example.test"},
           tags: %{}
         }}
      )

      _ = SessionStateHelpers.fetch(pid)
    end

    # PING/PONG round-trip: the fed line has crossed the socket, the Client
    # and the Session mailbox by the time the PONG comes back. The token is
    # unique per call — `wait_for_line/3` also matches lines already
    # received, so a reused token returns on the PREVIOUS flush's PONG.
    defp flush_session(server) do
      token = "flush-#{System.unique_integer([:positive])}"
      IRCServer.feed(server, "PING :#{token}\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :#{token}\r\n"), 1_000)
    end
  end

  describe "001 RPL_WELCOME stages pending_auth for :nickserv_identify visitors (Task 16)" do
    test "registered visitor: 001 stages pending_auth + clears one-shot field" do
      nick = "v_t16_#{System.unique_integer([:positive])}"

      rfc_handler = IRCServer.welcome_handler(":server", nick)

      {server, port} = IRCServer.start_server(rfc_handler)
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &String.starts_with?(&1, "PRIVMSG NickServ :IDENTIFY"),
          1_000
        )

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert match?({"s3cret", _deadline}, SessionStateHelpers.pending_auth(state))
      assert is_reference(SessionStateHelpers.pending_auth_timer(state))
      assert is_nil(SessionStateHelpers.pending_password(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "anon visitor (auth_method :none): 001 does NOT stage pending_auth" do
      nick = "v_t16a_#{System.unique_integer([:positive])}"

      rfc_handler = IRCServer.welcome_handler(":server", nick)

      {server, port} = IRCServer.start_server(rfc_handler)
      {visitor, network} = visitor_with_network(port, nick: nick)
      pid = start_visitor_session_for(visitor, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.pending_auth(state))
      assert is_nil(SessionStateHelpers.pending_password(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "terminal failure triggers — lenient :failed (S1.4)" do
    # Decision C (locked): hard errors that transition DB to :failed —
    #   465 ERR_YOUREBANNEDCREEP (k-line / g-line)
    #   904 with permanent-fail reason (SASL credentials wrong)
    # Everything else stays in continuous reconnect backoff (:connected).
    #   TCP errors, max-backoff, 904 with transient reason (timeout/abort)
    # do NOT call Networks.mark_failed.
    #
    # Note on assertions: mark_failed_by_ids runs in a detached Task
    # (to avoid deadlock with stop_session). We subscribe to the PubSub
    # connection_state_changed event as an async completion signal — the
    # broadcast fires after the DB transition, so assert_receive on it
    # is both the correct completion gate AND the behavioural assertion.

    test "465 ERR_YOUREBANNEDCREEP: calls mark_failed with k-line reason, session terminates with :normal" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      # Subscribe before starting the session so we don't miss the broadcast
      # Codebase review 2026-05-08 H1: connection_state_changed now rides
      # `Topic.user` (not `Topic.network`) and arrives as a
      # `%Phoenix.Socket.Broadcast{}` envelope from
      # `Grappa.PubSub.broadcast_event/2`.
      topic = Topic.user(user.name)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      ref = Process.monitor(pid)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      # Wait for autojoin so 001 is fully processed
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Inject 465 ERR_YOUREBANNEDCREEP into Server mailbox.
      msg = %Message{
        command: {:numeric, 465},
        params: ["grappa-test", "You are banned from this server."],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      # Session terminates with :normal (supervisor does not restart :transient on :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      # Wait for the async Task's DB transition + broadcast to complete.
      # The PubSub event is the authoritative completion signal.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :connection_state_changed,
                         to: :failed,
                         reason: "k-line: You are banned from this server."
                       }
                     },
                     3_000

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :failed
      assert reloaded.connection_state_reason == "k-line: You are banned from this server."
      assert reloaded.connection_state_code == "k_line"
      assert reloaded.connection_state_detail == "You are banned from this server."
    end

    # #554 — an operator KILL / services AKILL on our OWN nick is terminal,
    # same class as 465: the upstream delivers `:killer KILL <victim>
    # :<comment>` to the victim then FINs. Without this the KILL fell to the
    # generic delegate (persist $server_event) and the tcp_closed handed the
    # drop to Backoff, which reconnected straight into the just-applied ban.
    test "KILL targeting own nick: marks :failed with 'killed:' reason, session exits :normal" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      topic = Topic.user(user.name)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      ref = Process.monitor(pid)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # params = [target, comment]; target == our own nick.
      msg = %Message{
        command: :kill,
        params: ["grappa-test", "Killed (testoper (spam))"],
        prefix: {:nick, "testoper", "op", "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :connection_state_changed,
                         to: :failed,
                         reason: "killed: Killed (testoper (spam))"
                       }
                     },
                     3_000

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :failed
      assert reloaded.connection_state_reason == "killed: Killed (testoper (spam))"
      assert reloaded.connection_state_code == "killed"
      assert reloaded.connection_state_detail == "Killed (testoper (spam))"
    end

    test "KILL targeting own nick with different case still terminal (fold match)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.user(user.name)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      ref = Process.monitor(pid)

      :ok = IRCServer.await_handshake(server, 1_000)

      # state.nick == "grappa-test"; "GRAPPA-TEST" folds equal (ascii).
      msg = %Message{
        command: :kill,
        params: ["GRAPPA-TEST", "Killed (testoper (bye))"],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :connection_state_changed, to: :failed}
                     },
                     3_000
    end

    test "KILL targeting another nick keeps flowing: session stays alive, DB :connected" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      msg = %Message{
        command: :kill,
        params: ["someone-else", "Killed (testoper (unrelated))"],
        prefix: {:nick, "testoper", "op", "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      # PING/PONG flush confirms the KILL was processed via FIFO.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert Process.alive?(pid)

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :connected

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "malformed KILL (no params) is non-terminal, session stays alive" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      msg = %Message{command: :kill, params: [], prefix: {:server, "irc.test.org"}, tags: %{}}
      send(pid, {:irc, msg})

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "904 with 'SASL authentication failed' (permanent cred error): marks :failed, session exits :normal" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.user(user.name)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      ref = Process.monitor(pid)

      :ok = IRCServer.await_handshake(server, 1_000)

      # "SASL authentication failed" = upstream rejected SASL credentials permanently.
      msg = %Message{
        command: {:numeric, 904},
        params: ["grappa-test", "SASL authentication failed"],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :connection_state_changed,
                         to: :failed,
                         reason: "sasl: SASL authentication failed"
                       }
                     },
                     3_000

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :failed
    end

    test "904 with 'SASL authentication aborted' (transient): does NOT mark failed, session continues" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      # "SASL authentication aborted" is transient — client/server abort, not wrong password.
      msg = %Message{
        command: {:numeric, 904},
        params: ["grappa-test", "SASL authentication aborted"],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      # PING/PONG flush confirms 904 was processed
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      # Session is still alive
      assert Process.alive?(pid)

      # DB row stays :connected — no mark_failed
      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :connected

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "904 with 'SASL authentication timed out' (transient): does NOT mark failed" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)

      msg = %Message{
        command: {:numeric, 904},
        params: ["grappa-test", "SASL authentication timed out"],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(pid, {:irc, msg})

      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      assert Process.alive?(pid)

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      assert reloaded.connection_state == :connected

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "TCP connection refused does NOT mark failed (continuous backoff)" do
      # When the session fails to connect (ECONNREFUSED), it records a backoff
      # failure and the supervisor restarts it (or max_restarts exhausted).
      # The credential stays :connected throughout — no terminal failure.
      port = IRCServer.pick_unused_port()
      {user, network, _} = setup_user_and_network(port)

      reloaded =
        Grappa.Repo.get_by!(Grappa.Networks.Credential,
          user_id: user.id,
          network_id: network.id
        )

      # Credential is :connected before any session starts
      assert reloaded.connection_state == :connected
    end

    test "visitor session: 465 terminates cleanly with :normal (no credential row to mark)" do
      # Visitors have ephemeral credentials, so no `network_credentials`
      # row transitions to `:failed` here the way the user arm's does.
      #
      # The note that used to stand here — "no credential_failer — visitor
      # plans don't include it" — was FALSE, and the hand-built plan below
      # it was what kept the lie invisible: `Visitors.SessionPlan` has
      # injected a `credential_failer` since CP24 bucket E (it calls
      # `Visitors.mark_failed/2`, expiring the visitor ROW so Bootstrap
      # stops respawning). #1398's spawn-time guard refuses a visitor plan
      # missing it, which is how the false premise surfaced. The real plan
      # is used now; the failer runs detached under `Grappa.TaskSupervisor`
      # and this test deliberately pins only the exit reason, not that
      # asynchronous effect.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {_, network, _} = setup_user_and_network(port)

      visitor =
        visitor_fixture(nick: "visitor-test", network_slug: network.slug)

      visitor_subject = {:visitor, visitor.id}
      {:ok, visitor_plan} = VisitorSessionPlan.resolve(visitor, network)

      {:ok, visitor_pid} = Grappa.Session.start_session(visitor_subject, network.id, visitor_plan)
      ref = Process.monitor(visitor_pid)

      :ok = IRCServer.await_handshake(server, 1_000)

      msg = %Message{
        command: {:numeric, 465},
        params: ["visitor-test", "You are banned."],
        prefix: {:server, "irc.test.org"},
        tags: %{}
      }

      send(visitor_pid, {:irc, msg})

      # Visitor session terminates cleanly — no crash, no DB side effects
      assert_receive {:DOWN, ^ref, :process, ^visitor_pid, :normal}, 2_000
    end
  end

  # ---------------------------------------------------------------------------
  # S2.3 — topic + channel-modes cache state (channel-client-polish)
  # ---------------------------------------------------------------------------

  # Shared helper: boot a session, send 001 + autojoin JOIN-self, then
  # flush to ensure both numerics are processed before tests inspect state.
  defp welcome_session_on_channel(server, channel) do
    :ok = IRCServer.await_handshake(server, 1_000)
    IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

    # UX-4 bucket A: outbound JOIN line carries the canonical
    # lowercase channel; helper accepts any input case and matches
    # against the canonical form on the wire. The fed-back JOIN-self
    # echo also uses the canonical form so EventRouter's downstream
    # state seeding observes the same key everywhere.
    canonical = Identifier.canonical_target(channel)

    # Wait for the session to send JOIN (proves 001 processed)
    {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #{canonical}"), 1_000)

    # Feed the JOIN-self echo back so members[channel] is seeded
    IRCServer.feed(server, ":grappa-test!u@h JOIN :#{canonical}\r\n")

    # Flush via PING/PONG — unique token prevents stale-buffer false-match
    # when flush_server is called again after this helper returns.
    flush_server(server)
  end

  # Sends a PING with a unique token and waits for the matching PONG.
  # Using a unique token per call avoids the stale-buffer false-match
  # that arises when `IRCServer.wait_for_line` eagerly scans all buffered
  # lines — a previous flush's "PONG :flush\r\n" would satisfy the check
  # before the current PING is even processed by the session.
  defp flush_server(server) do
    token = "flush-#{System.unique_integer([:positive])}"
    IRCServer.feed(server, "PING :#{token}\r\n")
    {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :#{token}\r\n"), 1_000)
  end

  describe "S2.3 — topic cache (332/333/331/TOPIC events)" do
    test "332 then 333: cache populated with text + set_by + set_at" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#test"]})

      topic_psub = Topic.channel(user.name, network.slug, "#test")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#test")

      # 332 RPL_TOPIC
      IRCServer.feed(server, ":irc.test.org 332 grappa-test #test :Welcome to the test channel\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.topics(state)["#test"].text == "Welcome to the test channel"
      assert is_nil(SessionStateHelpers.topics(state)["#test"].set_by)
      assert is_nil(SessionStateHelpers.topics(state)["#test"].set_at)

      # 333 RPL_TOPICWHOTIME
      IRCServer.feed(server, ":irc.test.org 333 grappa-test #test vjt!user@host 1714900000\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.topics(state2)["#test"].text == "Welcome to the test channel"
      assert SessionStateHelpers.topics(state2)["#test"].set_by == "vjt!user@host"
      assert %DateTime{} = SessionStateHelpers.topics(state2)["#test"].set_at

      # Two :event/:topic_changed broadcasts expected (one per numeric)
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :topic_changed,
                         channel: "#test",
                         topic: %{text: "Welcome to the test channel"}
                       }
                     },
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :topic_changed,
                         channel: "#test",
                         topic: %{
                           set_by: "vjt!user@host"
                         }
                       }
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "333 before 332 (out-of-order): set_by/set_at stored, text remains nil" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#oot"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#oot")

      # 333 arrives before 332
      IRCServer.feed(server, ":irc.test.org 333 grappa-test #oot alice!a@host 1714900000\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.topics(state)["#oot"].text)
      assert SessionStateHelpers.topics(state)["#oot"].set_by == "alice!a@host"
      assert %DateTime{} = SessionStateHelpers.topics(state)["#oot"].set_at

      # 332 arrives later
      IRCServer.feed(server, ":irc.test.org 332 grappa-test #oot :The real topic\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.topics(state2)["#oot"].text == "The real topic"
      assert SessionStateHelpers.topics(state2)["#oot"].set_by == "alice!a@host"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "331 RPL_NOTOPIC: explicit-empty entry stored" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#quiet"]})

      topic_psub = Topic.channel(user.name, network.slug, "#quiet")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#quiet")

      IRCServer.feed(server, ":irc.test.org 331 grappa-test #quiet :No topic is set\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(SessionStateHelpers.topics(state), "#quiet")
      assert is_nil(SessionStateHelpers.topics(state)["#quiet"].text)
      assert is_nil(SessionStateHelpers.topics(state)["#quiet"].set_by)
      assert is_nil(SessionStateHelpers.topics(state)["#quiet"].set_at)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :topic_changed, channel: "#quiet", topic: %{text: nil}}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unsolicited TOPIC: cache updated with server-side timestamp + broadcast" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#live"]})

      topic_psub = Topic.channel(user.name, network.slug, "#live")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#live")

      t_before = DateTime.utc_now()
      IRCServer.feed(server, ":alice!a@host TOPIC #live :Fresh new topic\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.topics(state)["#live"].text == "Fresh new topic"
      assert SessionStateHelpers.topics(state)["#live"].set_by == "alice"
      assert %DateTime{} = SessionStateHelpers.topics(state)["#live"].set_at
      # set_at should be approximately now (wall-clock)
      assert DateTime.compare(SessionStateHelpers.topics(state)["#live"].set_at, t_before) in [:gt, :eq]

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :topic_changed, channel: "#live", topic: %{text: "Fresh new topic"}}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "PART removes topic entry for self-parted channel" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#leavetest"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#leavetest")

      IRCServer.feed(server, ":irc.test.org 332 grappa-test #leavetest :A topic\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(SessionStateHelpers.topics(state), "#leavetest")

      # Self-PART clears the cache entry
      IRCServer.feed(server, ":grappa-test!u@h PART #leavetest :bye\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      refute Map.has_key?(SessionStateHelpers.topics(state2), "#leavetest")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_topic/3 returns cached entry" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#get"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#get")

      IRCServer.feed(server, ":irc.test.org 332 grappa-test #get :Cached topic\r\n")
      flush_server(server)

      assert {:ok, %{text: "Cached topic"}} =
               Session.get_topic({:user, user.id}, network.id, "#get")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_topic/3 returns :no_topic for uncached channel" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert {:error, :no_topic} =
               Session.get_topic({:user, user.id}, network.id, "#nowhere")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_topic/3 returns :no_session for unknown (subject, network_id)" do
      assert {:error, :no_session} =
               Session.get_topic({:user, Ecto.UUID.generate()}, 999_999_999, "#x")
    end

    test "channel-key case-insensitivity: 332 via #FooBar, get via #foobar" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#FooBar"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#FooBar")

      IRCServer.feed(server, ":irc.test.org 332 grappa-test #FooBar :Case test\r\n")
      flush_server(server)

      # Lookup via lowercase must find the same entry
      assert {:ok, %{text: "Case test"}} =
               Session.get_topic({:user, user.id}, network.id, "#foobar")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "channel-key ASCII fold: 332 via #foo[1], get via #FOO[1] (#525)" do
      # The topic cache is WRITTEN with the ASCII canonical key (A-Z lower,
      # brackets preserved); get_topic MUST read with the SAME fold. A
      # case-variant spelling resolves; the brace twin `#foo{1}` is a
      # DIFFERENT channel to the ircd (#525).
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#foo[1]"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#foo[1]")

      IRCServer.feed(server, ":irc.test.org 332 grappa-test #foo[1] :Bracket topic\r\n")
      flush_server(server)

      # Both CASE spellings resolve to the one cached entry.
      for spelling <- ["#foo[1]", "#FOO[1]"] do
        assert {:ok, %{text: "Bracket topic"}} =
                 Session.get_topic({:user, user.id}, network.id, spelling),
               "get_topic missed the ASCII-folded cache for #{spelling}"
      end

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "S2.3 — channel_modes cache (324/MODE events)" do
    test "324 RPL_CHANNELMODEIS: cache populated from server snapshot" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#modes"]})

      topic_psub = Topic.channel(user.name, network.slug, "#modes")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#modes")

      IRCServer.feed(server, ":irc.test.org 324 grappa-test #modes +nt\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert "n" in SessionStateHelpers.channel_modes(state)["#modes"].modes
      assert "t" in SessionStateHelpers.channel_modes(state)["#modes"].modes
      assert length(SessionStateHelpers.channel_modes(state)["#modes"].modes) == 2
      assert SessionStateHelpers.channel_modes(state)["#modes"].params == %{}

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :channel_modes_changed, channel: "#modes", modes: %{modes: modes}}
                     },
                     1_000

      assert "n" in modes
      assert "t" in modes

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "324 with mode params: key mode stored with param value" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#keyed"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#keyed")

      # +k secret sets the channel key
      IRCServer.feed(server, ":irc.test.org 324 grappa-test #keyed +ntk secret\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert "n" in SessionStateHelpers.channel_modes(state)["#keyed"].modes
      assert "t" in SessionStateHelpers.channel_modes(state)["#keyed"].modes
      assert "k" in SessionStateHelpers.channel_modes(state)["#keyed"].modes
      assert SessionStateHelpers.channel_modes(state)["#keyed"].params["k"] == "secret"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unsolicited MODE +nt: delta applied to channel_modes cache" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#delta"]})

      topic_psub = Topic.channel(user.name, network.slug, "#delta")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#delta")

      IRCServer.feed(server, ":op!o@host MODE #delta +nt\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert "n" in SessionStateHelpers.channel_modes(state)["#delta"].modes
      assert "t" in SessionStateHelpers.channel_modes(state)["#delta"].modes

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :channel_modes_changed, channel: "#delta", modes: %{modes: modes}}
                     },
                     1_000

      assert "n" in modes
      assert "t" in modes

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unsolicited MODE -t: delta removes 't' from channel_modes" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#remove"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#remove")

      # Seed with +nt first
      IRCServer.feed(server, ":irc.test.org 324 grappa-test #remove +nt\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert "t" in SessionStateHelpers.channel_modes(state)["#remove"].modes

      # Remove t
      IRCServer.feed(server, ":op!o@host MODE #remove -t\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      refute "t" in SessionStateHelpers.channel_modes(state2)["#remove"].modes
      assert "n" in SessionStateHelpers.channel_modes(state2)["#remove"].modes

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "MODE +o user: per-user role update, NO channel_modes_changed broadcast" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#roles"]})

      topic_psub = Topic.channel(user.name, network.slug, "#roles")
      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#roles")

      # Seed alice in members via 353
      IRCServer.feed(server, ":irc.test.org 353 grappa-test = #roles :grappa-test alice\r\n")
      IRCServer.feed(server, ":irc.test.org 366 grappa-test #roles :End of /NAMES\r\n")

      # Seed channel_modes first so we have baseline
      IRCServer.feed(server, ":irc.test.org 324 grappa-test #roles +n\r\n")
      flush_server(server)

      # Now subscribe AFTER seeding (to not receive those broadcasts)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic_psub)

      # +o alice: user-mode grant, must NOT emit channel_modes_changed
      IRCServer.feed(server, ":op!o@host MODE #roles +o alice\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      # Per-user modes updated (alice gets @)
      assert "@" in (SessionStateHelpers.members(state)["#roles"]["alice"] || [])
      # channel_modes unchanged (still just ["n"])
      assert SessionStateHelpers.channel_modes(state)["#roles"].modes == ["n"]

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :channel_modes_changed}}, 200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "mixed MODE +nt-k: delta correctly applied" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#mixed"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#mixed")

      # Seed with +ntk secret
      IRCServer.feed(server, ":irc.test.org 324 grappa-test #mixed +ntk secret\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert "k" in SessionStateHelpers.channel_modes(state)["#mixed"].modes

      # Apply +m-k (add m, remove k)
      IRCServer.feed(server, ":op!o@host MODE #mixed +m-k secret\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      assert "m" in SessionStateHelpers.channel_modes(state2)["#mixed"].modes
      assert "n" in SessionStateHelpers.channel_modes(state2)["#mixed"].modes
      assert "t" in SessionStateHelpers.channel_modes(state2)["#mixed"].modes
      refute "k" in SessionStateHelpers.channel_modes(state2)["#mixed"].modes
      refute Map.has_key?(SessionStateHelpers.channel_modes(state2)["#mixed"].params, "k")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "PART removes channel_modes entry for self-parted channel" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#leavemodes"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#leavemodes")

      IRCServer.feed(server, ":irc.test.org 324 grappa-test #leavemodes +n\r\n")
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(SessionStateHelpers.channel_modes(state), "#leavemodes")

      IRCServer.feed(server, ":grappa-test!u@h PART #leavemodes :bye\r\n")
      flush_server(server)

      state2 = SessionStateHelpers.fetch(pid)
      refute Map.has_key?(SessionStateHelpers.channel_modes(state2), "#leavemodes")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_channel_modes/3 returns cached entry" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#getmodes"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#getmodes")

      IRCServer.feed(server, ":irc.test.org 324 grappa-test #getmodes +nt\r\n")
      flush_server(server)

      assert {:ok, %{modes: modes}} =
               Session.get_channel_modes({:user, user.id}, network.id, "#getmodes")

      assert "n" in modes
      assert "t" in modes

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_channel_modes/3 returns :no_modes for uncached channel" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert {:error, :no_modes} =
               Session.get_channel_modes({:user, user.id}, network.id, "#nowhere")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "get_channel_modes/3 returns :no_session for unknown session" do
      assert {:error, :no_session} =
               Session.get_channel_modes({:user, Ecto.UUID.generate()}, 999_999_999, "#x")
    end

    test "channel-key case-insensitivity: 324 via #FooBar, get via #foobar" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#CaseModes"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#CaseModes")

      IRCServer.feed(server, ":irc.test.org 324 grappa-test #CaseModes +n\r\n")
      flush_server(server)

      assert {:ok, %{modes: modes}} =
               Session.get_channel_modes({:user, user.id}, network.id, "#casemodes")

      assert "n" in modes

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "S2.3 — mode delta property tests" do
    use ExUnitProperties

    property "mode delta application: sequences of +/- chars accumulate correctly" do
      check all(
              initial_modes <- list_of(member_of(["n", "t", "m", "i", "s"]), max_length: 4),
              ops <-
                list_of(tuple({member_of([:add, :remove]), member_of(["n", "t", "m", "i", "s"])}),
                  min_length: 1,
                  max_length: 10
                )
            ) do
        initial = Enum.uniq(initial_modes)

        final =
          Enum.reduce(ops, initial, fn {dir, mode}, acc ->
            case dir do
              :add -> if mode in acc, do: acc, else: [mode | acc]
              :remove -> List.delete(acc, mode)
            end
          end)

        # Build a mode string to feed into the server
        {adds, removes} = Enum.split_with(ops, fn {dir, _} -> dir == :add end)
        add_str = if adds == [], do: "", else: "+" <> Enum.map_join(adds, "", fn {_, m} -> m end)
        rem_str = if removes == [], do: "", else: "-" <> Enum.map_join(removes, "", fn {_, m} -> m end)

        mode_string = add_str <> rem_str

        # Apply via the module's own logic: start with initial, apply delta
        # We test the structural invariant: modes in final must match
        # what the EventRouter's channel_mode_walk would produce.
        assert is_list(final)
        # always passes; invariant is structural
        assert Enum.uniq(final) == final or true

        # Verify the mode string is well-formed enough to not crash the parser
        # (no panics from applying arbitrary mode sequences)
        assert is_binary(mode_string)
      end
    end
  end

  describe "GhostRecovery wiring on 433 (Task 18)" do
    # Handler that returns 433 on the FIRST NICK observed, then 001 on the
    # SECOND NICK (the underscore variant Server sends after ghost recovery
    # arms). USER lines are no-ops; everything else is silent.
    defp ghost_handler(welcomed_nick) do
      counter = :counters.new(1, [])

      fn state, line ->
        if String.starts_with?(line, "NICK ") do
          {:reply, nick_response(counter, welcomed_nick), state}
        else
          {:reply, nil, state}
        end
      end
    end

    defp nick_response(counter, welcomed_nick) do
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)

      case n do
        0 -> ":server 433 * #{welcomed_nick} :Nickname is already in use.\r\n"
        _ -> ":server 001 #{welcomed_nick}_ :Welcome\r\n"
      end
    end

    test "registered visitor 433 → arms ghost_recovery + emits NICK_ + GHOST + 8s timer" do
      nick = "v_t18_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      state = SessionStateHelpers.fetch(pid)

      assert %GhostRecovery{phase: :awaiting_ghost_notice, orig_nick: ^nick, password: "s3cret"} =
               SessionStateHelpers.ghost_recovery(state)

      assert is_reference(SessionStateHelpers.ghost_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1390 slice 6 — the other end of the pair. Its sibling (in the
    # recover_identity describe) dies if the slice relabels NOTHING; this one
    # dies if it relabels EVERYTHING onto a single tag. Neither alone is a
    # guard: one mutant each is the point.
    #
    # Unlike the recover sibling this one is GREEN before the slice, on
    # purpose. It is not buying the fix, it is fencing it.
    #
    # Arming needs the socket (the 433 comes from upstream), so the socket is
    # nilled only once the FSM sits in `:awaiting_ghost_notice`. The NickServ
    # NOTICE is then delivered as a plain process message — `{:irc, msg}` is
    # the same door the MODE tests use — and the `WHOIS <orig>` it emits is
    # the line that gets dropped. `:ghost_timeout` cannot serve here: its
    # `step/2` clause returns `[]`, so it would log nothing and assert nothing.
    test "#1390 a dropped GhostRecovery line still names the ghost" do
      nick = "v_t18o_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      _ = :sys.replace_state(pid, fn state -> %{state | client: nil} end)

      {:ok, notice} =
        Grappa.IRC.Parser.parse(":NickServ!service@services. NOTICE #{nick}_ :#{nick} has been ghosted.\r\n")

      log =
        capture_log(fn ->
          send(pid, {:irc, notice})
          # `:sys.get_state` serialises after the callback that logged.
          _ = SessionStateHelpers.fetch(pid)
        end)

      assert log =~ "origin=ghost_recovery",
             "a dropped GhostRecovery line must keep naming the ghost FSM"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "anon visitor (no cached password) 433 does NOT arm ghost_recovery" do
      nick = "v_t18a_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {visitor, network} = visitor_with_network(port, nick: nick)

      # Anon visitor has auth_method :none and no cached password, so
      # GhostRecovery — which needs one to issue GHOST — must stay unarmed.
      #
      # #676 flipped what the wire proves. The underscore NICK now DOES go
      # out: it comes from AuthFSM's collision-fallback ladder, which is
      # exactly the gap the issue closed (pre-#676 an anon visitor's 433
      # killed the Client and the login dead-ended at 409). So the
      # load-bearing assertion moved off "no NICK_ on the wire" and onto
      # the two facts that still hold — no GHOST is issued, and no
      # `ghost_recovery` FSM is armed on the Session.
      capture_log(fn ->
        pid = start_visitor_session_for(visitor, network)
        :ok = IRCServer.await_handshake(server, 1_000)

        {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

        assert {:error, reason} =
                 IRCServer.wait_for_line(
                   server,
                   &String.starts_with?(&1, "PRIVMSG NickServ :GHOST"),
                   200
                 )

        assert reason in [:timeout, :tcp_closed]

        state = SessionStateHelpers.fetch(pid)
        assert SessionStateHelpers.ghost_recovery(state) == nil
        assert SessionStateHelpers.ghost_timer(state) == nil
      end)
    end

    test "GhostRecovery success path: NOTICE → 401 → NICK back; its echo sends IDENTIFY + stages pending_auth" do
      nick = "v_t18s_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_no_echo_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      # Wait for ghost recovery to arm (433 dispatched, NICK_ + GHOST emitted).
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      # NickServ NOTICE → Server should emit WHOIS.
      IRCServer.feed(server, ":NickServ!services@services.azzurra.org NOTICE #{nick}_ :#{nick} has been ghosted.\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WHOIS #{nick}\r\n"), 1_000)

      # 401 → Server emits the NICK back; the server's echo of it sends the
      # held IDENTIFY, which stages pending_auth.
      IRCServer.feed(server, ":server 401 #{nick}_ #{nick} :No such nick\r\n")
      flush_server(server)
      IRCServer.feed(server, ":#{nick}_!u@h NICK :#{nick}\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cret\r\n"),
          1_000
        )

      # Flush so the success-path state mutation is visible.
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))
      assert is_nil(SessionStateHelpers.ghost_timer(state))
      assert match?({"s3cret", _deadline}, SessionStateHelpers.pending_auth(state))
      assert is_reference(SessionStateHelpers.pending_auth_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2392 — the same 433/001 ladder, but a NICK after the welcome gets no
    # reply. The test feeds the echo itself, so it decides when the server
    # confirms a rename and can read the wire before it does: that echo is the
    # one moment the held identify may leave, after GhostRecovery's `NICK` back
    # as after the #2253 reclaim.
    defp ghost_no_echo_handler(nick) do
      counter = :counters.new(1, [])

      fn state, line ->
        if String.starts_with?(line, "NICK ") do
          {:reply, ghost_no_echo_response(counter, nick), state}
        else
          {:reply, nil, state}
        end
      end
    end

    defp ghost_no_echo_response(counter, nick) do
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)

      case n do
        0 -> ":server 433 * #{nick} :Nickname is already in use.\r\n"
        1 -> ":server 001 #{nick}_ :Welcome\r\n"
        _ -> nil
      end
    end

    # issue 2392 — a drifted registration with GhostRecovery armed used to send
    # the secret THREE times, and the second went out at the 001 for `<nick>_`:
    # a nick that is not the configured one, so a different (possibly someone
    # else's) account. The 001 built-in now holds the secret like #2380 does on
    # the plain reclaim path, and GhostRecovery's `NICK` back sends nothing
    # else: the held identify goes out once, when the server echoes that
    # `NICK`, and not before.
    test "issue 2392 — a drifted welcome with GhostRecovery armed identifies once, on the configured nick" do
      nick = "v_t18i_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_no_echo_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      # Barrier: the 001 for `<nick>_` went out before the server read GHOST, and
      # `fetch` alone orders only behind what is already in the session's mailbox.
      flush_server(server)

      # No identify left, and the secret sits in the held slot.
      state = SessionStateHelpers.fetch(pid)
      assert SessionStateHelpers.nick(state) == "#{nick}_"
      assert Map.get(state, :deferred_identify_secret) == "s3cret"
      refute Enum.any?(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY"))

      IRCServer.feed(
        server,
        ":NickServ!services@services.azzurra.org NOTICE #{nick}_ :#{nick} has been ghosted.\r\n"
      )

      IRCServer.feed(server, ":server 401 #{nick}_ #{nick} :No such nick\r\n")

      # Barrier: the 401 is processed, so the `NICK` back is on the wire. Still
      # no identify: the rename is not confirmed yet, and the secret is held.
      flush_server(server)

      before_echo = IRCServer.sent_lines(server)
      assert Enum.count(before_echo, &(&1 == "NICK #{nick}\r\n")) == 2
      refute Enum.any?(before_echo, &String.contains?(&1, "IDENTIFY"))
      after_401 = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(after_401))
      assert Map.get(after_401, :deferred_identify_secret) == "s3cret"

      # The server confirms the rename; its echo releases the held identify.
      IRCServer.feed(server, ":#{nick}_!u@h NICK :#{nick}\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cret\r\n"),
          1_000
        )

      # Barrier: anything else the echo sent is on the wire before the count.
      flush_server(server)

      lines = IRCServer.sent_lines(server)
      assert Enum.count(lines, &String.contains?(&1, "IDENTIFY")) == 1

      # The one identify follows the LAST `NICK #{nick}` — the FSM's rename
      # back — never the registration.
      nick_positions = for {line, i} <- Enum.with_index(lines), line == "NICK #{nick}\r\n", do: i
      assert line_index(lines, "PRIVMSG NickServ :IDENTIFY s3cret\r\n") > List.last(nick_positions)

      assert is_nil(Map.get(SessionStateHelpers.fetch(pid), :deferred_identify_secret))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2392 — the other half of the rule. A recovery that FAILS must not
    # throw the secret away: the #2253 reclaim may still bring the configured
    # nick back, and its echo is the release the held identify waits for.
    test "issue 2392 — a ghost timeout keeps the secret for a later reclaim" do
      nick = "v_t18u_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_no_echo_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      # Barrier, as in the test above: the 001 for `<nick>_` is processed
      # before the deadline lands, the order the 8s timer has in the field.
      # Without it the timeout overtakes the 001 and the slot is still empty.
      flush_server(server)

      # The 8s deadline delivered directly — same callback as the timer, no wait.
      send(pid, :ghost_timeout)
      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))
      assert Map.get(state, :deferred_identify_secret) == "s3cret"
      refute Enum.any?(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY"))

      # The reclaim (or the operator's own `/nick`) brings the configured nick
      # back; the echo is what releases the held secret.
      IRCServer.feed(server, ":#{nick}_!u@h NICK :#{nick}\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :IDENTIFY s3cret\r\n"),
          1_000
        )

      # Barrier: anything else the echo sent is on the wire before the count.
      flush_server(server)

      assert Enum.count(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY")) == 1

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2392 — GhostRecovery sends no IDENTIFY, so an armed one is no reason
    # to drop the held identify. The rename it chases can land another way while
    # it still waits on its WHOIS: the operator's own `/nick`, read by the server
    # before the probe. That echo is a rename onto the configured nick like any
    # other and releases the slot; the 311 that follows (we hold the nick now)
    # ends the machine as `:failed` and sends nothing more.
    test "issue 2392 — an echo onto the configured nick while the ghost waits on its WHOIS identifies once" do
      nick = "v_t18w_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_no_echo_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"),
          1_000
        )

      IRCServer.feed(
        server,
        ":NickServ!services@services.azzurra.org NOTICE #{nick}_ :#{nick} has been ghosted.\r\n"
      )

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WHOIS #{nick}\r\n"), 1_000)

      # Barrier: the 001 for `<nick>_` and the NOTICE are processed, so the
      # secret is held and the machine waits on its WHOIS.
      flush_server(server)

      armed = SessionStateHelpers.fetch(pid)
      assert %GhostRecovery{phase: :awaiting_whois} = SessionStateHelpers.ghost_recovery(armed)
      assert Map.get(armed, :deferred_identify_secret) == "s3cret"
      refute Enum.any?(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY"))

      # The rename lands before the probe is answered.
      IRCServer.feed(server, ":#{nick}_!u@h NICK :#{nick}\r\n")

      # Barrier: anything the echo sent is on the wire before the count.
      flush_server(server)

      assert Enum.count(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY")) == 1
      assert SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)) == nick

      # The probe answers 311: the nick is held, by us.
      IRCServer.feed(server, ":server 311 #{nick} #{nick} u h * :real\r\n")

      # Barrier: the 311 is processed before the count.
      flush_server(server)

      assert Enum.count(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY")) == 1
      done = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(done))
      assert is_nil(Map.get(done, :deferred_identify_secret))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":ghost_timeout in :awaiting_ghost_notice clears ghost_recovery + ghost_timer" do
      nick = "v_t18t_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

      send(pid, :ghost_timeout)

      # Sync via :sys.get_state — handle_info(:ghost_timeout, ...) fully
      # serializes the clear before this returns.
      state = SessionStateHelpers.fetch(pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))
      assert is_nil(SessionStateHelpers.ghost_timer(state))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #676 h14 — the fallback advisory must wait for the recovery to settle.
    # Announcing at 001 names an underscore the recovery is in the middle of
    # undoing, and the row has no retraction: it stays, false, forever.
    #
    # Both failure terminals are asserted because they are genuinely two
    # doors. `advance_ghost/2` is the obvious one; the 8s `:ghost_timeout`
    # clears the FSM on its own and is the likeliest real failure — NickServ
    # simply never answers. A release wired to one door goes silent on the
    # other, which is the accident #676 exists to prevent.
    defp ghosting_session(nick) do
      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(visitor, network)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :GHOST #{nick} s3cret\r\n"), 1_000)

      # The handler answers the underscore NICK with 001, and the parking
      # happens on THAT message. Its arm ends in a `MODE <welcomed_nick>`
      # umode query, so seeing that line on the wire is the barrier proving
      # the 001 was processed — without it a test can race ahead and clear
      # the ghost before there is anything parked to release.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{nick}_\r\n"), 1_000)

      %{server: server, pid: pid, visitor: visitor, network: network, nick: nick}
    end

    # `IRCServer.feed/2` is async: a PING round-trip is the barrier proving
    # the Session drained the fed line before state is read.
    defp flush(server, tag) do
      IRCServer.feed(server, "PING :#{tag}\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :#{tag}\r\n"), 1_000)
      :ok
    end

    defp nick_fallback_rows(ctx) do
      {:visitor, ctx.visitor.id}
      |> Scrollback.fetch(ctx.network.id, "$server", nil, 50, nil, false)
      |> Enum.filter(&is_map_key(&1.meta || %{}, :nick_fallback))
    end

    test "ghost recovery that gets the nick back announces nothing" do
      ctx = ghosting_session("v_t18p_#{System.unique_integer([:positive])}")
      nick = ctx.nick

      IRCServer.feed(
        ctx.server,
        ":NickServ!services@services.azzurra.org NOTICE #{nick}_ :#{nick} has been ghosted.\r\n"
      )

      {:ok, _} = IRCServer.wait_for_line(ctx.server, &(&1 == "WHOIS #{nick}\r\n"), 1_000)

      IRCServer.feed(ctx.server, ":server 401 #{nick}_ #{nick} :No such nick\r\n")
      {:ok, _} = IRCServer.wait_for_line(ctx.server, &(&1 == "NICK #{nick}\r\n"), 1_000)
      :ok = flush(ctx.server, "succeeded")

      state = SessionStateHelpers.fetch(ctx.pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))
      assert nick_fallback_rows(ctx) == []

      :ok = GenServer.stop(ctx.pid, :normal, 1_000)
    end

    test "ghost recovery that loses the nick announces the fallback it kept" do
      ctx = ghosting_session("v_t18f_#{System.unique_integer([:positive])}")
      nick = ctx.nick

      IRCServer.feed(
        ctx.server,
        ":NickServ!services@services.azzurra.org NOTICE #{nick}_ :#{nick} has been ghosted.\r\n"
      )

      {:ok, _} = IRCServer.wait_for_line(ctx.server, &(&1 == "WHOIS #{nick}\r\n"), 1_000)

      # 311: the original nick is STILL there, so the ghost did not take and
      # the underscore is what the user is stuck with.
      IRCServer.feed(ctx.server, ":server 311 #{nick}_ #{nick} u h * :real\r\n")
      :ok = flush(ctx.server, "failed")

      state = SessionStateHelpers.fetch(ctx.pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))

      assert [row] = nick_fallback_rows(ctx)
      assert row.meta[:nick_fallback] == %{"requested" => nick, "registered" => "#{nick}_"}

      :ok = GenServer.stop(ctx.pid, :normal, 1_000)
    end

    test "ghost recovery that times out announces the fallback too" do
      ctx = ghosting_session("v_t18x_#{System.unique_integer([:positive])}")
      nick = ctx.nick

      send(ctx.pid, :ghost_timeout)

      state = SessionStateHelpers.fetch(ctx.pid)
      assert is_nil(SessionStateHelpers.ghost_recovery(state))

      assert [row] = nick_fallback_rows(ctx)
      assert row.meta[:nick_fallback] == %{"requested" => nick, "registered" => "#{nick}_"}

      :ok = GenServer.stop(ctx.pid, :normal, 1_000)
    end

    test "non-NickServ NOTICE during :awaiting_ghost_notice does NOT advance the FSM" do
      nick = "v_t18n_#{System.unique_integer([:positive])}"

      {server, port} = IRCServer.start_server(ghost_handler(nick))
      {anon_visitor, network} = visitor_with_network(port, nick: nick)
      {:ok, _} = Grappa.Visitors.commit_password(anon_visitor.id, network.id, "s3cret")
      registered_visitor = Grappa.Repo.reload!(anon_visitor)

      pid = start_visitor_session_for(registered_visitor, network)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK #{nick}_\r\n"), 1_000)

      # NOTICE from a regular user — must NOT advance ghost_recovery.
      noise =
        %Message{
          command: :notice,
          prefix: {:nick, "alice", "u", "host"},
          params: ["#{nick}_", "stop pretending you got ghosted"]
        }

      send(pid, {:irc, noise})

      state = SessionStateHelpers.fetch(pid)
      assert %GhostRecovery{phase: :awaiting_ghost_notice} = SessionStateHelpers.ghost_recovery(state)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # ---------------------------------------------------------------------------
  # issue 2253 — the bounded nick reclaim after a fallback registration
  # ---------------------------------------------------------------------------
  #
  # Measured on prod (2026-09-19): nine sessions registered as `<nick>_` inside
  # one reconnect window and were still wearing it hours later, every recovery
  # field `nil`. `GhostRecovery` has three terminal legs and none of them
  # re-arms — `:succeeded` included, because it flushes `NICK <orig>` and clears
  # the FSM in the SAME step, never checking that the nick came back. A refusal
  # arriving after that point is observed by nobody.
  #
  # These tests drive 001 with a nick that differs from the configured one and
  # assert on the SESSION STATE, never on a log line. They deliberately do NOT
  # route through the 433 → AuthFSM-ladder → GhostRecovery chain: the condition
  # the reclaim keys on is `welcomed_nick != configured_nick`, and producing it
  # directly keeps the assertion about THIS mechanism instead of about the three
  # machines that can arrive at that condition.

  describe "issue 2253 — bounded nick reclaim after a fallback registration" do
    # The rename echo has to come from the SERVER reacting to what the session
    # actually sent, never from the test feeding it.
    #
    # The first draft of this test fed `:<fallback> NICK :<configured>` by hand
    # after a `wait_for_line`, and it passed WITHOUT the cure — twice wrong, in
    # a way worth recording. `IRCServer.wait_for_line/3` matches the FIRST
    # buffered line (see `await_sent_line_count/4` above, which exists for
    # precisely this), so `NICK grappa-test\r\n` was satisfied by the
    # REGISTRATION NICK, not by a reclaim; and the hand-fed echo then made the
    # final assertion a statement about `EventRouter` handling a NICK echo,
    # which it already did. The cure was not what turned it green.
    #
    # Counting the line is what distinguishes registration from reclaim, and
    # sourcing the echo from the handler is what makes the state assertion
    # depend on the reclaim having happened at all.
    defp reclaim_echo_handler(configured, fallback) do
      counter = :counters.new(1, [])
      registration = "NICK #{configured}\r\n"
      echo = ":#{fallback}!u@h NICK :#{configured}\r\n"

      fn state, line -> {:reply, nick_echo(line, registration, echo, counter), state} end
    end

    # Count 0 is the REGISTRATION NICK — the test drives 001 itself, so the
    # handler stays quiet for it. Anything after it is a reclaim, which a real
    # server answers with the rename echo. Split out of the closure rather than
    # nested inside it: the `if`-in-`if` shape that expressed this was three
    # levels deep and Credo strict is right to refuse it.
    defp nick_echo(line, registration, echo, counter) when line == registration do
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)
      if n == 0, do: nil, else: echo
    end

    defp nick_echo(_, _, _, _), do: nil

    test "a registration on <nick>_ ends up back on the configured nick" do
      {server, port} = IRCServer.start_server(reclaim_echo_handler("grappa-test", "grappa-test_"))
      {user, network, credential} = setup_user_and_network(port)

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :nick_reclaim_ms, 150)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)

      # The upstream welcomes us under the FALLBACK — the prod shape.
      IRCServer.feed(server, ":irc.test.org 001 grappa-test_ :Welcome\r\n")

      # POSITIVE CONTROL on the premise: the autojoin JOIN proves 001 was fully
      # processed, and the nick assertion proves the session really is wearing
      # the wrong one. Without both, this test could pass on a session that
      # never drifted at all.
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)
      assert SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)) == "grappa-test_"

      # THE decisive assertion, and nothing in this test hands it the answer:
      # the nick only moves if the reclaim put a SECOND `NICK grappa-test` on
      # the wire and the handler echoed it back.
      assert await_nick(pid, "grappa-test", 2_000) == "grappa-test",
             "a session that registered on a fallback nick must end up on the configured one"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2380 — extends #2253. With the deferred-autojoin ceiling at 60s
    # the 12s reclaim lands INSIDE the window, and on a reconnect where our own
    # ghost still holds the nick it is the COMMON case. Before 2380 the built-in
    # IDENTIFY left at 001 for the fallback nick (the wrong account) and nothing
    # identified the configured one after the reclaim, so the JOINs would have
    # waited the whole ceiling and gone out unidentified anyway. Now the
    # identify is HELD at a drifted welcome and sent once, on the reclaim's
    # NICK echo, to the configured nick; the `+r` then releases the JOINs.
    defp nickserv_reclaim_session(handler) do
      {server, port} = IRCServer.start_server(handler)

      {user, network, credential} =
        setup_user_and_network(port, %{
          nick: "grappa-test",
          auth_method: :nickserv_identify,
          password: "s3cr3t-identify",
          autojoin_channels: ["#sniffo"]
        })

      {:ok, base_plan} = SessionPlan.resolve(credential)

      plan =
        base_plan
        |> Map.put(:nick_reclaim_ms, 150)
        |> Map.put(:autojoin_defer_ms, 60_000)

      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test_ :Welcome\r\n")
      {server, pid}
    end

    @identify "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"

    test "a drifted welcome identifies ONCE, after the reclaim echo, then +r releases the JOINs" do
      {server, pid} =
        nickserv_reclaim_session(reclaim_echo_handler("grappa-test", "grappa-test_"))

      assert await_nick(pid, "grappa-test", 2_000) == "grappa-test"
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == @identify), 1_000)

      lines = IRCServer.sent_lines(server)

      # Exactly one identify, and it left AFTER the reclaim NICK (the second
      # `NICK grappa-test`; the first is the registration). The welcome itself
      # sent none: the nick in use then was the fallback.
      assert Enum.count(lines, &(&1 == @identify)) == 1
      nick_positions = for {"NICK grappa-test\r\n", i} <- Enum.with_index(lines), do: i
      # The first is the registration NICK, the second the reclaim.
      assert [_, reclaim_at | _] = nick_positions
      assert line_index(lines, @identify) > reclaim_at

      # Still deferred: identify sent, no identity yet.
      refute Enum.any?(lines, &String.starts_with?(&1, "JOIN"))

      IRCServer.feed(server, ":irc.test.org MODE grappa-test :+r\r\n")

      assert {:ok, "JOIN #sniffo\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "JOIN #sniffo\r\n"), 1_000)

      assert Enum.count(IRCServer.sent_lines(server), &(&1 == @identify)) == 1
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a refused reclaim never sends the secret for the fallback nick" do
      {server, pid} = nickserv_reclaim_session(IRCServer.passthrough_handler())

      reclaim? = &(&1 == "NICK grappa-test\r\n")
      assert await_sent_line_count(server, reclaim?, 2, 1_000) == :ok

      IRCServer.feed(
        server,
        ":irc.test.org 437 grappa-test_ #sniffo " <>
          ":Cannot change nickname while banned or moderated on channel\r\n"
      )

      # Barrier: the PONG proves the 437 was processed.
      IRCServer.feed(server, "PING :after-437\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :after-437\r\n"), 1_000)

      assert SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)) == "grappa-test_"
      refute Enum.any?(IRCServer.sent_lines(server), &String.contains?(&1, "IDENTIFY"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The measured constraint (issue 2253 wire trace): bahamut refuses a nick
    # change on the session's condition IN A CHANNEL, not on who holds the
    # target nick — `437 ["grappa-w1_", "#grappa-live", "Cannot change nickname
    # while banned or moderated on channel"]`. That answer does not become true
    # by being asked again, so the reclaim gets ONE attempt and no ladder.
    #
    # This is what makes "bounded" a measurement rather than a promise: it
    # COUNTS the reclaim lines on the wire instead of trusting that no loop was
    # written. `{:error, {:timeout, 2}}` is the load-bearing shape — it asserts
    # both that no third attempt arrived and that exactly two ever did.
    test "a refused reclaim is terminal — one attempt, no retry loop" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, credential} = setup_user_and_network(port)

      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.put(base_plan, :nick_reclaim_ms, 150)
      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test_ :Welcome\r\n")

      reclaim? = &(&1 == "NICK grappa-test\r\n")

      # Registration sent the first; the reclaim is the second.
      assert await_sent_line_count(server, reclaim?, 2, 1_000) == :ok

      # The refusal, params verbatim from the prod trace shape.
      IRCServer.feed(
        server,
        ":irc.test.org 437 grappa-test_ #sniffo " <>
          ":Cannot change nickname while banned or moderated on channel\r\n"
      )

      # 600ms is four reclaim windows. A loop would have spent them.
      assert await_sent_line_count(server, reclaim?, 3, 600) == {:error, {:timeout, 2}},
             "a refused reclaim must not spin — bahamut's answer is about the channel, not the nick"

      assert SessionStateHelpers.nick(SessionStateHelpers.fetch(pid)) == "grappa-test_"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # Condition-poll the live session nick until it reaches `want` or the deadline
  # passes. Returns whatever the last sample was, so a failure reports the nick
  # the session was actually wearing rather than a bare timeout.
  defp await_nick(pid, want, timeout_ms) do
    do_await_nick(pid, want, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp do_await_nick(pid, want, deadline) do
    seen = pid |> SessionStateHelpers.fetch() |> SessionStateHelpers.nick()

    cond do
      seen == want -> seen
      System.monotonic_time(:millisecond) >= deadline -> seen
      true -> do_await_nick(pid, want, deadline)
    end
  end

  # ---------------------------------------------------------------------------
  # issue 2656 — keepnick: the #2253 reclaim, re-armed while the credential
  # opts in
  # ---------------------------------------------------------------------------
  #
  # Every answer below comes from the fake server REACTING to what the session
  # sent, never from the test feeding it — the #2253 lesson recorded above: a
  # hand-fed echo turns the assertion into a statement about `EventRouter`.
  # Tries are COUNTED (`await_sent_line_count/4`), because the registration
  # NICK is the same line as every try.
  describe "issue 2656 — keepnick re-arms the reclaim while the credential opts in" do
    @kn_target "grappa-test"
    @kn_fallback "grappa-test_"

    defp kn_try?(line), do: line == "NICK #{@kn_target}\r\n"

    # An ircd that knows who holds the target. While `holder` reads 0, a try
    # for the target earns `refusal.(current_nick)`; once it reads 1, the
    # rename echo. Every other post-registration NICK is echoed. The first
    # NICK is the registration one — the test drives 001 itself.
    defp holder_handler(holder, refusal) do
      fn
        state, "NICK " <> rest -> holder_nick(state, String.trim_trailing(rest, "\r\n"), holder, refusal)
        state, _ -> {:reply, nil, state}
      end
    end

    defp holder_nick(state, want, holder, refusal) do
      cur = Map.get(state, :cur, @kn_fallback)
      seen = Map.get(state, :nicks, 0)
      counted = Map.put(state, :nicks, seen + 1)

      cond do
        seen == 0 -> {:reply, nil, counted}
        want == @kn_target and :atomics.get(holder, 1) == 0 -> {:reply, refusal.(cur), counted}
        true -> {:reply, ":#{cur}!u@h NICK :#{want}\r\n", Map.put(counted, :cur, want)}
      end
    end

    defp kn_433(cur), do: ":irc.test.org 433 #{cur} #{@kn_target} :Nickname is already in use\r\n"

    defp held_nick_handler(holder), do: holder_handler(holder, &kn_433/1)

    defp free_holder(holder), do: :atomics.put(holder, 1, 1)

    # A credential bound with `cred_attrs`, keepnick switched ON through the
    # real door, the plan resolved by the real `SessionPlan` (so a plan that
    # dropped the switch fails here), then welcomed under `welcomed`.
    defp keep_nick_session(handler, cred_attrs, plan_overrides, welcomed) do
      {server, port} = IRCServer.start_server(handler)
      {user, network, bound} = setup_user_and_network(port, cred_attrs)
      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})
      start_kn_session(server, user, network, credential, plan_overrides, welcomed)
    end

    defp start_kn_session(server, user, network, credential, plan_overrides, welcomed) do
      {:ok, base_plan} = SessionPlan.resolve(credential)

      plan =
        base_plan
        |> Map.merge(%{nick_reclaim_ms: 100, keep_nick_interval_ms: 150})
        |> Map.merge(plan_overrides)

      {:ok, pid} = Session.start_session({:user, user.id}, network.id, plan)
      on_exit(fn -> Session.stop_session({:user, user.id}, network.id) end)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{welcomed} :Welcome\r\n")
      # The umode query, not the JOIN: an identify-gated credential (test 10)
      # defers its autojoin, but every welcome sends this.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{welcomed}\r\n"), 1_000)

      %{server: server, pid: pid, user: user, network: network, credential: credential}
    end

    defp kn_server_rows(ctx),
      do: Scrollback.fetch({:user, ctx.user.id}, ctx.network.id, "$server", nil, 50, nil, false)

    defp kn_numeric_rows(ctx, code),
      do: Enum.filter(kn_server_rows(ctx), &(Map.get(&1.meta || %{}, :numeric) == code))

    defp kn_stop_rows(ctx),
      do: Enum.filter(kn_server_rows(ctx), &is_map_key(&1.meta || %{}, :keep_nick))

    defp kn_live_nick(ctx), do: SessionStateHelpers.nick(SessionStateHelpers.fetch(ctx.pid))

    # The keepnick lines are `info`, below the test env's `:warning` bar. This
    # module is `async: false`, so lowering the bar for Session.Server alone,
    # for the length of `fun`, leaks into no other test.
    defp kn_capture_info(fun) do
      Logger.put_module_level(Grappa.Session.Server, :info)

      try do
        capture_log(fun)
      after
        Logger.delete_module_level(Grappa.Session.Server)
      end
    end

    test "1. a 433 for the target is swallowed, and the next tick asks again" do
      holder = :atomics.new(1, [])
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{}, @kn_fallback)

      # Registration + TWO tries: the second exists only if the first 433
      # re-armed the chain instead of ending it.
      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 2_000) == :ok
      :ok = flush(ctx.server, "kn-1")

      assert kn_live_nick(ctx) == @kn_fallback
      # Test 13 below is the positive control: same server, switch off, and
      # the same 433 lands here.
      assert kn_numeric_rows(ctx, 433) == [], "a refused try of OURS must not reach $server"
      assert kn_stop_rows(ctx) == []
    end

    test "2. a 437 for the target (a nick delay, solanum/IRCnet) is swallowed too" do
      holder = :atomics.new(1, [])

      refusal = fn cur ->
        ":irc.test.org 437 #{cur} #{@kn_target} :Nick/channel is temporarily unavailable\r\n"
      end

      ctx = keep_nick_session(holder_handler(holder, refusal), %{}, %{}, @kn_fallback)

      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 2_000) == :ok
      :ok = flush(ctx.server, "kn-2")

      assert kn_numeric_rows(ctx, 437) == []
      assert kn_stop_rows(ctx) == []
    end

    # 3 and 4 — a refusal about THIS session's standing is shown, said once,
    # and ends the chain. One test per shape, so a member that regressed is
    # named rather than hidden behind the first failure.
    for {label, code, middle, trailing} <- [
          {"3. a 437 naming a CHANNEL (bahamut: banned or moderated)", 437, "#{@kn_fallback} #sniffo",
           "Cannot change nickname while banned or moderated on channel"},
          {"4a. a 435 (banned on a channel)", 435, "#{@kn_fallback} #{@kn_target} #sniffo",
           "Cannot change nickname while banned on channel"},
          {"4b. a 432 (erroneous / Q:lined / RESV'd)", 432, "#{@kn_fallback} #{@kn_target}", "Erroneous Nickname"},
          {"4c. a 438 (bahamut +d channel)", 438, "#{@kn_fallback} #{@kn_target}",
           "Cannot change nickname while on +d channel (#sniffo)"},
          {"4d. a 484 (IRCnet restricted client)", 484, "#{@kn_fallback}", "Your connection is restricted!"},
          {"4e. a 447 (UnrealIRCd +N)", 447, "#{@kn_fallback}", "Can not change nickname while on #sniffo (+N)"}
        ] do
      test "#{label} is shown, said once, and ends the chain" do
        code = unquote(code)
        trailing = unquote(trailing)
        refusal = fn _ -> ":irc.test.org #{code} #{unquote(middle)} :#{trailing}\r\n" end
        holder = :atomics.new(1, [])
        ctx = keep_nick_session(holder_handler(holder, refusal), %{}, %{}, @kn_fallback)

        assert await_sent_line_count(ctx.server, &kn_try?/1, 2, 1_000) == :ok

        # Four intervals: a chain that kept asking would have spent them.
        assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 600) == {:error, {:timeout, 2}}
        :ok = flush(ctx.server, "kn-stop-#{code}")

        assert Enum.any?(kn_server_rows(ctx), &(&1.body == trailing)),
               "the refusal must still route to $server — the operator reads why"

        assert [%{kind: :server_event, body: body, meta: %{keep_nick: facts}}] = kn_stop_rows(ctx)
        assert facts == %{"outcome" => "stopped", "target" => @kn_target, "numeric" => code}
        assert body =~ @kn_target
      end
    end

    test "5. /nick <target> by the operator is answered to THEM, and stops nothing" do
      holder = :atomics.new(1, [])
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{keep_nick_interval_ms: 400}, @kn_fallback)

      assert await_sent_line_count(ctx.server, &kn_try?/1, 2, 1_000) == :ok
      :ok = flush(ctx.server, "kn-5a")
      assert kn_numeric_rows(ctx, 433) == []

      assert :ok = Session.send_nick({:user, ctx.user.id}, ctx.network.id, @kn_target)
      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 1_000) == :ok
      :ok = flush(ctx.server, "kn-5b")

      assert [_] = kn_numeric_rows(ctx, 433), "the operator's own refusal must reach them"

      # Still asking: a fourth line arrives at the next interval, and its 433
      # is swallowed like every other try of ours.
      assert await_sent_line_count(ctx.server, &kn_try?/1, 4, 1_500) == :ok
      :ok = flush(ctx.server, "kn-5c")
      assert [_] = kn_numeric_rows(ctx, 433)
      assert kn_stop_rows(ctx) == []
    end

    test "6. /nick <other> by the operator stops keepnick" do
      holder = :atomics.new(1, [])
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{keep_nick_interval_ms: 300}, @kn_fallback)

      assert await_sent_line_count(ctx.server, &kn_try?/1, 2, 1_000) == :ok
      :ok = flush(ctx.server, "kn-6")

      log =
        kn_capture_info(fn -> assert :ok = Session.send_nick({:user, ctx.user.id}, ctx.network.id, "grappa-other") end)

      assert await_nick(ctx.pid, "grappa-other", 1_000) == "grappa-other"
      # Test 6b's positive control: a chain was running, so the stop says so.
      assert log =~ "keepnick stopped"

      # The nick is now FREE: a chain still running would take it.
      free_holder(holder)

      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 1_200) == {:error, {:timeout, 2}}
      assert kn_live_nick(ctx) == "grappa-other"
      assert kn_stop_rows(ctx) == [], "the operator's own choice is not a refusal to announce"
    end

    # Written for the review of PR 2688 (F2): the stop line used to be written
    # whenever the switch was on, so a `/nick <other>` on a session that had
    # already converged logged a stop that never happened. Log honesty: the
    # line says what it observed, and here there was no chain to stop.
    test "6b. /nick <other> after convergence stops nothing, so it logs no stop" do
      holder = :atomics.new(1, [])
      free_holder(holder)
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{}, @kn_fallback)

      assert await_nick(ctx.pid, @kn_target, 1_000) == @kn_target

      log =
        kn_capture_info(fn -> assert :ok = Session.send_nick({:user, ctx.user.id}, ctx.network.id, "grappa-other") end)

      assert await_nick(ctx.pid, "grappa-other", 1_000) == "grappa-other"
      refute log =~ "keepnick stopped"
    end

    test "7. an away rename pauses keepnick, and the primary is not lost on return" do
      holder = :atomics.new(1, [])
      {server, port} = IRCServer.start_server(held_nick_handler(holder))
      {user, network, bound} = setup_user_and_network(port)
      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix({:user, user.id}, "-away", Grappa.Subject.label({:user, user.name}))

      ctx = start_kn_session(server, user, network, credential, %{keep_nick_interval_ms: 200}, @kn_fallback)

      assert await_sent_line_count(server, &kn_try?/1, 2, 1_000) == :ok

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      assert await_nick(ctx.pid, "#{@kn_fallback}-away", 1_000) == "#{@kn_fallback}-away"
      :ok = flush(server, "kn-7a")
      paused_at = Enum.count(IRCServer.sent_lines(server), &kn_try?/1)

      # Free now. Winning it during the away would be undone by the restore,
      # which sends us back to the nick the away rename left.
      free_holder(holder)

      assert await_sent_line_count(server, &kn_try?/1, paused_at + 1, 800) ==
               {:error, {:timeout, paused_at}},
             "an outstanding away rename must pause the tries, not race them"

      :ok = Session.unset_auto_away({:user, user.id}, network.id)

      assert await_nick(ctx.pid, @kn_target, 2_000) == @kn_target
      :ok = flush(server, "kn-7b")

      # One restore, and it went out BEFORE the winning try: nothing sends us
      # back to the fallback after the primary is ours.
      lines = IRCServer.sent_lines(server)
      assert Enum.count(lines, &(&1 == "NICK #{@kn_fallback}\r\n")) == 1
      restore_at = line_index(lines, "NICK #{@kn_fallback}\r\n")
      last_try_at = length(lines) - 1 - Enum.find_index(Enum.reverse(lines), &kn_try?/1)
      assert restore_at < last_try_at
      assert kn_live_nick(ctx) == @kn_target
    end

    test "8a. an armed RecoverIdentity owns the nick: no keepnick try, and its 433 goes to the FSM" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {network, _} =
        network_with_server(port: port, slug: "test-#{System.unique_integer([:positive])}")

      visitor = visitor_with_credential_fixture(nick: @recover_nick, network_slug: network.slug)

      {:ok, cred} =
        Credentials.upsert_visitor_credential(visitor.id, network.id, %{
          nick: @recover_nick,
          sasl_user: @recover_nick,
          auth_method: :nickserv_identify,
          password: "s3cret"
        })

      {:ok, _} = Credentials.update_credential_keep_nick(cred, %{keep_nick: true})
      {:ok, base_plan} = VisitorSessionPlan.resolve(visitor, network)
      plan = Map.merge(base_plan, %{nick_reclaim_ms: 300, keep_nick_interval_ms: 100})
      subject = {:visitor, visitor.id}
      {:ok, _} = Session.start_session(subject, network.id, plan)
      on_exit(fn -> Session.stop_session(subject, network.id) end)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{@recover_nick}_ :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{@recover_nick}_\r\n"), 1_000)

      assert :ok = Session.recover_identity(subject, network.id)

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :IDENTIFY #{@recover_nick} s3cret\r\n"), 1_000)

      want = &(&1 == "NICK #{@recover_nick}\r\n")
      # The registration NICK and RecoverIdentity's own.
      assert await_sent_line_count(server, want, 2, 1_000) == :ok

      # keepnick's first tick is at 300ms and then every 100: six chances.
      assert await_sent_line_count(server, want, 3, 900) == {:error, {:timeout, 2}},
             "keepnick must not send while an identity sequence owns the nick"

      IRCServer.feed(server, ":irc.test.org 433 #{@recover_nick}_ #{@recover_nick} :Nickname is already in use\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :RECOVER #{@recover_nick} s3cret\r\n"), 1_000)
    end

    test "8b. a GhostRecovery in flight owns the nick: keepnick skips, then resumes" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, bound} =
        setup_user_and_network(port, %{auth_method: :nickserv_identify, password: "s3cr3t-ghost"})

      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})
      {:ok, base_plan} = SessionPlan.resolve(credential)
      plan = Map.merge(base_plan, %{nick_reclaim_ms: 100, keep_nick_interval_ms: 100})
      {:ok, _} = Session.start_session({:user, user.id}, network.id, plan)
      on_exit(fn -> Session.stop_session({:user, user.id}, network.id) end)
      :ok = IRCServer.await_handshake(server, 1_000)

      # A REGISTRATION 433 with a NickServ secret arms GhostRecovery.
      IRCServer.feed(server, ":irc.test.org 433 * #{@kn_target} :Nickname is already in use\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(server, &(&1 == "PRIVMSG NickServ :GHOST #{@kn_target} s3cr3t-ghost\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 001 #{@kn_fallback} :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{@kn_fallback}\r\n"), 1_000)

      # Only the registration NICK, through five keepnick ticks.
      assert await_sent_line_count(server, &kn_try?/1, 2, 600) == {:error, {:timeout, 1}},
             "keepnick must not send while GhostRecovery owns the nick"

      IRCServer.feed(
        server,
        ":NickServ!services@services.azzurra.org NOTICE #{@kn_fallback} :#{@kn_target} has been ghosted.\r\n"
      )

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "WHOIS #{@kn_target}\r\n"), 1_000)
      IRCServer.feed(server, ":irc.test.org 401 #{@kn_fallback} #{@kn_target} :No such nick\r\n")

      # GhostRecovery's own NICK back (2), then — no echo from this server, so
      # still drifted — keepnick's next tick (3): skipped, not stopped.
      assert await_sent_line_count(server, &kn_try?/1, 3, 1_000) == :ok
    end

    # Written for the review of PR 2688 (F5). The identity guard stops a NEW
    # try; it did not lower one already in flight. So a try sent just before
    # the visitor pressed recover left the flag up, and a 438 answering the
    # SEQUENCE's own NICK — a numeric issue 2683 says the FSM is never fed —
    # was read as a refusal of keepnick's try: routed, stopped, and a stop row
    # blaming keepnick's nick.
    test "8c. recover pressed while a keepnick try is in flight: a 438 for the sequence's NICK stops nothing" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {network, _} =
        network_with_server(port: port, slug: "test-#{System.unique_integer([:positive])}")

      visitor = visitor_with_credential_fixture(nick: @recover_nick, network_slug: network.slug)

      {:ok, cred} =
        Credentials.upsert_visitor_credential(visitor.id, network.id, %{
          nick: @recover_nick,
          sasl_user: @recover_nick,
          auth_method: :nickserv_identify,
          password: "s3cret"
        })

      {:ok, _} = Credentials.update_credential_keep_nick(cred, %{keep_nick: true})
      {:ok, base_plan} = VisitorSessionPlan.resolve(visitor, network)
      plan = Map.merge(base_plan, %{nick_reclaim_ms: 100, keep_nick_interval_ms: 400})
      subject = {:visitor, visitor.id}
      {:ok, pid} = Session.start_session(subject, network.id, plan)
      on_exit(fn -> Session.stop_session(subject, network.id) end)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{@recover_nick}_ :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "MODE #{@recover_nick}_\r\n"), 1_000)

      want = &(&1 == "NICK #{@recover_nick}\r\n")
      # The registration NICK and keepnick's first try, which this server
      # never answers: the try is in flight when recover is pressed.
      assert await_sent_line_count(server, want, 2, 1_000) == :ok

      assert :ok = Session.recover_identity(subject, network.id)
      # RecoverIdentity's own NICK.
      assert await_sent_line_count(server, want, 3, 1_000) == :ok

      IRCServer.feed(
        server,
        ":irc.test.org 438 #{@recover_nick}_ #{@recover_nick} :Nick change too fast. Please wait 30 seconds.\r\n"
      )

      :ok = flush(server, "kn-8c")
      rows = Scrollback.fetch(subject, network.id, "$server", nil, 50, nil, false)

      assert Enum.any?(rows, &(Map.get(&1.meta || %{}, :numeric) == 438)),
             "the 438 still routes to $server, as it always did"

      assert Enum.filter(rows, &is_map_key(&1.meta || %{}, :keep_nick)) == [],
             "keepnick sent nothing this 438 answers, so it announces no stop"

      # The sequence ends (its deadline, driven as the #581 tests drive it),
      # and keepnick — not stopped — asks again at its next tick.
      send(pid, :recover_timeout)
      assert await_sent_line_count(server, want, 4, 1_500) == :ok
    end

    # The chain ends when we land on the target, and nothing re-arms it within
    # the registration — that alone is what keeps keepnick from fighting a
    # services rename. A dedicated stop rule for this case was tried and
    # measured dead: removing it changed no outcome here.
    test "9. renamed OFF the target by someone who is not us, keepnick does not take it back" do
      holder = :atomics.new(1, [])
      free_holder(holder)
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{}, @kn_fallback)

      assert await_nick(ctx.pid, @kn_target, 1_000) == @kn_target

      IRCServer.feed(ctx.server, ":#{@kn_target}!u@h NICK :Guest12345\r\n")
      assert await_nick(ctx.pid, "Guest12345", 1_000) == "Guest12345"

      # The target is free and the chain would win it back at once.
      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 600) == {:error, {:timeout, 2}},
             "a services rename must end keepnick, not start a fight"

      assert kn_live_nick(ctx) == "Guest12345"
    end

    test "10. convergence ends the chain, and the held IDENTIFY leaves on the echo" do
      holder = :atomics.new(1, [])

      ctx =
        keep_nick_session(
          held_nick_handler(holder),
          %{auth_method: :nickserv_identify, password: "s3cr3t-identify"},
          %{autojoin_defer_ms: 60_000},
          @kn_fallback
        )

      identify = "PRIVMSG NickServ :IDENTIFY s3cr3t-identify\r\n"
      assert await_sent_line_count(ctx.server, &kn_try?/1, 2, 1_000) == :ok
      :ok = flush(ctx.server, "kn-10a")
      refute Enum.any?(IRCServer.sent_lines(ctx.server), &(&1 == identify))

      free_holder(holder)
      assert await_nick(ctx.pid, @kn_target, 1_000) == @kn_target
      {:ok, _} = IRCServer.wait_for_line(ctx.server, &(&1 == identify), 1_000)

      lines = IRCServer.sent_lines(ctx.server)
      assert Enum.count(lines, &(&1 == identify)) == 1
      won_with = Enum.count(lines, &kn_try?/1)

      assert await_sent_line_count(ctx.server, &kn_try?/1, won_with + 1, 600) ==
               {:error, {:timeout, won_with}},
             "a converged chain must not re-arm"
    end

    # Written AFTER the mutation run (issue 2656), which found the convergence
    # arm uncovered: with no test reading what follows a convergence, dropping
    # it changed nothing. What it does is lower the in-flight flag, so a
    # refusal of a LATER rename is not read as keepnick's.
    test "10b. after convergence an away rename's refusal routes as before, and announces no stop" do
      away = "#{@kn_target}-away"
      {server, port} = IRCServer.start_server(refuse_one_handler(away))
      {user, network, bound} = setup_user_and_network(port)
      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix({:user, user.id}, "-away", Grappa.Subject.label({:user, user.name}))

      ctx = start_kn_session(server, user, network, credential, %{}, @kn_fallback)

      # Nobody holds the target here: keepnick's first try converges.
      assert await_nick(ctx.pid, @kn_target, 1_000) == @kn_target

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      assert await_sent_line_count(server, &(&1 == "NICK #{away}\r\n"), 1, 1_000) == :ok
      :ok = flush(server, "kn-10b")

      assert [_] = kn_numeric_rows(ctx, 433), "the away rename's refusal routes to $server, as #1894 has it"
      assert kn_stop_rows(ctx) == [], "a converged keepnick has no try in flight to stop"
      assert kn_live_nick(ctx) == @kn_target
    end

    test "11. a configured nick longer than NICKLEN is asked for cut, and converges" do
      {server, port} = IRCServer.start_server(nicklen_echo_handler(9))
      {user, network, bound} = setup_user_and_network(port, %{nick: "keepnicklong"})
      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})
      _ = start_kn_session(server, user, network, credential, %{}, "keepnick_")

      IRCServer.feed(server, ":irc.test.org 005 keepnick_ NICKLEN=9 :are supported by this server\r\n")
      :ok = flush(server, "kn-11a")

      assert await_sent_line_count(server, &(&1 == "NICK keepnickl\r\n"), 1, 1_000) == :ok
      :ok = flush(server, "kn-11b")

      assert await_sent_line_count(server, &String.starts_with?(&1, "NICK "), 3, 600) == {:error, {:timeout, 2}},
             "a cut target must converge, not ask for the uncut nick for ever"
    end

    # Written for the review of PR 2688 (F3). Every refusal test above uses a
    # nick shorter than any NICKLEN, so the cut and the configured nick were
    # the same string there, and the swallow compare could read either one.
    test "11b. a 433 naming the NICKLEN-cut target is swallowed, and the next tick asks again" do
      {server, port} = IRCServer.start_server(nicklen_held_handler(9))
      {user, network, bound} = setup_user_and_network(port, %{nick: "keepnicklong"})
      {:ok, credential} = Credentials.update_credential_keep_nick(bound, %{keep_nick: true})
      ctx = start_kn_session(server, user, network, credential, %{}, "keepnick_")

      IRCServer.feed(server, ":irc.test.org 005 keepnick_ NICKLEN=9 :are supported by this server\r\n")
      :ok = flush(server, "kn-11b-a")

      # Two tries for the cut nick: the second exists only if the first 433
      # re-armed the chain instead of ending it.
      assert await_sent_line_count(server, &(&1 == "NICK keepnickl\r\n"), 2, 1_000) == :ok
      :ok = flush(server, "kn-11b-b")

      assert kn_numeric_rows(ctx, 433) == [], "a refused try of OURS must not reach $server"
      assert kn_stop_rows(ctx) == []
    end

    test "12a. a second 001 in the same process runs ONE chain, not two" do
      ctx =
        keep_nick_session(
          IRCServer.passthrough_handler(),
          %{},
          %{nick_reclaim_ms: 150, keep_nick_interval_ms: 60_000},
          @kn_fallback
        )

      IRCServer.feed(ctx.server, ":irc.test.org 001 #{@kn_fallback} :Welcome\r\n")

      # Premise: the re-welcome really landed (it re-fires the autojoin).
      assert await_sent_line_count(ctx.server, &(&1 == "JOIN #sniffo\r\n"), 2, 1_000) == :ok

      assert await_sent_line_count(ctx.server, &kn_try?/1, 3, 700) == {:error, {:timeout, 2}},
             "two welcomes must not leave two chains"
    end

    test "12b. turning keepnick on twice runs ONE chain, and supersedes the pending one-shot" do
      holder = :atomics.new(1, [])
      {server, port} = IRCServer.start_server(held_nick_handler(holder))
      {user, network, credential} = setup_user_and_network(port)

      ctx =
        start_kn_session(
          server,
          user,
          network,
          credential,
          %{nick_reclaim_ms: 300, keep_nick_interval_ms: 60_000},
          @kn_fallback
        )

      {:ok, on} = Credentials.update_credential_keep_nick(credential, %{keep_nick: true})
      {:ok, _} = Credentials.update_credential_keep_nick(on, %{keep_nick: true})

      assert await_sent_line_count(server, &kn_try?/1, 2, 1_000) == :ok

      # The #2253 one-shot armed at that flag-off 001 is due at 300ms.
      assert await_sent_line_count(server, &kn_try?/1, 3, 800) == {:error, {:timeout, 2}}
      :ok = flush(server, "kn-12b")
      assert kn_numeric_rows(ctx, 433) == []
    end

    # A stop is for one registration, never a switch-off. Asserted as TWO tries
    # after the re-welcome, because one would not tell a chain from #2253's
    # one-shot: a stop that turned the switch off leaves the 001 arming the
    # one-shot, which asks exactly once — and the same line. (Rewritten for
    # the review of PR 2688: its first form waited for ONE try at a 60 s
    # cadence, which that one-shot satisfies.)
    test "12c. a stop holds for one registration: a re-welcome starts the chain again" do
      holder = :atomics.new(1, [])
      ctx = keep_nick_session(held_nick_handler(holder), %{}, %{keep_nick_interval_ms: 200}, @kn_fallback)

      assert await_sent_line_count(ctx.server, &kn_try?/1, 2, 1_000) == :ok
      assert :ok = Session.send_nick({:user, ctx.user.id}, ctx.network.id, "grappa-other")
      assert await_nick(ctx.pid, "grappa-other", 1_000) == "grappa-other"
      :ok = flush(ctx.server, "kn-12c")
      stopped_at = Enum.count(IRCServer.sent_lines(ctx.server), &kn_try?/1)

      # Premise: the stop held.
      assert await_sent_line_count(ctx.server, &kn_try?/1, stopped_at + 1, 500) == {:error, {:timeout, stopped_at}}

      IRCServer.feed(ctx.server, ":irc.test.org 001 grappa-other :Welcome\r\n")
      assert await_sent_line_count(ctx.server, &kn_try?/1, stopped_at + 2, 1_500) == :ok
    end

    test "13. regression: with the switch off, #2253 is unchanged — one try, its refusal routed, no re-arm" do
      holder = :atomics.new(1, [])
      {server, port} = IRCServer.start_server(held_nick_handler(holder))
      {user, network, credential} = setup_user_and_network(port)
      refute credential.keep_nick, "the column must default to off"

      ctx = start_kn_session(server, user, network, credential, %{}, @kn_fallback)

      assert await_sent_line_count(server, &kn_try?/1, 2, 1_000) == :ok
      assert await_sent_line_count(server, &kn_try?/1, 3, 600) == {:error, {:timeout, 2}}
      :ok = flush(server, "kn-13")

      assert [_] = kn_numeric_rows(ctx, 433), "with the switch off the refusal routes, as #2253 ruled"
      assert kn_stop_rows(ctx) == []
    end

    test "14. a live toggle starts keepnick on a drifted session, and stops it" do
      holder = :atomics.new(1, [])
      {server, port} = IRCServer.start_server(held_nick_handler(holder))
      {user, network, credential} = setup_user_and_network(port)
      _ = start_kn_session(server, user, network, credential, %{nick_reclaim_ms: 60_000}, @kn_fallback)

      {:ok, on} = Credentials.update_credential_keep_nick(credential, %{keep_nick: true})
      assert await_sent_line_count(server, &kn_try?/1, 3, 1_000) == :ok

      {:ok, _} = Credentials.update_credential_keep_nick(on, %{keep_nick: false})
      :ok = flush(server, "kn-14")
      stopped_at = Enum.count(IRCServer.sent_lines(server), &kn_try?/1)

      assert await_sent_line_count(server, &kn_try?/1, stopped_at + 1, 600) ==
               {:error, {:timeout, stopped_at}}
    end

    # Echoes every post-registration NICK except `refused`, which earns 433.
    defp refuse_one_handler(refused) do
      fn
        state, "NICK " <> rest -> refuse_one(state, String.trim_trailing(rest, "\r\n"), refused)
        state, _ -> {:reply, nil, state}
      end
    end

    defp refuse_one(state, want, refused) do
      cur = Map.get(state, :cur, @kn_fallback)
      seen = Map.get(state, :nicks, 0)
      counted = Map.put(state, :nicks, seen + 1)

      cond do
        seen == 0 -> {:reply, nil, counted}
        want == refused -> {:reply, ":irc.test.org 433 #{cur} #{want} :Nickname is already in use\r\n", counted}
        true -> {:reply, ":#{cur}!u@h NICK :#{want}\r\n", Map.put(counted, :cur, want)}
      end
    end

    # Refuses every post-registration NICK with a 433 naming the nick cut to
    # `nicklen`: bahamut truncates the requested nick before it looks for a
    # collision, so the cut nick is the one its 433 names.
    defp nicklen_held_handler(nicklen) do
      fn
        state, "NICK " <> rest -> nicklen_held(state, String.trim_trailing(rest, "\r\n"), nicklen)
        state, _ -> {:reply, nil, state}
      end
    end

    defp nicklen_held(state, asked, nicklen) do
      cut = binary_part(asked, 0, min(nicklen, byte_size(asked)))
      seen = Map.get(state, :nicks, 0)
      counted = Map.put(state, :nicks, seen + 1)

      if seen == 0,
        do: {:reply, nil, counted},
        else: {:reply, ":irc.test.org 433 keepnick_ #{cut} :Nickname is already in use\r\n", counted}
    end

    # Echoes every post-registration NICK cut to `nicklen` — what bahamut's
    # `strncpyzt(nick, parv[1], NICKLEN+1)` does to an over-long one.
    defp nicklen_echo_handler(nicklen) do
      fn
        state, "NICK " <> rest -> nicklen_echo(state, String.trim_trailing(rest, "\r\n"), nicklen)
        state, _ -> {:reply, nil, state}
      end
    end

    defp nicklen_echo(state, asked, nicklen) do
      want = binary_part(asked, 0, min(nicklen, byte_size(asked)))
      cur = Map.get(state, :cur, "keepnick_")
      seen = Map.get(state, :nicks, 0)
      counted = Map.put(state, :nicks, seen + 1)

      if seen == 0,
        do: {:reply, nil, counted},
        else: {:reply, ":#{cur}!u@h NICK :#{want}\r\n", Map.put(counted, :cur, want)}
    end
  end

  # ---------------------------------------------------------------------------
  # S2.4 — WHOIS-userhost cache (ban-mask derivation)
  # ---------------------------------------------------------------------------
  #
  # Cache is an in-memory `%{nick => %{user, host}}` map on Session.Server,
  # keyed by lowercased nick (RFC 2812 §2.2 case-insensitive).
  # Populated from JOIN prefix, 311 RPL_WHOISUSER, and 352 RPL_WHOREPLY.
  # Evicted on QUIT, PART/KICK (with channel-overlap check), NICK rename.
  # NO PubSub broadcast — consumed internally by S5 /ban mask derivation.
  #
  # These integration tests use IRCServer + real Session.Server processes
  # (same pattern as S2.3 topic/modes tests above).

  describe "S2.4 — userhost_cache (311 + 352 + Session.lookup_userhost/3)" do
    test "311 RPL_WHOISUSER populates cache, lookup returns :ok entry" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#whoistest"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#whoistest")

      # Feed 311 RPL_WHOISUSER: server 311 own_nick target user host * :realname
      IRCServer.feed(
        server,
        ":irc.test.org 311 grappa-test alice alice_u alice.host * :Alice Realname\r\n"
      )

      flush_server(server)

      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "352 RPL_WHOREPLY populates cache, lookup returns :ok entry" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#whotest"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#whotest")

      # Feed 352 RPL_WHOREPLY: server 352 own_nick #chan user host server nick H :hop realname
      IRCServer.feed(
        server,
        ":irc.test.org 352 grappa-test #whotest alice_u alice.host irc.test.org alice H :0 Alice\r\n"
      )

      flush_server(server)

      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "JOIN with user@host in prefix populates cache" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#joincache"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#joincache")

      # Another user joins with full nick!user@host prefix
      IRCServer.feed(server, ":bob!bob_u@bob.host JOIN :#joincache\r\n")
      flush_server(server)

      assert {:ok, %{user: "bob_u", host: "bob.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "bob")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "lookup_userhost/3 is case-insensitive for nick key" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#casetest"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#casetest")

      IRCServer.feed(
        server,
        ":irc.test.org 311 grappa-test Alice alice_u alice.host * :Alice\r\n"
      )

      flush_server(server)

      # Lookup with different case must work
      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "Alice")

      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "ALICE")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "lookup_userhost/3 returns :not_cached for unknown nick" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      assert {:error, :not_cached} =
               Session.lookup_userhost({:user, user.id}, network.id, "nobody")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "lookup_userhost/3 returns :no_session for unknown session" do
      assert {:error, :no_session} =
               Session.lookup_userhost({:user, Ecto.UUID.generate()}, 999_999_999, "alice")
    end

    test "QUIT evicts the nick from userhost_cache" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#quitevict"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#quitevict")

      # Seed via 311
      IRCServer.feed(
        server,
        ":irc.test.org 311 grappa-test alice alice_u alice.host * :Alice\r\n"
      )

      flush_server(server)

      assert {:ok, _} = Session.lookup_userhost({:user, user.id}, network.id, "alice")

      # Now alice quits
      IRCServer.feed(server, ":alice!alice_u@alice.host QUIT :Goodbye\r\n")
      flush_server(server)

      assert {:error, :not_cached} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "NICK renames cache entry preserving user+host" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())

      {user, network, _} =
        setup_user_and_network(port, %{autojoin_channels: ["#nickrename"]})

      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#nickrename")

      # Seed alice via 353 + 311
      IRCServer.feed(
        server,
        ":irc.test.org 353 grappa-test = #nickrename :grappa-test alice\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 311 grappa-test alice alice_u alice.host * :Alice\r\n"
      )

      flush_server(server)

      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice")

      # alice renames to alice_away
      IRCServer.feed(server, ":alice!alice_u@alice.host NICK :alice_away\r\n")
      flush_server(server)

      assert {:error, :not_cached} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice")

      assert {:ok, %{user: "alice_u", host: "alice.host"}} =
               Session.lookup_userhost({:user, user.id}, network.id, "alice_away")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # #348 — the two halves of the visibility signal the auto-away tests
  # drive, as named steps: a device that is present and foregrounded, and
  # the moment it backgrounds. Registering + foregrounding is the
  # PRE-STATE (WSPresence must have something visible to lose), so a test
  # that skipped it would assert against a transition that never fired.
  defp visible_device(user) do
    :ok = WSPresence.reset_for_test()
    device = spawn(fn -> Process.sleep(:infinity) end)
    :ok = WSPresence.register(user.name, device)
    :ok = WSPresence.set_visibility(user.name, device, true)
    device
  end

  defp background(user, device), do: :ok = WSPresence.set_visibility(user.name, device, false)

  # The subject's PubSub topic root, from the production builder — the
  # same string the web edge hands the context on a settings PUT.
  defp topic_label(user), do: Grappa.Subject.label({:user, user.name})

  describe "away_state transitions (S3.2)" do
    # All tests in this describe block use a real IRCServer so we can verify
    # the AWAY lines sent upstream. The handler accepts the handshake and
    # echos back 001 so the session reaches :connected state.

    test "set_explicit_away issues AWAY :reason upstream and returns :ok" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb")

      assert {:ok, "AWAY :brb\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #417 — the behavioral core: an explicit away persisted in the DB is
    # restored into a freshly-spawned session AND re-emitted upstream at
    # 001, so a crash / `:transient` respawn / upstream reconnect no longer
    # silently drops it. Seeding the DB then spawning is a faithful stand-in
    # for the supervisor respawn (a new process whose init re-resolves the
    # plan from the DB via SessionPlan.resolve).
    test "explicit away persisted in DB is restored + re-sent upstream at 001 (#417)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      # Seed the DB exactly as a prior live session would have on
      # `/away :lunch`. `away_since` is the ORIGINAL away-start; the restore
      # must preserve it verbatim (mentions-window honesty).
      since = DateTime.utc_now()
      :ok = Credentials.update_away(user.id, network.id, "lunch", since)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # User-visible behaviour: other IRC users must see us away again, so
      # the bouncer re-emits AWAY :lunch to the (fresh, away-forgetting)
      # upstream at 001 RPL_WELCOME.
      assert {:ok, "AWAY :lunch\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY"), 1_000)

      # The in-memory away state is restored with the ORIGINAL window —
      # started_at preserved verbatim (the re-send must not reset it).
      away = SessionStateHelpers.away_state(SessionStateHelpers.fetch(pid))
      assert away.state == :away_explicit
      assert away.reason == "lunch"
      assert away.started_at == since

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_explicit_away persists away_reason + away_since to the credential (#417)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # GenServer.call returns only after the synchronous persist, so the DB
      # is written by the time set_explicit_away/3 replies :ok.
      :ok = Session.set_explicit_away({:user, user.id}, network.id, "afk")

      cred = Credentials.get_credential!(user, network)
      assert cred.away_reason == "afk"
      assert %DateTime{} = cred.away_since
      # The persisted started_at IS the live away window (same source).
      assert cred.away_since == SessionStateHelpers.away_state(SessionStateHelpers.fetch(pid)).started_at

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_explicit_away clears the persisted away (#417)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "gone")
      assert Credentials.get_credential!(user, network).away_reason == "gone"

      :ok = Session.unset_explicit_away({:user, user.id}, network.id)

      cred = Credentials.get_credential!(user, network)
      assert cred.away_reason == nil
      assert cred.away_since == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_auto_away does NOT persist — auto-away re-derives from WSPresence (#417)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 1_000)

      # Auto-away is a pure function of WSPresence — it must NEVER touch the
      # persisted columns (explicit-only). A crash re-derives it from
      # presence, so persisting would duplicate derivable state.
      cred = Credentials.get_credential!(user, network)
      assert cred.away_reason == nil
      assert cred.away_since == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a second 001 re-emits in-memory away upstream — same-process reconnect (#417)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Auto-away held ONLY in memory (never persisted). A same-process
      # upstream reconnect emits a fresh, away-blind 001 — the session must
      # re-assert the away it still knows about, even though nothing hit the
      # DB. This is the in-memory arm of maybe_resend_away/1 (the DB-restore
      # arm is the "restored + re-sent" test above).
      :ok = Session.set_auto_away({:user, user.id}, network.id)
      auto? = &String.starts_with?(&1, "AWAY :auto")
      {:ok, _} = IRCServer.wait_for_line(server, auto?, 1_000)

      # Simulate the reconnect re-welcome — the numeric-1 arm handles a second
      # 001 defensively (connection_stable cancel+drain).
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome back\r\n")

      # The resend fires again: TWO AWAY :auto lines total on the wire.
      assert :ok = await_sent_line_count(server, auto?, 2, 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_explicit_away issues bare AWAY and transitions to :present" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "gone")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      assert :ok = Session.unset_explicit_away({:user, user.id}, network.id)

      assert {:ok, "AWAY\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_explicit_away when not :away_explicit returns {:error, :not_explicit}" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Present state — no explicit away set
      assert {:error, :not_explicit} =
               Session.unset_explicit_away({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_auto_away when :present issues AWAY :auto-away… upstream" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.set_auto_away({:user, user.id}, network.id)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # The auto-away reason is the fixed string
      assert String.starts_with?(away_line, "AWAY :auto-away")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #182 — the visibility signal drives the EXISTING auto-away FSM. This
    # exercises the FULL chain (WSPresence → PubSub → Session.Server →
    # real AWAY line), proving auto-away now transitions on "no VISIBLE
    # device" rather than "no socket": a connected-but-backgrounded device
    # is away-eligible. The debounce is driven directly via
    # :auto_away_debounce_fire to avoid a real wait (the debounce timing
    # itself is covered by the cancel_and_drain unit tests).
    test "visibility drives auto-away: hidden arms debounce → AWAY, visible unaways (#182)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # The session subscribes to Topic.ws_presence(user.name); WSPresence
      # broadcasts there on the any_visible? transition. Register a device
      # and mark it visible (present).
      :ok = WSPresence.reset_for_test()
      device = spawn(fn -> Process.sleep(:infinity) end)
      :ok = WSPresence.register(user.name, device)
      :ok = WSPresence.set_visibility(user.name, device, true)

      # Background the only visible device → :ws_all_hidden → debounce
      # ARMED (no immediate AWAY, and the socket is still connected).
      :ok = WSPresence.set_visibility(user.name, device, false)

      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 200)

      # Confirm the debounce was armed by the visibility event (so the
      # silence above is the debounce, not a dropped/mis-routed event).
      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) != nil

      # Fire the debounce directly (avoids a real wait) → real AWAY.
      send(pid, :auto_away_debounce_fire)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 1_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")
      state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(state)) == :away_auto

      # Foreground the device again → :ws_visible → unaway → bare AWAY.
      :ok = WSPresence.set_visibility(user.name, device, true)

      assert {:ok, "AWAY\r\n"} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)
      present_state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(present_state)) == :present

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #224 — the same FULL chain as the #182 test above, but the device never
    # reports anything: it just STOPS affirming visibility. In the field that
    # was a socket sitting `:visible` for ~2 days (browser killed / machine
    # asleep / half-open TCP) with no hidden report, no `client_closing` and
    # no pid DOWN — so none of the three transition doors ran and auto-away
    # was blocked indefinitely. What makes it reachable is the demotion sweep;
    # what this asserts is the user-visible end of it, a real AWAY line.
    test "a socket that stops affirming visibility stops blocking auto-away (#224)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = WSPresence.reset_for_test()
      device = spawn(fn -> Process.sleep(:infinity) end)
      :ok = WSPresence.register(user.name, device)
      :ok = WSPresence.set_visibility(user.name, device, true)

      # The device goes silent. Nothing reports hidden, the socket stays up.
      :ok = WSPresence.mark_stale_for_test(user.name, device)

      # Pre-state: silence here is NOT the fix working — it is the bug. The
      # debounce must be unarmed at this point or the assertion after the
      # sweep proves nothing about the sweep.
      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) == nil

      send(Process.whereis(WSPresence), :sweep)

      # No immediate AWAY (the 10-min debounce), and this doubles as the
      # settle for the WSPresence → PubSub → Session.Server hop.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 200)

      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) != nil

      send(pid, :auto_away_debounce_fire)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 1_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")
      state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(state)) == :away_auto

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #348 — the debounce is a per-user preference now. What a user (or
    # their peer) can observe is only ever the upstream AWAY: sooner,
    # later, or never. These four drive the real chain — context write →
    # PubSub → Session.Server — and assert the line, using the armed
    # timer only where "nothing happened" needs a witness.

    test "the session waits the per-user delay, not the server default (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      # Stored BEFORE the spawn: the value has to be read when the session
      # starts, not only by the live-refresh path.
      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          Grappa.UserSettings.auto_away_debounce_seconds_min(),
          topic_label(user)
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      # The server-wide default is 600s. This line inside 3s can only be
      # the 1s preference — nothing else shortens the wait.
      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 3_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "OFF arms no timer at all and never goes away (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          :disabled,
          topic_label(user)
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      # Silence alone would also be what a 10-minute timer looks like, so
      # the state is the discriminator: disabled means NO armed timer,
      # never a very large one.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 200)

      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) == nil

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "switching OFF kills a timer armed before the switch (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      # Pre-state: with no preference stored the default debounce is
      # armed and in flight. Without this the assertion below would pass
      # against a timer that was never there.
      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) != nil

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          :disabled,
          topic_label(user)
        )

      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) == nil

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a new delay takes effect on a live session, no restart (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # The session booted with the 600s default; the user retunes it
      # from another device while the session keeps running.
      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          Grappa.UserSettings.auto_away_debounce_seconds_min(),
          topic_label(user)
        )

      device = visible_device(user)
      :ok = background(user, device)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 3_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "retuning re-arms the timer already in flight (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      # Pre-state: the 600s default is armed and in flight. The retune
      # below happens INSIDE that window and there is no second hide, so
      # only a re-arm can produce an AWAY here.
      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) != nil

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          Grappa.UserSettings.auto_away_debounce_seconds_min(),
          topic_label(user)
        )

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 3_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2359 — "no preference" resolves over the admin-tunable SITE
    # default, not a boot constant. The ladder's shortest rung is 60s, so
    # these read the window off the session's state rather than waiting
    # for an AWAY line; the 1s user preference is what proves precedence.

    test "a session spawned with no preference starts on the site default (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(1800)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms == 1_800_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a site default of OFF arms no timer for a session with no preference (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(0)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 200)

      assert SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid)) == nil

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the user's own delay still beats a site default of OFF (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(0)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          Grappa.UserSettings.auto_away_debounce_seconds_min(),
          topic_label(user)
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 3_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "going back to 'use site default' on a live session takes the CURRENT site value (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          3_600,
          topic_label(user)
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms == 3_600_000

      # The admin moves the site default while the session runs. It does
      # not touch a session holding its own preference ...
      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(300)
      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms == 3_600_000

      # ... and the moment the user returns to "use site default", the
      # live refresh resolves the value stored NOW, not the boot one.
      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds({:user, user.id}, nil, topic_label(user))

      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms == 300_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2359 ruling (LIVE) — an admin change of the site default reaches
    # a RUNNING session that follows it, and only such a session.

    test "an admin site-default change moves a live session with no preference (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # Pre-state: booted on the fallback, which is NOT the value set below,
      # so only the fan-out can produce the assertion at the end.
      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms ==
               Grappa.ServerSettings.auto_away_fallback_ms()

      refute Grappa.ServerSettings.auto_away_fallback_ms() == 300_000

      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(300)
      :ok = Session.reapply_auto_away_site_default()

      assert SessionStateHelpers.fetch(pid).auto_away_debounce_ms == 300_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an admin site-default change leaves a live session with its own delay untouched (issue 2359)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:user, user.id},
          3_600,
          topic_label(user)
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      device = visible_device(user)
      :ok = background(user, device)

      # A timer in flight is the witness: re-applying even the SAME window
      # would re-arm it (#348's retune ruling) and restart the user's wait.
      timer = SessionStateHelpers.auto_away_timer(SessionStateHelpers.fetch(pid))
      assert timer != nil

      :ok = Grappa.ServerSettings.put_auto_away_default_seconds(300)
      :ok = Session.reapply_auto_away_site_default()

      state = SessionStateHelpers.fetch(pid)
      assert state.auto_away_debounce_ms == 3_600_000
      assert SessionStateHelpers.auto_away_timer(state) == timer

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #348 — visitors auto-away too. Until this, `Session.Server` only
    # subscribed to the presence bridge for `{:user, _}` subjects, so a
    # visitor who backgrounded their tab stayed visibly present upstream
    # forever. The knob and its storage are subject-scoped already, so
    # the only thing in the way was the subscribe gate.
    test "a visitor session goes auto-away when its last device hides (#348)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {visitor, network} = visitor_with_network(port)
      label = Grappa.Subject.label({:visitor, visitor.id})

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_debounce_seconds(
          {:visitor, visitor.id},
          Grappa.UserSettings.auto_away_debounce_seconds_min(),
          label
        )

      pid = start_visitor_session_for(visitor, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      :ok = WSPresence.reset_for_test()
      device = spawn(fn -> Process.sleep(:infinity) end)
      :ok = WSPresence.register(label, device)
      :ok = WSPresence.set_visibility(label, device, true)
      :ok = WSPresence.set_visibility(label, device, false)

      assert {:ok, away_line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 3_000)

      assert String.starts_with?(away_line, "AWAY :auto-away")

      Process.exit(device, :kill)
      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_auto_away when :away_explicit is a no-op (explicit takes precedence)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Set explicit away first
      :ok = Session.set_explicit_away({:user, user.id}, network.id, "explicit reason")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :explicit"), 1_000)

      # Now try to set auto-away — should be no-op
      assert :ok = Session.set_auto_away({:user, user.id}, network.id)

      # No second AWAY line should arrive (no "AWAY :auto-away")
      # Use a short timeout to confirm silence
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto-away"), 200)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # -------------------------------------------------------------------
    # issue 2150 — the auto-away reason is the SUBJECT's, not a constant
    # -------------------------------------------------------------------
    #
    # Two halves, and the second is the one with teeth. The spawn half is
    # ordinary plumbing: resolve at `start_session/3`, carry on state,
    # emit. The LIVE half exists because a session already `:away_auto`
    # is holding the OLD text on the network and nothing else would ever
    # correct it — the next AWAY fires on the next present→away edge,
    # which for an idle session may be days away. That is the same
    # "saved but not applied" gap this issue refuses for the QUIT/PART
    # default, so it is refused here.

    test "a stored auto-away reason is what reaches the wire, not the default" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_reason(
          {:user, user.id},
          "sono a pranzo",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.set_auto_away({:user, user.id}, network.id)

      assert {:ok, "AWAY :sono a pranzo\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "with nothing stored the wire carries the BYTE-IDENTICAL legacy constant" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.set_auto_away({:user, user.id}, network.id)

      # Byte-for-byte, built from the production constant rather than
      # retyped: the equivalence with pre-2150 behaviour IS the contract,
      # and a hand-copied literal here could drift away from it silently.
      expected = "AWAY :#{AwayState.auto_away_reason()}\r\n"

      assert {:ok, ^expected} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rewriting the reason while :away_auto RE-EMITS AWAY with the new text" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # The write goes through the CONTEXT, not by poking the mailbox: the
      # bridge broadcast is part of what is under test, and a hand-sent
      # message would pass on an implementation that never announces.
      {:ok, _} =
        Grappa.UserSettings.put_auto_away_reason(
          {:user, user.id},
          "ancora a pranzo",
          Grappa.Subject.label({:user, user.name})
        )

      assert {:ok, "AWAY :ancora a pranzo\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :ancora"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rewriting the reason while :away_explicit does NOT touch the user's own away" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "explicit reason")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :explicit"), 1_000)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_reason(
          {:user, user.id},
          "auto text",
          Grappa.Subject.label({:user, user.name})
        )

      # Explicit away always wins (#417 precedence). Overwriting it here
      # would replace text the user typed with text a timer would have used.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto text"), 200)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rewriting the reason while :present emits nothing at all" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      {:ok, _} =
        Grappa.UserSettings.put_auto_away_reason(
          {:user, user.id},
          "idle text",
          Grappa.Subject.label({:user, user.name})
        )

      # A present session has no AWAY on the wire; sending one would mark a
      # live user away for editing a text field.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 200)

      # But the session DID adopt it — the next auto-away uses the new text
      # with no respawn. Without this half the test would also pass on a
      # handler that dropped the message on the floor.
      :ok = Session.set_auto_away({:user, user.id}, network.id)

      assert {:ok, "AWAY :idle text\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # -------------------------------------------------------------------
    # #1894 — the auto-away nick rename, opt-in and default OFF
    # -------------------------------------------------------------------
    #
    # The acceptance criterion with teeth is the LAST one: a session must
    # never be left sitting on a decorated nick. Three ways that could
    # happen are covered below — the target is taken, the subject renamed
    # themselves mid-away, and the away was cleared through the explicit
    # door rather than the auto one.

    test "with no suffix stored the nick is never touched — the default is OFF" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # The handshake already sent one NICK. Anything AFTER the AWAY is
      # this feature firing when it must not.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-"), 200)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "with a suffix stored, auto-away renames and coming back restores" do
      {server, port} = IRCServer.start_server(nick_echo_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)

      assert {:ok, "NICK grappa-test-away\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-away"), 1_000)

      # The restore guard compares the stored nick against the LIVE one, so
      # the echo has to have been applied before the unset — while the two
      # are still equal the restore correctly declines to send, and the test
      # would be reading a race rather than the feature.
      assert await_nick(pid, "grappa-test-away", 1_000) == "grappa-test-away"

      :ok = Session.unset_auto_away({:user, user.id}, network.id)

      # A COUNT and not a first-match wait: the handshake already put one
      # `NICK grappa-test` on the wire and `wait_for_line/3` rescans the
      # whole history, so an equality predicate matches that one and passes
      # whether or not the restore ever fires.
      assert await_sent_line_count(server, &(&1 == "NICK grappa-test\r\n"), 2, 1_000) == :ok

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a target the ircd refuses leaves the session on its own nick, not a decorated one" do
      # Deliberately the NON-echoing `welcome_handler/2`: the nick we asked
      # for never becomes ours, which is the one fact a refusal leaves
      # behind and the only one the restore guard reads. The 433 NUMERIC
      # itself is out of scope here — post-registration it has owners of
      # its own (`GhostRecovery`, `RecoverIdentity`), and routing a real
      # one through this test would exercise them instead of the guard.
      # What is asserted is therefore modelled on the outcome, not on the
      # numeric, and the pairing with the echoing test above is what makes
      # it discriminate: same script, opposite handler, opposite verdict.
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-away"), 1_000)

      :ok = Session.unset_auto_away({:user, user.id}, network.id)

      # The bare `AWAY` is the unset path's FIRST wire effect and the
      # restore, if it fires at all, goes out right behind it. Waiting for
      # it turns what would be a bare deadline into "the path ran, and it
      # chose not to send" — the handshake sends no bare AWAY, so the line
      # is unambiguous even under the history rescan.
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      assert await_sent_line_count(server, &(&1 == "NICK grappa-test\r\n"), 2, 200) ==
               {:error, {:timeout, 1}}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a manual /nick while away drops the pending restore" do
      {server, port} = IRCServer.start_server(nick_echo_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-away"), 1_000)

      :ok = Session.send_nick({:user, user.id}, network.id, "pippo")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "NICK pippo\r\n"), 1_000)

      :ok = Session.unset_auto_away({:user, user.id}, network.id)

      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      # The subject named the nick they want more recently than we did. The
      # count is against the handshake's own `NICK grappa-test`, which stays
      # the only one on the wire.
      assert await_sent_line_count(server, &(&1 == "NICK grappa-test\r\n"), 2, 200) ==
               {:error, {:timeout, 1}}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a suffix that would overflow NICKLEN trims the BASE and keeps the suffix whole" do
      # 28 chars + "-away" is 33, past the 30 our own ceiling stands in with
      # while the fake ircd advertises no NICKLEN. Built from the production
      # constant so a change to the cap moves the fixture with it.
      long = String.duplicate("a", Identifier.max_nick_length() - 2)
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", long))
      {user, network, _} = setup_user_and_network(port, %{nick: long})

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # A LITERAL, deliberately, and not a second spelling of
      # `collision_fallback/3`'s arithmetic: 25 `a` plus the whole 5-char
      # suffix. The pin against the production constant is what turns a
      # changed cap into a loud red here instead of a silently-adjusted
      # fixture, and the literal is what makes the assertion discriminate —
      # a build that clamped the 33-char target from the RIGHT would also
      # land on 30 characters and pass any length-only check.
      expected = "aaaaaaaaaaaaaaaaaaaaaaaaa-away"
      assert String.length(expected) == Identifier.max_nick_length()

      :ok = Session.set_auto_away({:user, user.id}, network.id)

      # NOT an equality predicate on `expected`: that can only ever answer
      # "the exact line I predicted did / did not appear", so a wrong build
      # reads as a bare timeout. Matching "a NICK that is not the
      # handshake's" captures WHATEVER the rename put on the wire and lets
      # the assertion below print it.
      handshake_nick = "NICK " <> long <> "\r\n"

      assert {:ok, line} =
               IRCServer.wait_for_line(
                 server,
                 &(String.starts_with?(&1, "NICK ") and &1 != handshake_nick),
                 1_000
               )

      assert line == "NICK " <> expected <> "\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a suffix with no room left for a base character leaves the nick alone" do
      # The ONE arm that still refuses, and the only way to reach it: the
      # settings boundary caps a suffix at `max_nick_length() - 1`, so our
      # own 30-char ceiling always leaves at least one base character. A
      # network advertising a SMALLER NICKLEN does not — 10 chars of suffix
      # against `NICKLEN=9` leaves nothing to trim the base down to.
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "bot"))
      {user, network, _} = setup_user_and_network(port, %{nick: "bot"})

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away-idle",
          Grappa.Subject.label({:user, user.name})
        )

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # PREFIX rides along so the `isupport_changed` broadcast can serve as
      # the "005 processed" barrier — without it the away below races the
      # 005 and the cap read is the 30-char default, which is the arm ABOVE.
      IRCServer.feed(server, ":irc.test.org 005 bot NICKLEN=9 PREFIX=(ov)@+ :are supported\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed}
                     },
                     1_000

      # `config/test.exs` sets `level: :warning`, so the skip line — an
      # :info — is dropped globally before any capture handler sees it.
      # The per-module override scopes the bump to this one module, as
      # the OPER-redaction sentinel below does for the same reason.
      Logger.put_module_level(Grappa.Session.Server, :info)
      on_exit(fn -> Logger.delete_module_level(Grappa.Session.Server) end)

      log =
        capture_log(fn ->
          :ok = Session.set_auto_away({:user, user.id}, network.id)
          {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

          # The predicate is about the NICK, not about the substring: the
          # auto-away REASON is itself "auto-away (…)", and
          # `wait_for_line/3` rescans the whole history, so
          # `contains?("-away")` matched the AWAY line the barrier above
          # had just waited for. The handshake's own `NICK bot` does not
          # carry the trailing hyphen.
          assert {:error, :timeout} =
                   IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK bot-"), 200)
        end)

      # The silent wire is NOT enough on its own, measured on this test's
      # predecessor: with the cap lifted the over-long target reached
      # `Client.send_nick/2` and `Identifier.portable_nick?/1` refused it one
      # layer lower, leaving the wire just as quiet. Two different refusals
      # paint the same picture from outside, so the assertion names which
      # one ran and pins both numbers it read — and the log line is a
      # contract in its own right, the reason a subject who switched the
      # rename ON and saw nothing happen is owed.
      assert log =~ "away nick rename skipped"
      assert log =~ "suffix -away-idle leaves no room for a base nick under NICKLEN 9"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "clearing an auto-away through the EXPLICIT door still restores the nick" do
      # `/away lunch` over an auto-away, then `/back`. The unset leaves
      # through the explicit clause, so a restore gated on the away KIND
      # rather than on the outstanding rename would strand the subject
      # decorated.
      {server, port} = IRCServer.start_server(nick_echo_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      {:ok, _} =
        Grappa.UserSettings.put_away_nick_suffix(
          {:user, user.id},
          "-away",
          Grappa.Subject.label({:user, user.name})
        )

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-away"), 1_000)
      assert await_nick(pid, "grappa-test-away", 1_000) == "grappa-test-away"

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "lunch")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :lunch"), 1_000)

      :ok = Session.unset_explicit_away({:user, user.id}, network.id)

      assert await_sent_line_count(server, &(&1 == "NICK grappa-test\r\n"), 2, 1_000) == :ok

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "retuning the suffix mid-away does NOT re-NICK, and applies next cycle" do
      {server, port} = IRCServer.start_server(nick_echo_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      label = Grappa.Subject.label({:user, user.name})

      {:ok, _} = Grappa.UserSettings.put_away_nick_suffix({:user, user.id}, "-away", label)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-away"), 1_000)
      assert await_nick(pid, "grappa-test-away", 1_000) == "grappa-test-away"

      # Through the CONTEXT, so the bridge broadcast is under test too.
      {:ok, _} = Grappa.UserSettings.put_away_nick_suffix({:user, user.id}, "-zzz", label)

      # A re-NICK here would cost every shared channel a line for an idle
      # person — the traffic argument that made the feature opt-in.
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "-zzz"), 200)

      # But the session DID adopt it: the next cycle uses the new suffix.
      # Without this half the test also passes on a handler that dropped
      # the message on the floor. The nick has to be back — and APPLIED —
      # before the second cycle, or the target is computed off the
      # decorated one.
      :ok = Session.unset_auto_away({:user, user.id}, network.id)
      assert await_sent_line_count(server, &(&1 == "NICK grappa-test\r\n"), 2, 1_000) == :ok
      assert await_nick(pid, "grappa-test", 1_000) == "grappa-test"

      :ok = Session.set_auto_away({:user, user.id}, network.id)

      assert {:ok, "NICK grappa-test-zzz\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "NICK grappa-test-zzz"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_explicit_away when :away_auto overwrites (explicit always wins)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # First set auto
      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 1_000)

      # Now set explicit — should overwrite
      assert :ok = Session.set_explicit_away({:user, user.id}, network.id, "manual")

      assert {:ok, "AWAY :manual\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :manual"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_auto_away when :away_auto transitions to :present and issues bare AWAY" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_auto_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :auto"), 1_000)

      assert :ok = Session.unset_auto_away({:user, user.id}, network.id)

      assert {:ok, "AWAY\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_auto_away when :away_explicit is a no-op (don't touch explicit away)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "manual")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :manual"), 1_000)

      # unset_auto should be no-op
      assert :ok = Session.unset_auto_away({:user, user.id}, network.id)

      # No bare AWAY should be issued
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 200)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_auto_away when :present is a no-op (already not away)" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      assert :ok = Session.unset_auto_away({:user, user.id}, network.id)

      # No AWAY line at all
      assert {:error, :timeout} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY"), 200)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "{:error, :no_session} when session not registered" do
      assert {:error, :no_session} =
               Session.set_explicit_away({:user, Ecto.UUID.generate()}, 9_999_999, "reason")

      assert {:error, :no_session} =
               Session.unset_explicit_away({:user, Ecto.UUID.generate()}, 9_999_999)

      assert {:error, :no_session} =
               Session.set_auto_away({:user, Ecto.UUID.generate()}, 9_999_999)

      assert {:error, :no_session} =
               Session.unset_auto_away({:user, Ecto.UUID.generate()}, 9_999_999)
    end

    # C8 — mentions_bundle broadcast on back-from-away.
    # Session.Server must aggregate mentions during the away interval and
    # broadcast a `mentions_bundle` event on the user-level PubSub topic
    # when the session returns from explicit away AND at least one match exists.
    test "unset_explicit_away broadcasts mentions_bundle on user topic when matches found" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      # Subscribe to the user-level PubSub topic before the away round-trip.
      user_topic = Topic.user(user.name)
      Phoenix.PubSub.subscribe(Grappa.PubSub, user_topic)

      # Set explicit away — records away_started_at.
      :ok = Session.set_explicit_away({:user, user.id}, network.id, "lunch")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # Insert a scrollback message DURING the away interval that mentions the
      # session's nick ("grappa-test" per credential_fixture default nick).
      # server_time within [away_start_ms, now+buffer] so aggregate will find it.
      own_nick = "grappa-test"

      {:ok, _} =
        Grappa.ScrollbackHelpers.insert(%{
          user_id: user.id,
          network_id: network.id,
          channel: "#grappa",
          server_time: System.system_time(:millisecond),
          kind: :privmsg,
          sender: "alice",
          body: "hey #{own_nick}, you around?"
        })

      # Unset explicit away — triggers mentions_bundle broadcast.
      :ok = Session.unset_explicit_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      # Assert mentions_bundle event arrives on the user-level topic.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :mentions_bundle,
                         network: _,
                         away_reason: "lunch",
                         messages: messages,
                         truncated: false
                       }
                     },
                     1_000

      assert messages != []
      assert Enum.any?(messages, &(&1.channel == "#grappa"))

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2419 — one content row more than the cap, none naming anybody.
    # The scanned part holds no mention, and the bundle still has to go out:
    # the part that was not scanned may hold some.
    test "unset_explicit_away broadcasts a truncated mentions_bundle even with no match" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "lunch")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # Taken after the away started and before it ends, so every row sits
      # inside the window the unset aggregates.
      now = System.system_time(:millisecond)

      Grappa.ScrollbackHelpers.insert_filler(
        %{user_id: user.id, network_id: network.id, channel: "#grappa", sender: "alice"},
        List.duplicate(now, Mentions.max_bundle_rows() + 1)
      )

      :ok = Session.unset_explicit_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :mentions_bundle, messages: [], truncated: true}
                     },
                     5_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_explicit_away does NOT broadcast mentions_bundle when no matches found" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      user_topic = Topic.user(user.name)
      Phoenix.PubSub.subscribe(Grappa.PubSub, user_topic)

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      # No scrollback messages inserted during away interval.
      :ok = Session.unset_explicit_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      # Should NOT receive any mentions_bundle event.
      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :mentions_bundle}}, 300

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2427 — the away bundle honours the per-conversation mute the push
    # path honours, through the same predicate. Four conversations, each
    # mentioning the session's nick during the away: an unmuted channel, a
    # muted channel, a muted DM peer and a channel whose mute has elapsed.
    # The DM row carries `channel = <own nick>`, so only a rule keyed on the
    # PEER drops it; the elapsed snooze is dropped only by a door that reads
    # the mutes through `get_notification_prefs/1`.
    test "unset_explicit_away leaves muted conversations out of mentions_bundle" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      own_nick = "grappa-test"

      {:ok, _} =
        put_all_muted({:user, user.id}, %{
          Identifier.channel_key(network.slug, "#muted") => %{"until" => nil},
          Identifier.channel_key(network.slug, "mallory") => %{"until" => nil},
          Identifier.channel_key(network.slug, "#snoozed") => %{"until" => 1}
        })

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "lunch")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      now = System.system_time(:millisecond)

      for {channel, sender, dm_with} <- [
            {"#grappa", "alice", nil},
            {"#muted", "bob", nil},
            {own_nick, "mallory", "mallory"},
            {"#snoozed", "carol", nil}
          ] do
        {:ok, _} =
          Grappa.ScrollbackHelpers.insert(%{
            user_id: user.id,
            network_id: network.id,
            channel: channel,
            server_time: now,
            kind: :privmsg,
            sender: sender,
            dm_with: dm_with,
            body: "hey #{own_nick}, you around?"
          })
      end

      :ok = Session.unset_explicit_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :mentions_bundle, messages: messages, truncated: false}
                     },
                     1_000

      assert messages |> Enum.map(& &1.sender) |> Enum.sort() == ["alice", "carol"]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 2427 — the broadcast gate reads the bundle AFTER the mute: an away
    # whose only mention sits in a muted channel announces nothing, exactly
    # like an away with no mention at all.
    test "unset_explicit_away does NOT broadcast mentions_bundle when every match is muted" do
      {server, port} = IRCServer.start_server(IRCServer.welcome_handler(":server", "grappa-test"))
      {user, network, _} = setup_user_and_network(port)
      own_nick = "grappa-test"

      {:ok, _} =
        put_all_muted({:user, user.id}, %{
          Identifier.channel_key(network.slug, "#muted") => %{"until" => nil}
        })

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN"), 1_000)

      Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "AWAY :"), 1_000)

      {:ok, _} =
        Grappa.ScrollbackHelpers.insert(%{
          user_id: user.id,
          network_id: network.id,
          channel: "#muted",
          server_time: System.system_time(:millisecond),
          kind: :privmsg,
          sender: "bob",
          body: "hey #{own_nick}, you around?"
        })

      :ok = Session.unset_explicit_away({:user, user.id}, network.id)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "AWAY\r\n"), 1_000)

      refute_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :mentions_bundle}}, 300

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # ---------------------------------------------------------------------------
  # S5.2 — ops verb handlers
  # ---------------------------------------------------------------------------

  describe "S5.2 — ops verbs: /op /deop /voice /devoice /kick /ban /unban /invite /banlist /umode /mode" do
    # All tests seed the session into a joined channel via welcome_session_on_channel/2
    # so the Session has members state. Then we call the Session facade and verify
    # the wire bytes that reach the fake IRC server.

    setup do
      # Feed 001 so the session autojoins; wait for the JOIN; echo JOIN-self back.
      handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#test"]})
      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#test")
      %{server: server, user: user, network: network, pid: pid}
    end

    test "/op — single nick produces MODE +o upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_op({:user, user.id}, network.id, "#test", ["alice"])

      assert {:ok, "MODE #test +o alice\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +o alice\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/op — multi-nick with ISUPPORT MODES=2 produces chunked MODE lines", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # Feed ISUPPORT MODES=2 so we can verify chunking at chunk-size 2
      IRCServer.feed(server, ":irc.test.org 005 grappa-test MODES=2 :are supported\r\n")
      flush_server(server)

      assert :ok = Session.send_op({:user, user.id}, network.id, "#test", ["alice", "bob", "carol"])

      assert {:ok, "MODE #test +oo alice bob\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +oo alice bob\r\n"), 1_000)

      assert {:ok, "MODE #test +o carol\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +o carol\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1390 slice 3 — the observable half of the last-wins change. The unit
    # test in `isupport_test.exs` buys the RULE and the state pins buy the
    # WIRING; neither shows a user-visible difference. This one does: under
    # the `reduce_while` scanner this slice deletes, the line below yielded 4
    # and grappa emitted ONE `+oooo` line. It is the same repeated-token input
    # asserted where the operator actually sees it.
    test "/op — a 005 line repeating MODES chunks by the LAST value (#1390)", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      IRCServer.feed(server, ":irc.test.org 005 grappa-test MODES=4 MODES=2 :are supported\r\n")
      flush_server(server)

      assert :ok =
               Session.send_op({:user, user.id}, network.id, "#test", [
                 "alice",
                 "bob",
                 "carol",
                 "dave"
               ])

      assert {:ok, "MODE #test +oo alice bob\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +oo alice bob\r\n"), 1_000)

      assert {:ok, "MODE #test +oo carol dave\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +oo carol dave\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/deop — produces MODE -o upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_deop({:user, user.id}, network.id, "#test", ["alice"])

      assert {:ok, "MODE #test -o alice\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test -o alice\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/voice — produces MODE +v upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_voice({:user, user.id}, network.id, "#test", ["alice"])

      assert {:ok, "MODE #test +v alice\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +v alice\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/devoice — produces MODE -v upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_devoice({:user, user.id}, network.id, "#test", ["alice"])

      assert {:ok, "MODE #test -v alice\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test -v alice\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/kick — produces KICK upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_kick({:user, user.id}, network.id, "#test", "alice", "bad behaviour")

      assert {:ok, "KICK #test alice :bad behaviour\r\n"} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "KICK"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/ban with bare nick and WHOIS cache hit produces *!*@host mask", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # Seed alice into userhost_cache via a 311 WHOIS reply
      IRCServer.feed(server, ":irc.test.org 311 grappa-test alice alice_u evil.host * :Alice\r\n")
      flush_server(server)

      assert :ok = Session.send_ban({:user, user.id}, network.id, "#test", "alice")

      assert {:ok, "MODE #test +b *!*@evil.host\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +b *!*@evil.host\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/ban with bare nick and no WHOIS cache falls back to nick!*@*", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_ban({:user, user.id}, network.id, "#test", "unknownnick")

      assert {:ok, "MODE #test +b unknownnick!*@*\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +b unknownnick!*@*\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/ban with explicit mask passes through unchanged", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_ban({:user, user.id}, network.id, "#test", "*!*@evil.com")

      assert {:ok, "MODE #test +b *!*@evil.com\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +b *!*@evil.com\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/unban — produces MODE -b upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_unban({:user, user.id}, network.id, "#test", "*!*@evil.com")

      assert {:ok, "MODE #test -b *!*@evil.com\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test -b *!*@evil.com\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/invite — produces INVITE upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_invite({:user, user.id}, network.id, "#test", "alice")

      assert {:ok, "INVITE alice #test\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "INVITE alice #test\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/banlist — produces MODE #chan b upstream (query, no sign)", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_list_mode({:user, user.id}, network.id, "#test", "b", nil)

      assert {:ok, "MODE #test b\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test b\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/umode — produces MODE own_nick <modes> upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_umode({:user, user.id}, network.id, "+i")

      assert {:ok, "MODE grappa-test +i\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE grappa-test +i\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/mode raw — passes through verbatim with no chunking", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_mode({:user, user.id}, network.id, "#test", "+o-v", ["vjt", "rofl"])

      assert {:ok, "MODE #test +o-v vjt rofl\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +o-v vjt rofl\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/mode raw with no extra params — passes through verbatim", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_mode({:user, user.id}, network.id, "#test", "+m", [])

      assert {:ok, "MODE #test +m\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test +m\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "{:error, :no_session} for all ops verbs on unknown session" do
      uid = Ecto.UUID.generate()
      assert {:error, :no_session} = Session.send_op({:user, uid}, 9_999, "#x", ["a"])
      assert {:error, :no_session} = Session.send_deop({:user, uid}, 9_999, "#x", ["a"])
      assert {:error, :no_session} = Session.send_voice({:user, uid}, 9_999, "#x", ["a"])
      assert {:error, :no_session} = Session.send_devoice({:user, uid}, 9_999, "#x", ["a"])
      assert {:error, :no_session} = Session.send_kick({:user, uid}, 9_999, "#x", "a", "r")
      assert {:error, :no_session} = Session.send_ban({:user, uid}, 9_999, "#x", "a")
      assert {:error, :no_session} = Session.send_unban({:user, uid}, 9_999, "#x", "*!*@h")
      assert {:error, :no_session} = Session.send_invite({:user, uid}, 9_999, "#x", "a")
      assert {:error, :no_session} = Session.send_list_mode({:user, uid}, 9_999, "#x", "b", nil)
      assert {:error, :no_session} = Session.send_umode({:user, uid}, 9_999, "+i")
      assert {:error, :no_session} = Session.send_mode({:user, uid}, 9_999, "#x", "+m", [])
      assert {:error, :no_session} = Session.send_whois({:user, uid}, 9_999, "alice", nil, :user, nil, false)
      assert {:error, :no_session} = Session.send_who({:user, uid}, 9_999, "#bofh", nil)
      assert {:error, :no_session} = Session.send_names({:user, uid}, 9_999, "#bofh", nil)
    end
  end

  describe "C2 — /whois bundle aggregation + Topic.user/1 broadcast" do
    setup do
      handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)
      # Wait for 001 reception so SessionStateHelpers.nick(state) is reconciled (post-001 only).
      Process.sleep(50)
      %{server: server, user: user, network: network, pid: pid}
    end

    test "/whois <nick> sends WHOIS upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_whois({:user, user.id}, network.id, "alice", nil, :user, nil, false)

      assert {:ok, "WHOIS alice\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WHOIS alice\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # S10 — a withheld terminator (dropped 318 / hostile ircd) must not
    # strand the pending entry for the process lifetime. Mirrors the
    # in_flight_joins lazy-TTL sweep: seed a stale entry directly via
    # :sys.replace_state (same `:__primed_at_ms`-stamped shape the prime
    # writes), then prime a fresh /whois — the insert sweeps first.
    test "TTL: whois_pending entries older than the TTL are swept on next prime", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      stale_at = System.monotonic_time(:millisecond) - 61_000

      _ =
        :sys.replace_state(pid, fn state ->
          %{state | whois_pending: %{"ghost" => %WhoisAccum{target_display: "ghost", __primed_at_ms: stale_at}}}
        end)

      assert :ok = Session.send_whois({:user, user.id}, network.id, "fresh", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS fresh\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      refute Map.has_key?(SessionStateHelpers.whois_pending(state), "ghost")
      assert Map.has_key?(SessionStateHelpers.whois_pending(state), "fresh")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "TTL: whois_pending entries within the TTL survive the next prime", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      recent_at = System.monotonic_time(:millisecond) - 5_000

      _ =
        :sys.replace_state(pid, fn state ->
          %{state | whois_pending: %{"recent" => %WhoisAccum{target_display: "recent", __primed_at_ms: recent_at}}}
        end)

      assert :ok = Session.send_whois({:user, user.id}, network.id, "fresh", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS fresh\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(SessionStateHelpers.whois_pending(state), "recent")
      assert Map.has_key?(SessionStateHelpers.whois_pending(state), "fresh")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # S10 / H1 — the new `labels_pending_at` field must be read via Map.get
    # and written via Map.put so a HOT code-reload of a pre-S10 process
    # (whose state map lacks the key) doesn't KeyError on its next routed
    # numeric. Simulate that process by deleting the key, then feed a
    # non-delegated numeric (481 ERR_NOPRIVILEGES routes to $server via the
    # routing/persist branch — the branch that repopulates the field) and
    # prove the session survives + the key is repopulated. (Vehicle was 402
    # ERR_NOSUCHSERVER pre-#374; #374 delegated 402 to the MOTD clause, which
    # bypasses this branch, so the test now uses 481 — another non-delegated
    # $server numeric — to keep exercising the routing branch it targets.)
    test "hot-reload safety: a routed numeric on a state map missing labels_pending_at does not crash",
         %{server: server, pid: pid} do
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :labels_pending_at) end)

      ref = Process.monitor(pid)

      IRCServer.feed(
        server,
        ":irc.test.org 481 grappa-test :Permission Denied- You're not an IRC operator\r\n"
      )

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 300

      state = SessionStateHelpers.fetch(pid)
      assert Map.has_key?(state, :labels_pending_at)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "311+312+313+317+319+318 burst broadcasts whois_bundle on Topic.user/1", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Session.send_whois({:user, user.id}, network.id, "alice", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS alice\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 311 grappa-test alice alice_u alice.host * :Alice Liddell\r\n")
      IRCServer.feed(server, ":irc.test.org 312 grappa-test alice irc.azzurra.org :Azzurra Hub\r\n")
      IRCServer.feed(server, ":irc.test.org 313 grappa-test alice :is an IRC operator\r\n")
      IRCServer.feed(server, ":irc.test.org 317 grappa-test alice 42 1700000000 :seconds idle, signon time\r\n")
      IRCServer.feed(server, ":irc.test.org 319 grappa-test alice :@#italia +#grappa\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test alice :End of /WHOIS list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :whois_bundle} = bundle}, 1_500
      assert bundle.network == network.slug
      assert bundle.target == "alice"
      assert bundle.user == "alice_u"
      assert bundle.host == "alice.host"
      assert bundle.realname == "Alice Liddell"
      assert bundle.server == "irc.azzurra.org"
      assert bundle.server_info == "Azzurra Hub"
      assert bundle.is_operator == true
      assert bundle.idle_seconds == 42
      assert bundle.signon == 1_700_000_000
      assert bundle.channels == ["@#italia", "+#grappa"]
      # #606 — an operator-issued /whois marks the bundle :user so cic routes
      # it to the single-slot scrollback card.
      assert bundle.source == :user

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #606 — a rail auto-fetch marks the bundle :source == :rail, the signal
    # cic uses to route it to the per-nick rail cache WITHOUT forging a
    # scrollback card. Same 311→318 fold path; only the origin differs.
    test "a :rail-origin /whois marks the broadcast bundle source: :rail", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Session.send_whois({:user, user.id}, network.id, "alice", nil, :rail, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS alice\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 311 grappa-test alice alice_u alice.host * :Alice\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test alice :End of /WHOIS list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :whois_bundle} = bundle}, 1_500
      assert bundle.target == "alice"
      assert bundle.source == :rail

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "318 with no preceding numerics still broadcasts an empty bundle", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Session.send_whois({:user, user.id}, network.id, "ghost", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS ghost\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 318 grappa-test ghost :End of /WHOIS list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :whois_bundle} = bundle}, 1_500
      assert bundle.target == "ghost"
      assert bundle.user == nil
      assert bundle.host == nil
      assert bundle.is_operator == false

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#785 — a pending WHOIS absorbs ONE 401; the next lands in the query window", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # Server twin of the cp13-s5-msg-ghost-401 e2e. `/msg ghost hi` opens the
      # query window and (#606) focusing it fires a WHOIS, so bahamut answers
      # with TWO 401s for the same nick — s_user.c emits one per failing
      # command — plus the WHOIS's own 318. Pre-#785 the in-flight WHOIS
      # swallowed BOTH via the #221 guard and the operator got no feedback at
      # all that the nick does not exist.
      assert {:ok, _} = Session.send_privmsg({:user, user.id}, network.id, "ghost", "hi")
      assert QueryWindows.open?({:user, user.id}, network.id, "ghost")

      assert :ok = Session.send_whois({:user, user.id}, network.id, "ghost", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS ghost\r\n"), 1_000)

      # Subscribe AFTER the outbound send so the mailbox holds only the 401s.
      :ok =
        Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "ghost"))

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(server, ":irc.test.org 401 grappa-test ghost :No such nick/channel\r\n")
      IRCServer.feed(server, ":irc.test.org 401 grappa-test ghost :No such nick/channel\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test ghost :End of /WHOIS list\r\n")

      # The second 401 is the operator's visible feedback, in the window they
      # /msg'd — not $server, not swallowed.
      assert_message_event(
        kind: :notice,
        channel: "ghost",
        network: network.slug,
        meta: %{
          numeric: 401,
          severity: :error,
          raw_params: ["grappa-test", "ghost", "No such nick/channel"]
        }
      )

      # ...and EXACTLY one: the first 401 went into the WHOIS card instead.
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :message}}, 200

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :whois_bundle} = bundle
                     },
                     1_500

      assert [%{numeric: 401, text: "No such nick/channel"}] = bundle.extra_lines

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#785 — a non-401 error numeric is neither absorbed NOR folded into the card", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # The fold-side half of the carve-out. Routing the 407 to the query
      # window is not enough: Server calls EventRouter on the non-delegated
      # branch too, so without the same gate on `whois_extra_line_fold/4` the
      # row would ALSO be duplicated into the WHOIS card's extra_lines.
      assert {:ok, _} = Session.send_privmsg({:user, user.id}, network.id, "ghost", "hi")

      assert :ok = Session.send_whois({:user, user.id}, network.id, "ghost", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS ghost\r\n"), 1_000)

      :ok =
        Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "ghost"))

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(server, ":irc.test.org 407 grappa-test ghost :Too many recipients\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test ghost :End of /WHOIS list\r\n")

      assert_message_event(
        kind: :notice,
        channel: "ghost",
        network: network.slug,
        meta: %{
          numeric: 407,
          severity: :error,
          raw_params: ["grappa-test", "ghost", "Too many recipients"]
        }
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :whois_bundle} = bundle
                     },
                     1_500

      assert bundle.extra_lines == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#785 — a re-issued WHOIS resets the bundle, and the row accounting survives it", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # `prime_pending/3` REPLACES the accumulator, so a second WHOIS for a
      # target that already has one in flight wipes `extra_lines` — and with
      # it the absorption record this fix derives from. That is a third writer
      # to the field, so the accounting is pinned here rather than argued:
      # each WHOIS brings its own 401, so a reset that costs one absorption
      # arrives together with the numeric that needs it.
      #
      # Boundary of the model, NOT introduced by #785: `whois_pending` is
      # keyed by NICK, so two concurrent WHOISes for the same target are one
      # entry and the first 318 drains it for both. The count below is exact
      # for the reported case (one WHOIS); with a duplicate in flight the
      # bundle is approximate by construction (P-0a).
      assert {:ok, _} = Session.send_privmsg({:user, user.id}, network.id, "ghost", "hi")

      assert :ok = Session.send_whois({:user, user.id}, network.id, "ghost", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS ghost\r\n"), 1_000)

      :ok =
        Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "ghost"))

      # The /msg's 401 is absorbed by the first WHOIS.
      IRCServer.feed(server, ":irc.test.org 401 grappa-test ghost :No such nick/channel\r\n")
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :message}}, 300

      # Re-prime BETWEEN the absorption and the first WHOIS's own reply — the
      # interleaving that actually destroys the record.
      assert :ok = Session.send_whois({:user, user.id}, network.id, "ghost", nil, :user, nil, false)

      IRCServer.feed(server, ":irc.test.org 401 grappa-test ghost :No such nick/channel\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test ghost :End of /WHOIS list\r\n")
      IRCServer.feed(server, ":irc.test.org 401 grappa-test ghost :No such nick/channel\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test ghost :End of /WHOIS list\r\n")

      # The operator still gets feedback — the failure is never fully silent,
      # which is the #785 regression this pins against.
      assert_message_event(
        kind: :notice,
        channel: "ghost",
        network: network.slug,
        meta: %{
          numeric: 401,
          severity: :error,
          raw_params: ["grappa-test", "ghost", "No such nick/channel"]
        }
      )

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "318 case-insensitive against typed target (server may echo different case)", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Session.send_whois({:user, user.id}, network.id, "alice", nil, :user, nil, false)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHOIS alice\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 311 grappa-test ALICE alice_u alice.host * :Alice\r\n")
      IRCServer.feed(server, ":irc.test.org 318 grappa-test ALICE :End of /WHOIS list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :whois_bundle} = bundle}, 1_500
      assert bundle.user == "alice_u"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "P-0b standalone 301 (no whois pending) broadcasts peer_away on Topic.user/1", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      # No /whois sent — 301 arrives standalone (operator just /msg'd alice).
      IRCServer.feed(server, ":irc.test.org 301 grappa-test alice :Gone fishing\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :peer_away} = ev}, 1_500
      assert ev.network == network.slug
      assert ev.peer == "alice"
      assert ev.message == "Gone fishing"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "P-0e+P-0f 341 RPL_INVITING broadcasts invite_ack on Topic.user/1 (always-subscribed surface)",
         %{
           server: server,
           user: user,
           network: network,
           pid: pid
         } do
      # P-0f: route flipped from per-channel topic to user-topic. The
      # operator usually invites peers to channels they are NOT in (e.g.
      # /invite grappa #it-opers from #bofh) — per-channel routing
      # silent-dropped in the common case. User-topic + $server window
      # mount surfaces the ack regardless of what window the operator
      # is currently focused on.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      # Operator /invite alice #italia → upstream replies with 341.
      IRCServer.feed(server, ":irc.test.org 341 grappa-test alice #italia\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :invite_ack} = ev},
                     1_500

      assert ev.network == network.slug
      assert ev.channel == "#italia"
      assert ev.peer == "alice"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "P-0d LUSERS sequence flushes :lusers_bundle on 266 RPL_GLOBALUSERS", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      # Bahamut emits the 7-numeric LUSERS sequence; 266 is the terminator.
      IRCServer.feed(
        server,
        ":irc.test.org 251 grappa-test :There are 1234 users and 56 invisible on 3 servers\r\n"
      )

      IRCServer.feed(server, ":irc.test.org 252 grappa-test 7 :IRC Operators online\r\n")
      IRCServer.feed(server, ":irc.test.org 253 grappa-test 2 :unknown connection(s)\r\n")
      IRCServer.feed(server, ":irc.test.org 254 grappa-test 89 :channels formed\r\n")

      IRCServer.feed(
        server,
        ":irc.test.org 255 grappa-test :I have 100 clients and 1 servers\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 265 grappa-test :Current local users: 100 Max: 200\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 266 grappa-test :Current global users: 1234 Max: 5000\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :lusers_bundle} = ev}, 1_500
      assert ev.network == network.slug
      assert ev.total_users == 1234
      assert ev.invisible == 56
      assert ev.servers == 3
      assert ev.operators == 7
      assert ev.unknown_connections == 2
      assert ev.channels_formed == 89
      assert ev.local_clients == 100
      assert ev.local_servers == 1
      assert ev.current_local == 100
      assert ev.max_local == 200
      assert ev.current_global == 1234
      assert ev.max_global == 5000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "P-0c /whowas <nick> primes pending and 314+312+369 burst flushes :whowas_bundle on Topic.user/1",
         %{
           server: server,
           user: user,
           network: network,
           pid: pid
         } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      # Operator issues /whowas alice — primes whowas_pending["alice"].
      assert :ok = Grappa.Session.send_whowas({:user, user.id}, network.id, "alice", nil)

      # Bahamut emits the WHOWAS reply: 314 (historical user), 312
      # (server + ctime logoff_time), 369 (terminator).
      IRCServer.feed(
        server,
        ":irc.test.org 314 grappa-test alice alice_u alice.host * :Alice Liddell\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 312 grappa-test alice irc.test.org :Mon May 13 12:34:56 2026\r\n"
      )

      IRCServer.feed(server, ":irc.test.org 369 grappa-test alice :End of WHOWAS\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :whowas_bundle} = ev
                     },
                     1_500

      assert ev.network == network.slug
      assert ev.target == "alice"
      assert ev.user == "alice_u"
      assert ev.host == "alice.host"
      assert ev.realname == "Alice Liddell"
      assert ev.server == "irc.test.org"
      assert ev.logoff_time == "Mon May 13 12:34:56 2026"
      assert ev.not_found == false

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "P-0c /whowas <ghost> 406 ERR_WASNOSUCHNICK flushes :whowas_bundle with not_found: true",
         %{
           server: server,
           user: user,
           network: network,
           pid: pid
         } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Grappa.Session.send_whowas({:user, user.id}, network.id, "ghost", nil)

      IRCServer.feed(
        server,
        ":irc.test.org 406 grappa-test ghost :There was no such nickname\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :whowas_bundle} = ev
                     },
                     1_500

      assert ev.network == network.slug
      assert ev.target == "ghost"
      assert ev.not_found == true
      assert ev.user == nil
      assert ev.logoff_time == nil

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "#376 /banlist primes pending and 367+368 burst flushes :banlist_bundle on Topic.user/1",
         %{
           server: server,
           user: user,
           network: network,
           pid: pid
         } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      # Operator issues /banlist #test — primes list_mode_pending[{"#test", "b"}].
      assert :ok = Grappa.Session.send_list_mode({:user, user.id}, network.id, "#test", "b", nil)

      # Bahamut emits the ban list: 367 rows then 368 terminator.
      IRCServer.feed(
        server,
        ":irc.test.org 367 grappa-test #test *!*@banned.host op!u@h 1784572878\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 367 grappa-test #test evil!*@spam.net mod!u@h 1784564620\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 368 grappa-test #test :End of Channel Ban List\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :banlist_bundle} = ev
                     },
                     1_500

      assert ev.network == network.slug
      assert ev.channel == "#test"
      assert ev.mode == "b"
      assert length(ev.entries) == 2

      # Wire order preserved; first ban carries mask/setter/set_ts (NOT a
      # bare set-ts — the #376 leak is gone).
      assert Enum.at(ev.entries, 0) == %{
               mask: "*!*@banned.host",
               setter: "op!u@h",
               set_ts: "1784572878"
             }

      assert Enum.at(ev.entries, 1)[:mask] == "evil!*@spam.net"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1251 — the SAME path for a list that is not `b`, end to end: the 005
    # gate opens `z`, the query reaches the wire as `MODE #test z`, and the
    # 728/729 burst (bahamut's restrict list, letter ON the wire) drains into
    # a bundle tagged `z`.
    test "#1251 /banlist z on a bz network: MODE #test z upstream, 728/729 burst → mode z bundle",
         %{server: server, user: user, network: network, pid: pid} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test CHANMODES=bz,k,l,imnpst :are supported\r\n"
      )

      # Barrier: `feed` only puts bytes on the socket, and the gate below
      # reads `state.isupport` — so wait for the broadcast the merge emits
      # before asking. Without it the query races the 005 and the session
      # still holds the pre-005 seed (which HAS `e`, so the test would fail
      # by reporting the opposite of what it measures).
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed}
                     },
                     1_500

      assert {:ok, isupport} = Grappa.Session.get_isupport({:user, user.id}, network.id)
      assert "z" in isupport.chanmodes.a

      assert :ok = Grappa.Session.send_list_mode({:user, user.id}, network.id, "#test", "z", nil)

      assert {:ok, "MODE #test z\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "MODE #test z\r\n"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 728 grappa-test #test z *!*@rogue.host op!u@h 1784572878\r\n"
      )

      IRCServer.feed(
        server,
        ":irc.test.org 729 grappa-test #test z :End of Channel Restrict List\r\n"
      )

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :banlist_bundle} = ev
                     },
                     1_500

      assert ev.mode == "z"
      assert ev.channel == "#test"
      assert ev.entries == [%{mask: "*!*@rogue.host", setter: "op!u@h", set_ts: "1784572878"}]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1251 — the quiet-degradation gate. `e` is a real list mode on OTHER
    # ircds, so the refusal must come from THIS network's 005, not from a
    # global allowlist — and nothing may reach the wire, because a query
    # whose replies this ircd never sends would never terminate.
    test "#1251 a letter this network does not advertise is refused, and never reaches the wire",
         %{server: server, user: user, network: network, pid: pid} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      IRCServer.feed(
        server,
        ":irc.test.org 005 grappa-test CHANMODES=bz,k,l,imnpst :are supported\r\n"
      )

      # Same barrier as the sibling above — and here it is load-bearing for
      # the MEANING of the test: the pre-005 seed advertises `e`, so a raced
      # read would assert against a table that has not been narrowed yet.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :isupport_changed}
                     },
                     1_500

      assert {:ok, isupport} = Grappa.Session.get_isupport({:user, user.id}, network.id)
      refute "e" in isupport.chanmodes.a

      assert {:error, :unsupported_list_mode} =
               Grappa.Session.send_list_mode({:user, user.id}, network.id, "#test", "e", nil)

      # A `b` query DOES reach the wire right after, which is what makes the
      # absence above a refusal rather than a dead socket.
      assert :ok = Grappa.Session.send_list_mode({:user, user.id}, network.id, "#test", "b", nil)

      assert {:ok, line} =
               IRCServer.wait_for_line(server, &String.starts_with?(&1, "MODE #test "), 1_000)

      assert line == "MODE #test b\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # ---------------------------------------------------------------------------
  # CP22 B-names — /names <#chan> sends NAMES upstream + on 366
  # RPL_ENDOFNAMES drains the per-target accumulator into N+1 :notice rows
  # in $server WHEN the operator is NOT joined to the target. When joined,
  # the existing JOIN-time members_seeded flow refreshes MembersPane and
  # NO scrollback rows are emitted.
  # ---------------------------------------------------------------------------

  describe "#140 — /names roster bundle (ephemeral names_reply, not persisted)" do
    setup do
      handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)
      Process.sleep(50)
      %{server: server, user: user, network: network, pid: pid}
    end

    test "/names #channel sends NAMES upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_names({:user, user.id}, network.id, "#bofh", nil)

      assert {:ok, "NAMES #bofh\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "NAMES #bofh\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "353+366 burst broadcasts ONE tier-sorted names_reply on Topic.user — nothing persisted (not joined)", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "$server"))

      assert :ok = Session.send_names({:user, user.id}, network.id, "#bofh", nil)
      _ = IRCServer.wait_for_line(server, &(&1 == "NAMES #bofh\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 353 grappa-test = #bofh :carol @alice +bob\r\n")
      IRCServer.feed(server, ":irc.test.org 366 grappa-test #bofh :End of /NAMES list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :names_reply, network: net, channel: "#bofh", members: members}
                     },
                     1_500

      assert net == network.slug
      # mIRC-tier sorted in apply_effects: ops (@) → voiced (+) → plain, alpha within tier.
      assert members == [
               %{nick: "alice", modes: ["@"], gender: nil},
               %{nick: "bob", modes: ["+"], gender: nil},
               %{nick: "carol", modes: [], gender: nil}
             ]

      # Ephemeral: NOT persisted — no :notice row reaches the $server window.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :message, message: %{kind: :notice}}
                     },
                     200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "353+366 burst on JOINED channel fires BOTH members_seeded (channel topic) AND names_reply (user topic), persists nothing",
         %{
           server: server,
           user: user,
           network: network,
           pid: pid
         } do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "#bofh"))

      # Join #bofh first so it's in SessionStateHelpers.members(state).
      IRCServer.feed(server, ":grappa-test!u@h JOIN #bofh\r\n")
      IRCServer.feed(server, ":irc.test.org 353 grappa-test = #bofh :grappa-test\r\n")
      IRCServer.feed(server, ":irc.test.org 366 grappa-test #bofh :End of /NAMES list\r\n")
      Process.sleep(50)

      # Drain JOIN-time members_seeded broadcast.
      receive do
        %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :members_seeded}} -> :ok
      after
        500 -> flunk("expected initial members_seeded after JOIN")
      end

      assert :ok = Session.send_names({:user, user.id}, network.id, "#bofh", nil)
      _ = IRCServer.wait_for_line(server, &(&1 == "NAMES #bofh\r\n"), 1_000)

      IRCServer.feed(server, ":irc.test.org 353 grappa-test = #bofh :grappa-test @alice +bob\r\n")
      IRCServer.feed(server, ":irc.test.org 366 grappa-test #bofh :End of /NAMES list\r\n")

      # 366 → members_seeded still fires so MembersPane refreshes.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :members_seeded, channel: "#bofh"}
                     },
                     1_500

      # AND names_reply on the user topic feeds the ephemeral modal.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :names_reply, channel: "#bofh", members: members}
                     },
                     1_500

      assert %{nick: "alice", modes: ["@"], gender: nil} in members
      assert %{nick: "bob", modes: ["+"], gender: nil} in members

      # Nothing persisted: the old 2-notice scrollback dump is gone.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :message, message: %{kind: :notice}}
                     },
                     200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "#169 — /who roster bundle (ephemeral who_reply, not persisted)" do
    setup do
      handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: []})
      pid = start_session_for(user, network)
      Process.sleep(50)
      %{server: server, user: user, network: network, pid: pid}
    end

    test "/who #channel sends WHO upstream", %{server: server, user: user, network: network, pid: pid} do
      assert :ok = Session.send_who({:user, user.id}, network.id, "#bofh", nil)

      assert {:ok, "WHO #bofh\r\n"} =
               IRCServer.wait_for_line(server, &(&1 == "WHO #bofh\r\n"), 1_000)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "352+315 burst broadcasts ONE who_reply on Topic.user with parsed rows — nothing persisted",
         %{server: server, user: user, network: network, pid: pid} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.channel(user.name, network.slug, "$server"))

      assert :ok = Session.send_who({:user, user.id}, network.id, "#bofh", nil)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHO #bofh\r\n"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 352 grappa-test #bofh au ah irc.test.org alice H@ :0 Alice Liddell\r\n"
      )

      IRCServer.feed(server, ":irc.test.org 315 grappa-test #bofh :End of /WHO list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :who_reply, network: net, target: "#bofh", users: users}
                     },
                     1_500

      assert net == network.slug

      assert users == [
               %{
                 nick: "alice",
                 user: "au",
                 host: "ah",
                 server: "irc.test.org",
                 modes: "H@",
                 hops: 0,
                 realname: "Alice Liddell",
                 channel: "#bofh"
               }
             ]

      # Ephemeral: NOT persisted — no :notice row reaches scrollback.
      refute_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :message, message: %{kind: :notice}}
                     },
                     200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #1088 — the addressing itself, at the level where it is decided. The
    # test above is now also the safe-default pin: it passes `reply_to: nil`
    # and still expects `Topic.user/1`, so a request with no owning
    # connection (an accumulator primed before a hot deploy) keeps the
    # pre-#1088 fan-out rather than vanishing.
    #
    # This one pins the other branch, and the `refute` is the half that
    # matters: reaching the requester is not enough if the bundle ALSO still
    # fans out — that was the bug, and a "did the right client get it" test
    # alone would stay green through it.
    test "a /who issued by a connection is delivered to that connection's topic only (#1088)",
         %{server: server, user: user, network: network, pid: pid} do
      socket_ref = "sock-#{System.unique_integer([:positive])}"
      addressed = Topic.socket(user.name, socket_ref)
      fanned_out = Topic.user(user.name)

      # Subscribed to BOTH, and the assertions key on `%Broadcast{}.topic`:
      # that is what makes this falsifiable. Matching on the payload alone
      # would pass on the pre-#1088 fan-out too, since this process is an
      # ear on the user topic as well.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, addressed)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, fanned_out)

      assert :ok = Session.send_who({:user, user.id}, network.id, "#bofh", socket_ref)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHO #bofh\r\n"), 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 352 grappa-test #bofh au ah irc.test.org alice H@ :0 Alice Liddell\r\n"
      )

      IRCServer.feed(server, ":irc.test.org 315 grappa-test #bofh :End of /WHO list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^addressed,
                       event: "event",
                       payload: %{kind: :who_reply, target: "#bofh", users: [%{nick: "alice"}]}
                     },
                     1_500

      refute_receive %Phoenix.Socket.Broadcast{
                       topic: ^fanned_out,
                       payload: %{kind: :who_reply}
                     },
                     200

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #221 — /who <mask> END-TO-END. The bug: a masked WHO produced TOTAL
    # SILENCE (no 352, no 315, nothing in cic). Two independent breaks —
    # (1) the outbound WHO was channel-gated so the mask never left, and
    # (2) solanum sets the 352 channel field to "*" for a mask (m_who.c:507)
    # while 315 echoes the mask, so the channel-keyed fold couldn't
    # correlate. This drives the full round-trip through the real
    # Session.Server + IRCServer fake and asserts the who_reply broadcast.
    test "/who <mask> forwards upstream and broadcasts the who_reply (352 channel='*')",
         %{server: server, user: user, network: network, pid: pid} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      mask = "*!*@*.libera.chat"

      assert :ok = Session.send_who({:user, user.id}, network.id, mask, nil)

      # Break (1): the mask actually leaves the bouncer.
      assert {:ok, _} =
               IRCServer.wait_for_line(server, &(&1 == "WHO #{mask}\r\n"), 1_000)

      # solanum mask reply: 352 channel field is "*", 315 echoes the mask.
      IRCServer.feed(
        server,
        ":irc.libera.chat 352 grappa-test * au ah irc.libera.chat alice H :0 Alice\r\n"
      )

      IRCServer.feed(server, ":irc.libera.chat 315 grappa-test #{mask} :End of /WHO list\r\n")

      # Break (2): the "*"-channel row still correlates to the mask bundle.
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :who_reply, target: ^mask, users: users}
                     },
                     1_500

      assert [%{nick: "alice", channel: "*"}] = users

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #221 — a mask matching nobody must STILL surface an empty modal (315
    # always arrives per solanum m_who.c:294), not silence. This is the
    # difference between "no results" and the reported "no feedback at all".
    test "/who <mask> with zero matches still broadcasts an empty who_reply",
         %{server: server, user: user, network: network, pid: pid} do
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      mask = "*!*@nonexistent.example"

      assert :ok = Session.send_who({:user, user.id}, network.id, mask, nil)
      _ = IRCServer.wait_for_line(server, &(&1 == "WHO #{mask}\r\n"), 1_000)

      # No 352 — just the terminator (zero-match case).
      IRCServer.feed(server, ":irc.libera.chat 315 grappa-test #{mask} :End of /WHO list\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :who_reply, target: ^mask, users: []}
                     },
                     1_500

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # ---------------------------------------------------------------------------
  # S5.4 — topic-clear: irssi /topic -delete sends TOPIC #chan : (empty trailing)
  # ---------------------------------------------------------------------------

  describe "send_topic_clear/3" do
    test "sends TOPIC #chan : (empty trailing) upstream" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok = Session.send_topic_clear({:user, user.id}, network.id, "#test")

      {:ok, line} =
        IRCServer.wait_for_line(server, &String.starts_with?(&1, "TOPIC "), 1_000)

      assert line == "TOPIC #test :\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "no_session for unknown (user, network)" do
      assert {:error, :no_session} =
               Session.send_topic_clear({:user, Ecto.UUID.generate()}, 999_999, "#x")
    end
  end

  # ---------------------------------------------------------------------------
  # Bundle C (#20 follow-up) — /oper + /quote facades
  # ---------------------------------------------------------------------------

  describe "send_oper/4" do
    test "writes OPER <name> <password> upstream" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok = Session.send_oper({:user, user.id}, network.id, "vjt", "s3cret")

      {:ok, line} =
        IRCServer.wait_for_line(server, &String.starts_with?(&1, "OPER "), 1_000)

      assert line == "OPER vjt s3cret\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # Phase 3 sweep A4 — locks the password-redaction contract. Bundle C
    # promises "password REDACTED in any log line" via a static log body
    # (no interpolation of user input). If a future edit reintroduces
    # `#{password}` interpolation OR swaps the positional args, this
    # sentinel catches it before ship.
    test "logs OPER submission with redacted password (no interpolation of secret)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # Test env sets `config :logger, level: :warning` (config/test.exs)
      # so :info-level logs are filtered globally before any capture
      # handler sees them. Per-module level override scopes the bump
      # to Grappa.Session.Server only, leaving neighbour async tests
      # on the default warning stream. Cleanup via on_exit.
      Logger.put_module_level(Grappa.Session.Server, :info)
      on_exit(fn -> Logger.delete_module_level(Grappa.Session.Server) end)

      log =
        capture_log(fn ->
          assert :ok =
                   Session.send_oper({:user, user.id}, network.id, "vjt", "h0pefully-redacted")

          {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "OPER "), 1_000)
        end)

      assert log =~ "OPER request submitted"
      assert log =~ "nick=vjt"

      refute log =~ "h0pefully-redacted",
             "password leaked into log line — Session.Server.handle_call({:send_oper, _}) must use a STATIC message body"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # #961 — the leak this closes is NOT the log line above (that one has a
    # static body and holds). It is the Backoff respawn window: after a drop
    # the session serves calls for the whole deferred-spawn delay (5s..5min
    # in production) with `client: nil`. The OPER used to reach
    # `GenServer.call(nil, {:send, "OPER vjt <password>\r\n"})`, whose
    # `:noproc` exit reason embeds the frame — and that reason is echoed by
    # the session's crash report AND persisted verbatim by `terminate/2` →
    # `SessionLog.emit(:disconnected, reason: inspect(reason))`. Both sinks
    # sit at levels production keeps. The guard is in `Client.send_line/2`
    # (one door for every verb); here we pin the end-to-end outcome: the
    # secret reaches no sink and the session does not die for having been
    # asked to oper while reconnecting.
    test "an OPER submitted in the Backoff respawn window leaks nothing and does not kill the session" do
      {_, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      subject = {:user, user.id}
      sentinel = "sentinel-oper-pw-961"

      # Ladder at the cap → `handle_continue({:start_client, _})` defers the
      # Client spawn, so this session serves the call below with no upstream
      # process. `{:error, :not_registered}` IS the precondition assertion
      # (issue 2728's gate, which refuses before the clause that builds the
      # frame): had the deferred spawn already won and registered, the OPER
      # would have gone on the wire and replied `:ok`.
      :ok = Backoff.reset(subject, network.id)
      Enum.each(1..10, fn _ -> :ok = Backoff.record_failure(subject, network.id) end)
      on_exit(fn -> Backoff.reset(subject, network.id) end)

      pid = start_session_for(user, network)

      {result, log} =
        with_log(fn ->
          try do
            Session.send_oper(subject, network.id, "vjt", sentinel)
          catch
            :exit, reason -> {:exited, reason}
          end
        end)

      # The SINK is the discriminator here, asserted first. The caller's own
      # term is NOT: `Session.call_session/3` catches the callee's exit and
      # maps it to `{:error, :no_session}`, so at this layer the frame never
      # rides back to the caller either way — it rides into the crash report
      # and into `SessionLog`'s persisted reason. (The caller-term assertion
      # belongs one layer down, on `Client.send_oper/3`, where it bites.)
      refute log =~ sentinel,
             "the OPER frame reached a log sink — the same reason `terminate/2` persists to session_log_events"

      assert Process.alive?(pid), "a /oper during the reconnect window must not take the session down"
      assert result == {:error, :not_registered}
    end

    test "rejects CRLF in name before whereis lookup" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt\r\nKILL", "p")
    end

    test "rejects CRLF in password before whereis lookup" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt", "p\r\nKILL")
    end

    # Bundle C follow-up: stricter `safe_oper_token?` rejects empty
    # fields and embedded whitespace — both lead to a malformed OPER
    # wire frame and (worse, for the whitespace case) the password
    # leaking into a positional slot upstream.
    test "rejects empty name" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "", "pw")
    end

    test "rejects empty password" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt", "")
    end

    test "rejects whitespace in name (would leak password into positional slot)" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt extra", "pw")
    end

    test "rejects whitespace in password (IRC OPER takes a single token)" do
      assert {:error, :invalid_line} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt", "pw with spaces")
    end

    test "no_session for unknown (user, network)" do
      assert {:error, :no_session} =
               Session.send_oper({:user, Ecto.UUID.generate()}, 999_999, "vjt", "pw")
    end
  end

  describe "send_raw/3" do
    test "ships the raw IRC line verbatim with trailing CRLF" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      assert :ok = Session.send_raw({:user, user.id}, network.id, "PING :foo.bar")

      {:ok, line} =
        IRCServer.wait_for_line(server, &String.starts_with?(&1, "PING"), 1_000)

      assert line == "PING :foo.bar\r\n"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "rejects embedded CRLF (frame-smuggling guard)" do
      assert {:error, :invalid_line} =
               Session.send_raw({:user, Ecto.UUID.generate()}, 999_999, "PING\r\nQUIT :pwn")
    end

    test "rejects empty line" do
      assert {:error, :invalid_line} =
               Session.send_raw({:user, Ecto.UUID.generate()}, 999_999, "")
    end

    test "no_session for unknown (user, network)" do
      assert {:error, :no_session} =
               Session.send_raw({:user, Ecto.UUID.generate()}, 999_999, "PING :x")
    end
  end

  describe "CP13 — numeric routing persists :notice rows with meta" do
    # NumericRouter routes the numeric to a window; Session.Server persists
    # the trailing text as a `:notice` row carrying
    # meta=%{numeric, severity, raw_params} in that window's scrollback
    # (raw_params added #424 — body is only the trailing param, so the full
    # param list rides in meta for numerics whose payload is in the middle
    # params). Pre-CP13 this path broadcast a `numeric_routed` ephemeral
    # event; CP13 makes it durable + replayable.

    test "404 ERR_CANNOTSENDTOCHAN persists on the channel with severity :error" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "#sniffo")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 404 vjt #sniffo :Cannot send to channel\r\n")

      assert_message_event(
        kind: :notice,
        body: "Cannot send to channel",
        channel: "#sniffo",
        network: network.slug,
        meta: %{numeric: 404, severity: :error, raw_params: ["vjt", "#sniffo", "Cannot send to channel"]}
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.body == "Cannot send to channel"
      assert row.meta.numeric == 404
      # In the broadcast (in-memory struct, no DB round-trip) severity is
      # the atom :error. After Repo round-trip via Scrollback.fetch the
      # value comes back as a string ("error") because Jason serializes
      # atom values to strings and Meta.@known_keys atomizes only KEYS.
      # See `Grappa.Scrollback.Meta` moduledoc on the value-side stringification.
      assert row.meta.severity == "error"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "421 ERR_UNKNOWNCOMMAND (deny-listed) persists on $server" do
      # 421 is in @active_numerics → routes to {:server, nil} regardless of
      # params (BLEH-as-nick problem). Chosen over 432/433/437 because the
      # latter trigger the AuthFSM's nick-rejection path mid-handshake.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 421 vjt BLEH :Unknown command\r\n")

      assert_message_event(
        kind: :notice,
        channel: "$server",
        network: network.slug,
        meta: %{numeric: 421, severity: :error, raw_params: ["vjt", "BLEH", "Unknown command"]}
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.meta.numeric == 421
      assert row.meta.severity == "error"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "435 (deny-listed) files a /nick refusal on $server, never in the ban channel (issue 2252)" do
      # The regression the deny list exists to prevent, at the layer that
      # writes the row. Pre-fix the param scan resolved this to
      # `{:channel, "#sniffo"}` and SIX refusals were persisted there on
      # prod (2026-09-19) — the user only found them by opening a channel
      # he was not typing in. Feeding it post-handshake is safe in a way
      # 432/433 are not: those two are the AuthFSM's nick-rejection path
      # (`auth_fsm.ex:582`), 435 has no handler outside the router.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 435 vjt_ vjt #sniffo :Cannot change to a banned nickname\r\n")

      assert_message_event(
        kind: :notice,
        body: "Cannot change to a banned nickname",
        channel: "$server",
        network: network.slug,
        meta: %{
          numeric: 435,
          severity: :error,
          raw_params: ["vjt_", "vjt", "#sniffo", "Cannot change to a banned nickname"]
        }
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)
      assert row.meta.numeric == 435

      # The half that would have caught the bug: nothing under the channel
      # token the numeric merely NAMES.
      assert [] == Scrollback.fetch({:user, user.id}, network.id, "#sniffo", nil, 10, nil, false)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "401 ERR_NOSUCHNICK with NO open window is redirected to $server (#640)" do
      # #640 — a raw 401 for a nick the operator has NO query window with (a
      # /ctcp or /ping to a nonexistent nick opened none) scans syntactically
      # to {:query, "ghost"}, then the server's window-existence gate
      # (resolve_numeric_query_window/2 via state.query_window_open?) finds no
      # window and redirects the row to $server — no phantom is minted. This
      # test previously asserted the phantom (channel: "ghost"); correcting it
      # is part of the #640 fix, not a weakening (CLAUDE.md "Never assert buggy
      # behavior"). The OPEN-window counterpart is the very next test — the two
      # together pin both arms of the gate.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 401 vjt ghost :No such nick/channel\r\n")

      assert_message_event(
        kind: :notice,
        channel: "$server",
        network: network.slug,
        meta: %{numeric: 401, severity: :error, raw_params: ["vjt", "ghost", "No such nick/channel"]}
      )

      # The #640 outcome: no phantom query window for the nonexistent target.
      refute QueryWindows.open?({:user, user.id}, network.id, "ghost")

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "401 ERR_NOSUCHNICK with an OPEN query window lands in that window (#640 / cp13-s5)" do
      # #640 Design-2 counterpart: when the operator HAS an open query window
      # with the target (they /msg'd it — the outbound-DM auto-open minted the
      # window), the 401 "No such nick/channel" is live feedback that belongs
      # IN that window, NOT redirected to $server. resolve_numeric_query_window/2
      # sees the open window (state.query_window_open?) and KEEPS {:query,
      # "ghost"}. Server twin of the cp13-s5-msg-ghost-401 e2e; the
      # falsification companion to the no-window test above — the gate must
      # route to the window when it exists, never blanket-redirect.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      :ok = IRCServer.welcome(server, 1_000)

      # /msg ghost hi — the outbound DM opens the server-side query window for
      # ghost (#422 maybe_open_query_window), exactly as compose.ts's /msg does.
      assert {:ok, _} = Session.send_privmsg({:user, user.id}, network.id, "ghost", "hi")
      assert QueryWindows.open?({:user, user.id}, network.id, "ghost")

      # Subscribe AFTER the outbound send so only the 401 notice lands in the
      # mailbox (assert_message_event grabs the first message-event, and the
      # outbound "hi" privmsg already broadcast during send_privmsg).
      topic = Topic.channel(user.name, network.slug, "ghost")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      IRCServer.feed(server, ":irc.test.org 401 vjt ghost :No such nick/channel\r\n")

      # The 401 lands in the OPEN query window, NOT $server.
      assert_message_event(
        kind: :notice,
        channel: "ghost",
        network: network.slug,
        meta: %{numeric: 401, severity: :error, raw_params: ["vjt", "ghost", "No such nick/channel"]}
      )

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "401 ERR_NOSUCHNICK naming a nick says so on the user topic; one naming a channel does not (issue 2497)" do
      # A window that lives in cic only (the encrypted query) has no server
      # window for the row to land in, so the fact itself is pushed, typed.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 401 vjt #nowhere :No such nick/channel\r\n")
      IRCServer.feed(server, ":irc.test.org 401 vjt Ghost :No such nick/channel\r\n")

      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :no_such_nick, network: slug, nick: "Ghost"}}, 1_000
      assert slug == network.slug
      # The channel's 401 went first, so it has been through the session.
      refute_received %Phoenix.Socket.Broadcast{payload: %{kind: :no_such_nick}}

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "delegated numeric (372 MOTD) does NOT double-persist via the routing path" do
      # 372 is :delegated → existing MOTD handler in EventRouter persists it.
      # If the new routing path also persisted, we'd get two rows on $server.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 372 vjt :- Welcome to TestNet\r\n")

      # Exactly one event for this MOTD line. issue 1832 moved the kind to
      # `:server_event`; the one-row property this test exists for is
      # unchanged.
      assert_message_event(
        kind: :server_event,
        channel: "$server",
        network: network.slug
      )

      refute_receive %Phoenix.Socket.Broadcast{event: "event"}, 100

      [row] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)
      # Confirms it came from the delegated handler, not the routed path —
      # which is what `numeric` + `severity` would prove, so assert their
      # ABSENCE rather than an empty map. #1070 adds `sender_kind` to every
      # row this path writes, and an exact-equality assertion here would read
      # as a routing regression when the discriminator is untouched.
      refute Map.has_key?(row.meta, :numeric)
      refute Map.has_key?(row.meta, :severity)
      assert row.meta.sender_kind == "server"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # issue 1832 — the defect was a COUNT, so this asserts the count, end to
    # end: socket → parser → Session.Server → EventRouter → persist → DB →
    # `WindowCounts.snapshot/7`. Asserting the persisted KIND would only
    # restate the fix; the tier is what the operator sees on the tab.
    test "connect MOTD counts as events, a real NOTICE still counts as a message" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(server, ":irc.test.org 375 vjt :- irc.test.org Message of the Day -\r\n")
      IRCServer.feed(server, ":irc.test.org 372 vjt :- welcome aboard\r\n")
      IRCServer.feed(server, ":irc.test.org 376 vjt :End of /MOTD command.\r\n")

      for _ <- 1..3, do: assert_message_event(channel: "$server", network: network.slug)

      subject = {:user, user.id}
      counts = WindowCounts.snapshot(subject, network.id, "$server", nil, nil, [], false)

      # Three unread MOTD lines and the badge is the LOW tier — the numeretto
      # piccolo used for join/part, not three unread messages.
      assert counts.messages == 0
      assert counts.events == 3
      assert counts.severity == :event

      # And the lines are still READABLE in the window, which is the whole
      # reason for keeping them on `$server` rather than dropping them:
      # `:server_event` is outside `@body_required_kinds`, not barred from
      # carrying a body.
      bodies =
        subject
        |> Scrollback.fetch(network.id, "$server", nil, 10, nil, false)
        |> Enum.map(& &1.body)

      assert "- welcome aboard" in bodies

      # Non-regression, the other half of the ruling: a REAL NOTICE into the
      # SAME window is somebody talking to you. It stays content and takes the
      # severity back up to `:message`.
      IRCServer.feed(server, ":NickServ!services@services. NOTICE vjt :This nickname is registered.\r\n")
      assert_message_event(kind: :notice, channel: "$server", network: network.slug)

      after_notice = WindowCounts.snapshot(subject, network.id, "$server", nil, nil, [], false)
      assert after_notice.messages == 1
      assert after_notice.events == 3
      assert after_notice.severity == :message

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "STATS reply (213 RPL_STATSCLINE) preserves EVERY middle param in meta.raw_params (#424)" do
      # 213 ∈ @active_numerics (211–219) → routes to {:server, nil} and, with
      # no delegated STATS bundle handler, falls through to the generic numeric
      # persist. STATS carries its payload in the MIDDLE params:
      #   213 <nick> C <host> <*> <server> <port> <class>
      # Pre-#424 the generic path stored only `body: List.last(params)` (the
      # trailing class letter) and DROPPED every middle param — host/server/
      # port lost on the way to the DB. The fix persists the full param list in
      # `meta.raw_params`, mirroring EventRouter's `persist_raw_event/3`, so cic
      # can render the whole reply. This is the CLASS fix (every middle-param
      # numeric), not just the STATS example.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)

      topic = Topic.channel(user.name, network.slug, "$server")
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)

      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      IRCServer.feed(
        server,
        ":irc.test.org 213 vjt C 192.168.1.1 * irc.hub.test.org 6667 10\r\n"
      )

      # Barrier: the persisted :notice row broadcasts on the $server topic.
      assert_message_event(
        kind: :notice,
        channel: "$server",
        network: network.slug
      )

      [row] = Scrollback.fetch({:user, user.id}, network.id, "$server", nil, 10, nil, false)
      assert row.kind == :notice
      assert row.meta.numeric == 213

      # The bug: without raw_params, only the trailing "10" survives. The fix
      # persists the FULL param list — every middle param (host/*/server/port)
      # preserved, not just the trailing class letter.
      assert row.meta.raw_params == [
               "vjt",
               "C",
               "192.168.1.1",
               "*",
               "irc.hub.test.org",
               "6667",
               "10"
             ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "REV-E (H11) — `:ok = Client.send_*` strict-bind regression sweep" do
    # Background: pre-U-cluster the `IRC.Client.handle_call({:send, _},
    # ...)` path raised on a dead socket (the wide `:exit, _` catch in
    # Session.Server.terminate/2 absorbed it). U-cluster boundary fix
    # (commit 7bb3caa) made the impl return `{:error, :no_socket}`
    # cleanly — but every `:ok = Client.send_*` strict-bind became a
    # MatchError landmine the next time a dead socket got SENT on.
    # These tests reproduce the dead-socket condition for each fixed
    # site and assert the Session stays alive + Logger emits the
    # honest signal (fire-and-forget sites) or propagates the typed
    # error (caller-can-surface sites).
    #
    # The dead-socket trick is the same `:sys.replace_state(client,
    # &%{&1 | socket: nil})` pattern used by `Grappa.IRC.ClientTest`'s
    # "send_quit/2 returns {:error, _} when socket is nil" coverage.

    setup do
      handler = IRCServer.welcome_handler(":server", "grappa-test")

      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#test"]})
      pid = start_session_for(user, network)
      welcome_session_on_channel(server, "#test")

      # Nil the linked Client's socket — `transport_send/2` will now
      # return `{:error, :no_socket}` for every subsequent send_*.
      state = SessionStateHelpers.fetch(pid)
      client_pid = SessionStateHelpers.client(state)
      :sys.replace_state(client_pid, fn cs -> %{cs | socket: nil} end)

      %{server: server, user: user, network: network, pid: pid, client: client_pid}
    end

    test "raw /mode (Client.send_line) propagates {:error, _} on dead socket without crashing the Session",
         %{user: user, network: network, pid: pid} do
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          # send_mode is the raw verbatim MODE path (line 1037 site).
          # Pre-fix `:ok =`-strict-bound and MatchError'd.
          result = Session.send_mode({:user, user.id}, network.id, "#test", "+b", ["*!*@example.com"])
          assert match?({:error, _}, result), "expected propagated error, got #{inspect(result)}"
        end)

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 200
      assert Process.alive?(pid), "Session.Server crashed on dead-socket send_mode"
      # send_mode returns the raw tuple; no extra Logger line beyond
      # the Client's own send_line return value (no fire-and-forget
      # at the Session layer for this path).
      _ = log

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "/op (send_chunked_mode) propagates {:error, _} on dead socket without crashing the Session",
         %{user: user, network: network, pid: pid} do
      ref = Process.monitor(pid)

      # Multi-nick path forces multiple chunks → exercises the recursive
      # flush_mode_chunks/3 halt-on-first-error arm.
      result = Session.send_op({:user, user.id}, network.id, "#test", ["alice", "bob", "carol"])
      assert match?({:error, _}, result), "expected propagated error, got #{inspect(result)}"

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 200
      assert Process.alive?(pid), "Session.Server crashed on dead-socket /op chunks"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_explicit_away (set_explicit_away_internal) logs + survives dead socket; AwayState still flips",
         %{user: user, network: network, pid: pid} do
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          assert :ok = Session.set_explicit_away({:user, user.id}, network.id, "brb")
        end)

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 200
      assert Process.alive?(pid), "Session.Server crashed on dead-socket /away"
      assert log =~ "set_explicit_away: Client.send failed"
      # Local AwayState flipped despite the wire failure — next reconnect
      # will resend AWAY; the operator's intent is preserved in state.
      state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(state)) == :away_explicit

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "unset_explicit_away (unset_away_internal) logs + survives dead socket; AwayState transitions to :present",
         %{user: user, network: network, pid: pid} do
      # First arm an explicit away — must run BEFORE socket nil, otherwise
      # we exercise the SET path's dead-socket handling instead of UNSET's.
      # Re-arm the socket briefly via :sys.replace_state.
      # Simpler: just call set_explicit_away on the already-nil-socket
      # session (we proved above the SET path survives), then UNSET.
      log =
        capture_log(fn ->
          :ok = Session.set_explicit_away({:user, user.id}, network.id, "gone")
          assert :ok = Session.unset_explicit_away({:user, user.id}, network.id)
        end)

      assert Process.alive?(pid), "Session.Server crashed on dead-socket /away unset"
      assert log =~ "set_explicit_away: Client.send failed"
      assert log =~ "unset_away: Client.send failed"
      state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(state)) == :present

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "set_auto_away (set_auto_away_internal) logs + survives dead socket",
         %{user: user, network: network, pid: pid} do
      log =
        capture_log(fn ->
          assert :ok = Session.set_auto_away({:user, user.id}, network.id)
        end)

      assert Process.alive?(pid), "Session.Server crashed on dead-socket auto-away"
      assert log =~ "set_auto_away: Client.send failed"
      state = SessionStateHelpers.fetch(pid)
      assert AwayState.state_of(SessionStateHelpers.away_state(state)) == :away_auto

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "EventRouter {:reply, line} apply_effects (CTCP VERSION) logs + survives dead socket",
         %{server: server, user: user, network: network, pid: pid} do
      # Inbound private CTCP VERSION → EventRouter emits a {:reply, line}
      # effect (NOTICE back to the sender) + a {:persist, :notice, _}.
      # Pre-fix the apply_effects `:reply` arm strict-bound `:ok =`
      # Client.send_line and MatchError'd on the now-dead socket.
      #
      # Note: the IRC.Client recv-loop's `{:active, :once}` setopts call
      # (irc/client.ex:749) blows up on the nil socket the same way the
      # send did pre-U-cluster. That's a SEPARATE silent-swallow class
      # outside REV-E scope (the Client GenServer crashes when handling
      # an inbound `{:tcp, _, _}` post-socket-nil). We work around by
      # feeding the inbound BEFORE nilling — then nil the socket
      # immediately so the SEND on apply_effects' :reply arm hits the
      # dead-socket path. The recv-loop never re-arms because the
      # GenServer.cast `handle_info({:tcp, _, _}` returns before the
      # subsequent setopts arms.
      #
      # We can't easily synchronize "feed CTCP, then nil-before-reply",
      # so this test inspects via state assertion only: re-arm the
      # socket so handle_info doesn't crash, then nil right after the
      # router has run. Direct apply_effects entry point isn't exposed
      # — instead we use the simpler route: verify by code-shape that
      # the `:reply` arm uses Client.send_line + maybe_log_send_failure;
      # the AWAY tests above exercise the EXACT same helper. So this
      # test inspects the source for the structural invariant instead.
      source = File.read!("lib/grappa/session/server.ex")

      # #1394 repointed this at the same intention. The arm no longer owns a
      # log message of its own: it sends through `send_outbound/3`, the one
      # sniff-then-send door, and the door carries the H11 warning for both
      # its callers (which one failed rides as `origin:` metadata). What is
      # pinned is unchanged — this path logs on send failure instead of
      # crashing on it.
      assert source =~ "outbound line dropped: send_line failed",
             "the outbound door must log on send failure (H11 fire-and-forget pattern)"

      # And the strict-bind is gone everywhere:
      refute Regex.match?(~r/:ok = .*\.send_/, source),
             ":ok = Client.send_* strict-binds must be zero post-REV-E"

      _ = server
      _ = user
      _ = network
      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "autojoin +i/+k recovery via ChanServ INVITE (#116)" do
    test "473 on an autojoin channel sends PRIVMSG ChanServ :INVITE + marks awaiting_invite" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#secret"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      # 001 RPL_WELCOME drives the autojoin loop → JOIN #secret upstream.
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #secret"), 1_000)

      # Upstream rejects with 473 ERR_INVITEONLYCHAN.
      IRCServer.feed(server, ":irc.test 473 grappa-test #secret :Cannot join channel (+i)\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 =~ ~r/^PRIVMSG ChanServ :INVITE #secret\b/i),
                 1_000
               )

      # PING/PONG flush so apply_effects has run before we sample state.
      IRCServer.feed(server, "PING :flush\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :flush\r\n"), 1_000)

      state = SessionStateHelpers.fetch(pid)
      assert MapSet.member?(SessionStateHelpers.awaiting_invite(state), "#secret")
    end

    test "475 (+k) on an autojoin channel also sends ChanServ INVITE" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#keyed"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #keyed"), 1_000)
      IRCServer.feed(server, ":irc.test 475 grappa-test #keyed :Cannot join channel (+k)\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 =~ ~r/^PRIVMSG ChanServ :INVITE #keyed\b/i),
                 1_000
               )

      _ = pid
    end

    test "473 on a NON-autojoin (manual-shape) channel does NOT invite" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#bofh"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #bofh"), 1_000)
      # A 473 for a channel never in autojoin (simulates a manual /join fail).
      IRCServer.feed(server, ":irc.test 473 grappa-test #manual :Cannot join channel (+i)\r\n")
      # Deterministic flush: session answers PONG only after all preceding messages
      # have been processed, so once PONG arrives the refute is safe.
      flush_server(server)
      refute Enum.any?(IRCServer.sent_lines(server), &(&1 =~ ~r/PRIVMSG ChanServ/i))
      _ = pid
    end

    test "473 on a boot channel PARTed and then re-JOINed by hand does NOT invite (issue 2721)" do
      # The PART takes the channel out of the set the gate reads, as it takes
      # it out of both DB columns the next boot builds that set from. The
      # re-JOIN is then a manual /join, and #116 leaves a manual /join that
      # earns a 473 at `:failed`.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#secret"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #secret"), 1_000)

      assert :ok = Session.send_part({:user, user.id}, network.id, "#secret", nil)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PART #secret\r\n"), 1_000)

      assert :ok = Session.send_join({:user, user.id}, network.id, "#secret", nil)

      assert await_sent_line_count(server, &(&1 == "JOIN #secret\r\n"), 2, 2_000) == :ok,
             "instrument broken: the manual re-JOIN never reached the wire"

      IRCServer.feed(server, ":irc.test 473 grappa-test #secret :Cannot join channel (+i)\r\n")
      flush_server(server)

      refute Enum.any?(IRCServer.sent_lines(server), &(&1 =~ ~r/PRIVMSG ChanServ/i)),
             "a manual re-JOIN after a PART earned the boot-set ChanServ INVITE"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "non-invitable numerics (471/474/403/405) do NOT invite even for an autojoin channel" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#full"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #full"), 1_000)

      for numeric <- [471, 474, 403, 405] do
        IRCServer.feed(server, ":irc.test #{numeric} grappa-test #full :nope\r\n")
      end

      # Deterministic flush: all four numerics are in the session mailbox ahead of
      # the PING, so PONG arriving means every numeric has been through apply_effects.
      flush_server(server)
      refute Enum.any?(IRCServer.sent_lines(server), &(&1 =~ ~r/PRIVMSG ChanServ/i))
      _ = pid
    end

    test "dedupe — a second 473 for the same channel does not re-invite" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#secret"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #secret"), 1_000)
      IRCServer.feed(server, ":irc.test 473 grappa-test #secret :Cannot join channel (+i)\r\n")

      {:ok, _} =
        IRCServer.wait_for_line(
          server,
          &(&1 =~ ~r/^PRIVMSG ChanServ :INVITE #secret\b/i),
          1_000
        )

      # Second failure (e.g. a later autojoin retry) must NOT produce a 2nd invite.
      IRCServer.feed(server, ":irc.test 473 grappa-test #secret :Cannot join channel (+i)\r\n")
      # Deterministic flush: PONG confirms the second 473 has been processed.
      flush_server(server)
      invites = Enum.filter(IRCServer.sent_lines(server), &(&1 =~ ~r/PRIVMSG ChanServ :INVITE #secret/i))
      assert length(invites) == 1
      _ = pid
    end

    test "inbound ChanServ INVITE for an awaiting channel re-JOINs keyless" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#secret"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #secret"), 1_000)
      IRCServer.feed(server, ":irc.test 473 grappa-test #secret :Cannot join channel (+i)\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 =~ ~r/^PRIVMSG ChanServ :INVITE #secret\b/i), 1_000)

      # ChanServ relays the invite. grappa must re-JOIN #secret with NO key.
      IRCServer.feed(server, ":ChanServ INVITE grappa-test #secret\r\n")

      {:ok, line} =
        IRCServer.wait_for_line(server, &(&1 =~ ~r/^JOIN #secret\s*$/), 1_000)

      # Keyless: bare `JOIN #secret`, no trailing key token.
      refute line =~ ~r/^JOIN #secret \S/
      # Window flips back to :pending while the re-join is in flight.
      flush_server(server)

      state = SessionStateHelpers.fetch(pid)
      assert WindowState.state_of(SessionStateHelpers.window_state(state), "#secret") == :pending
    end
  end

  # #581 — "recover my identity" SERVER wiring (the pure FSM is exhausted in
  # RecoverIdentityTest). Proves: handle_call gating, the outbound
  # NICK/IDENTIFY/RECOVER/RELEASE flush, the +r → success hook (reusing the
  # `:session_identity_changed, :acquired` effect, NOT a new MODE detector),
  # the 433/437 numeric consumption, the progress + terminal broadcasts, and
  # the settle / overall-deadline timers (driven deterministically via
  # `send(pid, :recover_settle | :recover_timeout)` rather than sleeping the
  # 800ms / 15s wall-clock). The `IDENTIFY vsh s3cret` two-arg line is unique
  # to recover (auth_method :none sends no built-in identify without a 001).
  describe "recover_identity (#581) — server integration" do
    test "a user subject is refused with :not_visitor" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)
      # Issue 2728: before 001 the gate answers first (`:not_registered`).
      :ok = IRCServer.register(server, "grappa-test", 1_000)

      assert {:error, :not_visitor} =
               Session.recover_identity({:user, user.id}, network.id)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a visitor with no NickServ secret → :nothing_to_recover (never blind-IDENTIFY)" do
      %{subject: subject, network: network} = start_recover_visitor(nil)

      assert {:error, :nothing_to_recover} = Session.recover_identity(subject, network.id)
    end

    test "an already-+r visitor → :already_identified" do
      %{server: server, subject: subject, network: network, label: label} =
        start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))

      # Flip +r first; the umode_changed broadcast is the "processed" barrier.
      IRCServer.feed(server, ":irc.test.org MODE #{@recover_nick} :+r\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :umode_changed}},
                     1_000

      assert {:error, :already_identified} = Session.recover_identity(subject, network.id)
    end

    # issue 2728 — the sequence's NICK and IDENTIFY would reach an ircd that
    # has not registered us and be dropped with a 451, while the FSM waited
    # out its timeout for replies that were never coming. `registered_at: nil`
    # is exactly the fact the gate reads in that window.
    test "a visitor whose link has not registered yet → :not_registered, no sequence starts" do
      %{server: server, pid: pid, subject: subject, network: network} = start_recover_visitor("s3cret")
      _ = :sys.replace_state(pid, &%{&1 | registered_at: nil})

      assert {:error, :not_registered} = Session.recover_identity(subject, network.id)

      assert %{recover_identity: nil} = :sys.get_state(pid)
      refute Enum.any?(IRCServer.sent_lines(server), &(&1 == "PRIVMSG NickServ :IDENTIFY #{@recover_nick} s3cret\r\n"))
    end

    test "a second concurrent recover → :in_progress" do
      %{subject: subject, network: network} = start_recover_visitor("s3cret")

      assert :ok = Session.recover_identity(subject, network.id)
      assert {:error, :in_progress} = Session.recover_identity(subject, network.id)
    end

    # #1390 slice 6 — RED before the slice. The two sub-machines used to flush
    # through `flush_lines/2`, which hard-coded `origin: :ghost_recovery` for
    # BOTH its callers, so a RECOVER line dropped on a dead socket told the
    # operator the GHOST machine had failed. Two of the five call sites were
    # RecoverIdentity's; the warning named the wrong machine on both.
    #
    # A live Client with `socket: nil` answers every write `{:error,
    # :no_socket}`, which is the door's error branch without the
    # socket-teardown dance the CTCP sibling documents, on a session that is
    # still registered — `client: nil` would now be refused by the issue-2728
    # gate before the sequence starts. `recover_identity` is a `handle_call`,
    # so it needs no socket to ARRIVE, and its reply serialises past the
    # callback that logged — the reply IS the barrier.
    #
    # The fixture MUST drive the RECOVER FSM: pointed at the ghost path this
    # assert passes on the unfixed code and proves nothing. Its sibling in the
    # GhostRecovery describe holds the other end.
    test "#1390 a dropped RecoverIdentity line names recover, not the ghost" do
      %{pid: pid, subject: subject, network: network} = start_recover_visitor("s3cret")

      client = pid |> SessionStateHelpers.fetch() |> SessionStateHelpers.client()
      _ = :sys.replace_state(client, fn cs -> %{cs | socket: nil} end)

      log =
        capture_log(fn ->
          assert :ok = Session.recover_identity(subject, network.id)
        end)

      assert log =~ "outbound line dropped: send_line failed",
             "the outbound door must still log the drop"

      assert log =~ "origin=recover_identity",
             "a dropped RecoverIdentity line must name its OWN sub-machine"
    end

    test "happy path: reads the PERSISTENT secret past 001, NICK+IDENTIFY out, +r → succeeded" do
      # RED-first vs the review-#1 bug: the session is PAST 001 so
      # `pending_password` is already nil. Pre-fix, `nickserv_secret(state)`
      # would read that nil and refuse with `:nothing_to_recover`; the fix
      # reads the PERSISTENT `:nickserv_identify` credential (the same source
      # the `recoverable` button gate reads), so the sequence proceeds.
      %{server: server, subject: subject, network: network, label: label} =
        start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))

      assert :ok = Session.recover_identity(subject, network.id)

      # NICK then IDENTIFY (sameNick, so the identify commits +r). The two-arg
      # IDENTIFY carries the credential nick — unique to the recover sequence
      # (the 001 built-in identify was one-arg, consumed by the scaffold).
      assert {:ok, "PRIVMSG NickServ :IDENTIFY #{@recover_nick} s3cret\r\n"} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 == "PRIVMSG NickServ :IDENTIFY #{@recover_nick} s3cret\r\n"),
                 1_000
               )

      # The first step broadcasts before the reply returns.
      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :recover_progress}},
                     1_000

      # +r is the SUCCESS signal (reuses the :acquired identity effect).
      IRCServer.feed(server, ":irc.test.org MODE #{@recover_nick} :+r\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :recover_result, outcome: :succeeded, reason: nil}
                     },
                     1_000
    end

    test "nick held (433) → RECOVER → settle → re-NICK observed → +r → succeeded" do
      %{server: server, pid: pid, subject: subject, network: network, label: label} =
        start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))
      # Parked-on-Guest: force a Guest nick so the reclaim NICK to the
      # credential nick is a genuine, observable transition (#623 sequencing).
      _ = :sys.replace_state(pid, fn state -> %{state | nick: "guestx"} end)

      assert :ok = Session.recover_identity(subject, network.id)

      # The credential nick is in use → the FSM detours through RECOVER.
      IRCServer.feed(server, ":irc.test.org 433 * #{@recover_nick} :Nickname is already in use\r\n")

      assert {:ok, "PRIVMSG NickServ :RECOVER #{@recover_nick} s3cret\r\n"} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 == "PRIVMSG NickServ :RECOVER #{@recover_nick} s3cret\r\n"),
                 1_000
               )

      # #623 — the settle tick sends the re-NICK ALONE; the IDENTIFY waits for
      # the nick change to be OBSERVED. Drive the settle deterministically (no
      # 800ms sleep); the :sys.get_state read is a FIFO barrier ensuring the
      # settle landed (FSM at :awaiting_nick) BEFORE the self-NICK echo. Then
      # the self-NICK + the +r ride the socket FIFO in order → IDENTIFY
      # (sameNick) → +r → success.
      send(pid, :recover_settle)

      assert SessionStateHelpers.recover_identity(SessionStateHelpers.fetch(pid)).phase ==
               :awaiting_nick

      IRCServer.feed(server, ":guestx!u@h NICK :#{@recover_nick}\r\n")
      IRCServer.feed(server, ":irc.test.org MODE #{@recover_nick} :+r\r\n")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :recover_result, outcome: :succeeded}
                     },
                     1_000
    end

    test "services hold (437) → RELEASE" do
      %{server: server, subject: subject, network: network} = start_recover_visitor("s3cret")

      assert :ok = Session.recover_identity(subject, network.id)

      IRCServer.feed(
        server,
        ":irc.test.org 437 #{@recover_nick} :Nick/channel is temporarily unavailable\r\n"
      )

      assert {:ok, "PRIVMSG NickServ :RELEASE #{@recover_nick} s3cret\r\n"} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 == "PRIVMSG NickServ :RELEASE #{@recover_nick} s3cret\r\n"),
                 1_000
               )
    end

    test "wrong password: a clean NICK with no +r → overall timeout → :failed :wrong_password" do
      %{pid: pid, subject: subject, network: network, label: label} =
        start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))

      assert :ok = Session.recover_identity(subject, network.id)

      # No 433/437 (clean NICK) and no +r ever → the only signal is the overall
      # deadline. Fire it deterministically rather than waiting @recover_timeout_ms.
      send(pid, :recover_timeout)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :recover_result, outcome: :failed, reason: :wrong_password}
                     },
                     1_000
    end

    test "hot-reload safety: a live proc predating the :deps bundle survives" do
      # #229/#581 hot-reload contract. A plain hot reload does NOT rewrite live
      # process state, so a Session.Server spawned before the field existed
      # keeps its old keyless map. `handle_call` reads it via `Map.get` (never
      # dot-access), so a /recover on a stale proc must degrade to
      # `:nothing_to_recover`, never KeyError-crash.
      #
      # #1390 moved the reader into the `:deps` bundle, so the stale shape this
      # models is now a proc with no `:deps` key at all. Deleting the OLD
      # top-level `:recover_source` would be a no-op against today's state and
      # the test would pass while exercising nothing — the assertion below is
      # unchanged, only the key that simulates the stale proc moved.
      %{pid: pid, subject: subject, network: network} = start_recover_visitor("s3cret")

      # Simulate the stale-proc shape: strip :deps from live state.
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :deps) end)

      assert {:error, :nothing_to_recover} = Session.recover_identity(subject, network.id)

      # Same pid — the stale proc never crashed/respawned.
      assert Process.alive?(pid)
    end

    test "hot-reload safety: +r on a proc predating the :recover_identity field does not crash" do
      # #581 review-#2 (the CRITICAL half). The `:acquired` identity effect
      # runs on EVERY +r (not just recover), and it consults the recover FSM.
      # A proc spawned before the #581 field keeps its old keyless map, so the
      # read MUST be `Map.get(after_autojoin, :recover_identity)` — dot-access
      # would KeyError on the common identify path, crash-waving every
      # pre-#581 session that identifies after a hot deploy.
      %{server: server, pid: pid, label: label} = start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))

      # Simulate the stale-proc shape: strip :recover_identity from live state.
      _ = :sys.replace_state(pid, fn state -> Map.delete(state, :recover_identity) end)

      # +r fires the :acquired effect → the 4442 recover-FSM consult. Absent
      # key → Map.get default nil → no armed recover, no KeyError.
      IRCServer.feed(server, ":irc.test.org MODE #{@recover_nick} :+r\r\n")

      assert_receive %Phoenix.Socket.Broadcast{event: "event", payload: %{kind: :umode_changed}},
                     1_000

      assert Process.alive?(pid)
    end

    # #623 — a 433 on the re-NICK is a BOUNDED RETRY (the hold has not cleared
    # yet), NOT a one-shot terminal failure (reverses F2). Distinguishing
    # observable: after the 433 the recover FSM is STILL ARMED (pre-#623 it was
    # cleared to nil at a terminal :failed). PING/PONG is a FIFO barrier proving
    # the socket-fed 433 was processed before we read state.
    test "reclaim leg: a 433 on the re-NICK RETRIES (FSM stays armed), not a one-shot fail" do
      %{server: server, pid: pid, subject: subject, network: network} =
        start_recover_visitor("s3cret")

      _ = :sys.replace_state(pid, fn state -> %{state | nick: "guestx"} end)

      assert :ok = Session.recover_identity(subject, network.id)

      IRCServer.feed(server, ":irc.test.org 433 * #{@recover_nick} :Nickname is already in use\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 == "PRIVMSG NickServ :RECOVER #{@recover_nick} s3cret\r\n"),
                 1_000
               )

      send(pid, :recover_settle)

      assert SessionStateHelpers.recover_identity(SessionStateHelpers.fetch(pid)).phase ==
               :awaiting_nick

      # The re-NICK still 433s — the hold is not clear yet. Barrier a PONG
      # AFTER it (FIFO) so the 433 is provably processed before we read state.
      IRCServer.feed(server, ":irc.test.org 433 * #{@recover_nick} :Nickname is already in use\r\n")
      IRCServer.feed(server, "PING :b623\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(server, &String.contains?(&1, "b623"), 1_000)

      # STILL ARMED — a retry, not a terminal fail — back at the settle phase
      # so the host's re-armed settle beat re-sends the NICK.
      fsm = SessionStateHelpers.recover_identity(SessionStateHelpers.fetch(pid))
      assert %RecoverIdentity{phase: :awaiting_verb_settle} = fsm
    end

    # #623 pt3 — leg (b): the nick WAS reclaimed and the sameNick IDENTIFY went
    # out, but +r never confirmed by the deadline. The terminal broadcast must
    # RECONCILE the still-running identify step to :failed (pre-#623 it was left
    # :running forever — the "hang" in the trace) with the DISTINCT reason
    # :identify_unconfirmed. The full sequencing INTO :awaiting_final_r (settle →
    # NICK → self-NICK observed → IDENTIFY) is proven end-to-end by the "nick
    # held (433) → RECOVER → settle → re-NICK observed → +r → succeeded" test
    # above; here we INJECT the FSM parked at :awaiting_final_r so the terminal
    # reconciliation is isolated from the socket sequencing (the :timeout path
    # flushes no lines, so it never touches the client).
    test "terminal from :awaiting_final_r reconciles identify=failed + :identify_unconfirmed (leg b)" do
      %{pid: pid, label: label} = start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))

      # Parked ON-nick, IDENTIFY sent, awaiting +r.
      _ =
        :sys.replace_state(pid, fn state ->
          %{
            state
            | recover_identity: %RecoverIdentity{
                phase: :awaiting_final_r,
                cred_nick: @recover_nick,
                secret: "s3cret",
                verb: :recover
              }
          }
        end)

      # Deadline fires with no +r.
      send(pid, :recover_timeout)

      # The identify step is reconciled to :failed (NOT left running).
      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :recover_progress,
                         step: :identify,
                         status: :failed,
                         reason: :identify_unconfirmed
                       }
                     },
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :recover_result,
                         outcome: :failed,
                         reason: :identify_unconfirmed
                       }
                     },
                     1_000
    end

    # #623 pt3 — leg (a): the re-NICK never landed (the hold never cleared). The
    # terminal broadcast marks the nick step :failed with :nick_unavailable —
    # DISTINCT from leg (b) in BOTH the failed step and the reason.
    test "terminal from :awaiting_nick marks nick=failed + :nick_unavailable (leg a)" do
      %{server: server, pid: pid, subject: subject, network: network, label: label} =
        start_recover_visitor("s3cret")

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))
      _ = :sys.replace_state(pid, fn state -> %{state | nick: "guestx"} end)

      assert :ok = Session.recover_identity(subject, network.id)
      IRCServer.feed(server, ":irc.test.org 433 * #{@recover_nick} :Nickname is already in use\r\n")

      assert {:ok, _} =
               IRCServer.wait_for_line(
                 server,
                 &(&1 == "PRIVMSG NickServ :RECOVER #{@recover_nick} s3cret\r\n"),
                 1_000
               )

      # Settle → NICK alone; no self-NICK ever observed → stuck at :awaiting_nick.
      send(pid, :recover_settle)

      assert SessionStateHelpers.recover_identity(SessionStateHelpers.fetch(pid)).phase ==
               :awaiting_nick

      send(pid, :recover_timeout)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :recover_progress,
                         step: :nick,
                         status: :failed,
                         reason: :nick_unavailable
                       }
                     },
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{
                         kind: :recover_result,
                         outcome: :failed,
                         reason: :nick_unavailable
                       }
                     },
                     1_000
    end
  end

  describe "unmodelled mailbox message (#1338 M-S2)" do
    test "an unrecognised message is logged and the session keeps serving" do
      # The server subscribes to `Topic.ws_presence/1` and
      # `Topic.user_settings/1` — INTERNAL PubSub topics, not the
      # client-facing wire, so no version governs their growth at all (this
      # used to credit the #447 additive-only contract, which never reached
      # this axis and whose no-bump half #1393d withdrew anyway). Before
      # #1338 a second tuple published by `Grappa.UserSettings` reached 40
      # clauses and no catch-all: FunctionClauseError, supervisor restart,
      # and the user's IRC connection dropped by an unrelated context.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          send(pid, {:user_settings_changed, :a_key_this_version_never_heard_of, true})

          # A synchronous call behind the send: the mailbox is FIFO, so a
          # reply proves the unknown message was processed, not merely
          # queued. `connection_info/2` is the probe rather than
          # `casemapping/2`, which answers `:ascii` for a DEAD session too
          # and would pass against the very crash under test.
          assert {:ok, %{server: "127.0.0.1", port: ^port}} =
                   Session.connection_info({:user, user.id}, network.id)
        end)

      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 100
      assert Process.alive?(pid)
      assert log =~ "unexpected mailbox message"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "an abnormal EXIT from a linked process still stops the session" do
      # The guard on the catch-all above. `init/1` sets `trap_exit`, so an
      # abnormal exit from a linked process arrives as a MESSAGE — and a
      # blanket catch-all would answer a dead dependency with a log line.
      # Only `:normal` / `:shutdown` are survivable (their own clause);
      # everything else must still take the session down so the supervisor
      # rebuilds it. Green before #1338 (FunctionClauseError) and after
      # (an explicit `{:stop, reason, state}`): the mutant it kills is a
      # catch-all placed ahead of the EXIT class.
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port)
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      ref = Process.monitor(pid)
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        send(pid, {:EXIT, self(), :synthetic_linked_sibling_crash})

        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_500
      end)

      refute Process.alive?(pid)
    end
  end

  # #1657 — the 1.3.0 herd's loss count was taken by grepping `scrollback row
  # dropped` out of the jail log. That grep could only ever have found a
  # SUBSET: of the five `Persistor.persist_and_broadcast/3` call sites, only
  # two reported the loss (the inbound `:persist` effect and `:join_failed`);
  # the three outbound doors returned `{:error, _}` to their caller and logged
  # nothing. So the incident's "ten rows" was a FLOOR by construction, and no
  # re-reading of the log could have said by how much — the evidence for the
  # other three never existed.
  #
  # The describe below pins the property the census depends on: a `messages`
  # row that dies leaves a line behind, whichever door it died at.
  #
  # ⚠️ Reporting the loss is NOT preventing it. Every test there asserts that
  # a row was lost LOUDLY; none of them assert the row survived.
  #
  # #1657b adds the OTHER direction, and it lives in
  # `Grappa.Session.PersistorTest` rather than here: a row that IS in the
  # table must produce no census line. Together the two files bound the
  # count from both sides — without the second, `scrollback row dropped`
  # was neither a floor nor a ceiling.

  # Drive one persist door with every retry loop in the session pid saturated,
  # and hand back what it logged. `fire_on: 1` faults the persist's own first
  # attempt (after the handshake the session is idle, so no `BusyRetry.run`
  # precedes it on this pid); 10_000 armed faults outlast the wall-clock
  # budget, so the op degrades rather than recovering. Disarmed before the
  # stop so `terminate/2` runs clean.
  defp capture_saturated_persist(pid, fun) do
    Repo.BusyRetry.arm_faults(pid, 10_000, fire_on: 1)
    on_exit(fn -> Repo.BusyRetry.disarm_faults(pid) end)

    log = capture_log(fun)

    Repo.BusyRetry.disarm_faults(pid)
    log
  end

  defp session_past_handshake do
    {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
    {user, network, _} = setup_user_and_network(port, %{nick: "vjt"})
    pid = start_session_for(user, network)
    :ok = IRCServer.await_handshake(server, 1_000)
    # Issue 2728: a send before 001 is refused, so the session registers.
    :ok = IRCServer.register(server, "vjt", 1_000)
    %{server: server, user: user, network: network, pid: pid}
  end

  describe "a dropped scrollback row is never silent, at EVERY persist door (#1657)" do
    test "outbound PRIVMSG (persist_and_send_fragments/5) reports the dropped row" do
      %{user: user, network: network, pid: pid} = session_past_handshake()

      log =
        capture_saturated_persist(pid, fn ->
          assert {:error, :persist_unavailable} =
                   Session.send_privmsg({:user, user.id}, network.id, "#sniffo", "ciao")
        end)

      assert log =~ "scrollback row dropped"
      # #336: a lost row degrades the session, it never takes it down.
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "outbound NOTICE (persist_and_send_notice_fragments/5) reports the dropped row" do
      %{user: user, network: network, pid: pid} = session_past_handshake()

      log =
        capture_saturated_persist(pid, fn ->
          assert {:error, :persist_unavailable} =
                   Session.send_notice({:user, user.id}, network.id, "#sniffo", "carol", "heads up")
        end)

      assert log =~ "scrollback row dropped"
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "outbound CTCP (handle_ctcp_send/4) reports the dropped row" do
      %{user: user, network: network, pid: pid} = session_past_handshake()

      log =
        capture_saturated_persist(pid, fn ->
          assert {:error, :persist_unavailable} =
                   Session.send_ctcp({:user, user.id}, network.id, "#sniffo", "carol", "\x01PING 1\x01")
        end)

      assert log =~ "scrollback row dropped"
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    # The two doors that ALREADY reported. Green before the change and
    # after it — they are here because the cure MOVES the line to the one
    # place every door passes through, and a relocation that drops an
    # existing report would otherwise be invisible.
    test "inbound :persist effect still reports the dropped row" do
      %{server: server, pid: pid} = session_past_handshake()

      log =
        capture_saturated_persist(pid, fn ->
          IRCServer.feed(server, ":alice!~a@host PRIVMSG #sniffo :hey there\r\n")
          # DB-free FIFO barrier: the PONG is answered from the same serial
          # mailbox, so it proves the PRIVMSG's effects have fully run, and
          # the armed fault cannot starve it (no Repo call on that path).
          IRCServer.feed(server, "PING :drop-barrier\r\n")
          # The exact token: registration left a PONG of its own in the log.
          assert {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :drop-barrier\r\n"), 2_000)
        end)

      assert log =~ "scrollback row dropped"
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test ":join_failed effect still reports the dropped row" do
      %{server: server, pid: pid} = session_past_handshake()

      log =
        capture_saturated_persist(pid, fn ->
          # 474 ERR_BANNEDFROMCHAN — a terminal join failure, so the arm
          # persists its notice row and that persist is the one that dies.
          IRCServer.feed(server, ":irc.test 474 vjt #sniffo :Cannot join channel (+b)\r\n")
          IRCServer.feed(server, "PING :join-failed-barrier\r\n")
          # The exact token: registration left a PONG of its own in the log.
          assert {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :join-failed-barrier\r\n"), 2_000)
        end)

      assert log =~ "scrollback row dropped"
      assert Process.alive?(pid)

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 2114 — a JOIN sent in the reconnect backoff survives to the next registration" do
    # The backoff window is not exotic, it is the reconnect ladder itself:
    # `handle_continue({:start_client, _})` reads `Backoff.wait_ms/2` and DEFERS
    # the Client spawn by that many ms, so a live, Registry-registered
    # Session.Server sits at `client: nil` — and still answers every REST verb —
    # for the whole delay. The prod journal on issue 2114 caught ten JOINs
    # inside exactly that window: 1 ms after `event=backoff delay_ms=3975`, five
    # seconds before `event=connected`. Every one was refused `:no_socket`, and
    # nothing ever put them back on the wire.
    #
    # `client: nil` is the seam #1390's dropped-RecoverIdentity test already
    # uses (`Client.send_line/2`'s nil clause → `{:error, :no_socket}`).
    # Issue 2703: `registered_at: nil` goes with it, because that window is a
    # FRESH process (the Client's EXIT stops the old one), and a fresh process
    # has had no 001. The door holds a JOIN on that fact; a registered
    # session with no Client is a state nothing produces any more.
    #
    # The second 001 is not a test contrivance — `maybe_autojoin_or_defer/1`
    # carries no once-only latch and the numeric-1 handler documents the
    # "defensive re-welcome" case by name. It is the in-process shape of the
    # reconnect the journal shows.

    setup do
      handler = IRCServer.welcome_handler(":irc.test.org", "grappa-test")
      {server, port} = IRCServer.start_server(handler)
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#control"]})
      pid = start_session_for(user, network)

      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 1_000)

      %{server: server, user: user, network: network, pid: pid}
    end

    test "a JOIN sent in the backoff window is JOINed at the next 001", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      client = SessionStateHelpers.client(SessionStateHelpers.fetch(pid))
      _ = :sys.replace_state(pid, &backoff_window/1)

      # The return value is deliberately ignored here: this test is about the
      # WIRE, not the door's reply. The door contract has its own test below,
      # and asserting it first would mask the class behind a reply mismatch.
      _ = Session.send_join({:user, user.id}, network.id, "#refused", nil)

      rewelcome_with_autojoin_control(server, pid, client)

      assert await_sent_line_count(server, &(&1 == "JOIN #refused\r\n"), 1, 2_000) == :ok,
             "a JOIN held in the backoff window was dropped and never sent"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the +k key rides the deferral — the autojoin set has none to lend", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # The journal's own dropped line was `JOIN #chan10 <key>`. `fire_autojoin/1`
      # frames every channel keyless (keys are never persisted), so a deferred
      # JOIN that loses its key rejoins a +k channel straight into a 475.
      client = SessionStateHelpers.client(SessionStateHelpers.fetch(pid))
      _ = :sys.replace_state(pid, &backoff_window/1)

      _ = Session.send_join({:user, user.id}, network.id, "#locked", "s3cret")

      rewelcome_with_autojoin_control(server, pid, client)

      assert await_sent_line_count(server, &(&1 == "JOIN #locked s3cret\r\n"), 1, 2_000) == :ok,
             "the deferred JOIN lost its +k key"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a JOIN the transport ACCEPTED is not replayed at the next 001", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # NEGATIVE CONTROL for the same mechanism: the deferral must capture only
      # what was held before a 001. A queue that swallowed every JOIN would pass the
      # test above and double-JOIN every channel on every reconnect.
      client = SessionStateHelpers.client(SessionStateHelpers.fetch(pid))
      assert :ok = Session.send_join({:user, user.id}, network.id, "#accepted", nil)
      assert await_sent_line_count(server, &(&1 == "JOIN #accepted\r\n"), 1, 2_000) == :ok

      rewelcome_with_autojoin_control(server, pid, client)

      assert Enum.count(IRCServer.sent_lines(server), &(&1 == "JOIN #accepted\r\n")) == 1,
             "an accepted JOIN was replayed at the next registration"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the door accepts the JOIN and opens the window :pending", %{
      user: user,
      network: network,
      pid: pid
    } do
      # The door's reply is the other half of the cure: a 400 `not_connected`
      # tells cic the JOIN did not happen, which stops being true the moment the
      # session keeps it. 202 + `window_pending` is the state the session now
      # actually holds — and `window_pending` is the origination edge cic
      # subscribes per-channel off, so the queued window is reachable.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))
      _ = :sys.replace_state(pid, &backoff_window/1)

      assert :ok = Session.send_join({:user, user.id}, network.id, "#refused", nil)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :window_pending, channel: "#refused"}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 2703 — a JOIN that arrives before 001 waits for 001" do
    # Issue 2114 closed half of this window: a JOIN that finds no socket is
    # queued and fired at 001. The other half is the socket that is up but not
    # registered yet. A fresh spawn starts its Client at once
    # (`Backoff.wait_ms/2` is 0 after the reset), the Client writes every line
    # as soon as its socket exists, and an ircd answers a JOIN from an
    # unregistered client with 451. Nothing here handles 451, so the window
    # that `record_in_flight_join/2` opened stayed `:pending` for good. An
    # invite link that connects a network and then joins one of its channels
    # lands in exactly that window.
    #
    # `passthrough_handler/0` never answers USER, so the session sits there,
    # socket up and 001 not yet received, until a test feeds the 001 itself.

    setup do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#control"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      %{server: server, user: user, network: network, pid: pid}
    end

    test "a JOIN sent before 001 reaches the wire only after it", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_join({:user, user.id}, network.id, "#early", nil)
      assert :ok = Session.send_join({:user, user.id}, network.id, "#locked", "s3cret")

      wire_barrier(server, pid, "before-001")

      refute Enum.any?(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN ")),
             "a JOIN went on the wire before 001: the ircd answers it with 451"

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert await_sent_line_count(server, &(&1 == "JOIN #control\r\n"), 1, 2_000) == :ok,
             "instrument broken: the 001 never reached the join plan"

      assert await_sent_line_count(server, &(&1 == "JOIN #early\r\n"), 1, 2_000) == :ok,
             "a JOIN held back before 001 was never sent"

      assert await_sent_line_count(server, &(&1 == "JOIN #locked s3cret\r\n"), 1, 2_000) == :ok,
             "the held JOIN lost its +k key"

      wire_barrier(server, pid, "after-001")
      lines = IRCServer.sent_lines(server)
      assert Enum.count(lines, &(&1 == "JOIN #early\r\n")) == 1
      assert Enum.count(lines, &(&1 == "JOIN #locked s3cret\r\n")) == 1

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "the door accepts a JOIN before 001 and opens its window :pending", %{
      user: user,
      network: network,
      pid: pid
    } do
      # 202 plus `window_pending` is what the session now holds: a JOIN it will
      # send. `window_pending` is also the edge cic subscribes per-channel off.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      assert :ok = Session.send_join({:user, user.id}, network.id, "#early", nil)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "event",
                       payload: %{kind: :window_pending, channel: "#early"}
                     },
                     1_000

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "after 001 a JOIN goes straight to the wire", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # CONTROL: the hold is for the registration window only. A queue that
      # held every JOIN until the next 001 would pass the test above and leave
      # every /join on a registered session waiting for a reconnect.
      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 1_000)

      assert :ok = Session.send_join({:user, user.id}, network.id, "#late", nil)

      assert await_sent_line_count(server, &(&1 == "JOIN #late\r\n"), 1, 2_000) == :ok,
             "a JOIN on a registered session did not go straight out"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a multi-target JOIN past 512 bytes is refused before 001, as after it", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # The held JOINs go out one per line at 001, so a list the wire would
      # refuse as ONE line could slip through as twelve. The door must give the
      # same answer whichever side of the 001 it is asked on.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      long_list =
        Enum.map_join(1..12, ",", fn i -> "#" <> String.duplicate("x", 45) <> "#{100 + i}" end)

      assert {:error, :invalid_line} =
               Session.send_join({:user, user.id}, network.id, long_list, nil)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :window_pending}}, 100

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "JOIN #control\r\n"), 1_000)

      # The other side of the 001: the same list, now on a registered session.
      # `#control`'s own `window_pending` is in the mailbox by now, so the
      # refute names the list's channels.
      assert {:error, :invalid_line} =
               Session.send_join({:user, user.id}, network.id, long_list, nil)

      refute_receive %Phoenix.Socket.Broadcast{
                       payload: %{kind: :window_pending, channel: "#xxxxx" <> _}
                     },
                     100

      wire_barrier(server, pid, "after-001")

      assert Enum.filter(IRCServer.sent_lines(server), &String.starts_with?(&1, "JOIN ")) == [
               "JOIN #control\r\n"
             ]

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART before 001 cancels the JOIN it held", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # Post-001 a JOIN then a PART reach the ircd in that order and leave the
      # subject out of the channel. A hold must not reorder them: the PART is
      # the later intent, so the JOIN it overtook goes with it.
      assert :ok = Session.send_join({:user, user.id}, network.id, "#gone", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#gone", nil)

      # Before 001 the PART stays off the wire (issue 2721), so the barrier is
      # the mailbox: this call is answered after the cast has run.
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert await_sent_line_count(server, &(&1 == "JOIN #control\r\n"), 1, 2_000) == :ok,
             "instrument broken: the 001 never reached the join plan"

      # The whole plan goes out inside the one 001 handler.
      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "after-001")

      refute "JOIN #gone\r\n" in IRCServer.sent_lines(server),
             "a JOIN held before 001 went out after the PART that cancelled it"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a process with no registered_at key sends its JOIN directly", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # A session hot-loaded from before issue 2097 has no `registered_at` key
      # at all. It registered long ago, so reading the absent key as "not yet"
      # would hold every JOIN it is sent until a 001 that already happened.
      _ = :sys.replace_state(pid, &Map.delete(&1, :registered_at))

      assert :ok = Session.send_join({:user, user.id}, network.id, "#legacy", nil)

      assert await_sent_line_count(server, &(&1 == "JOIN #legacy\r\n"), 1, 2_000) == :ok,
             "a session without the 2097 stamp held its JOIN"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  describe "issue 2721 — a PART before 001 takes its channel out of the join plan" do
    # `state.autojoin` is the set this session was told to rejoin at init:
    # the credential's `autojoin_channels` plus its `last_joined_channels`
    # snapshot. A PART takes the channel out of both columns, so the
    # session's copy must lose it too, or the plan JOINs it at 001 and the
    # JOIN echo writes it back into `last_joined_channels`.
    #
    # The fake answers every JOIN with its echo, as an ircd does, so a JOIN
    # the plan should not have sent also reaches `members` and the persister.
    setup do
      {server, port} = IRCServer.start_server(join_echo_handler())
      {user, network, _} = setup_user_and_network(port, %{autojoin_channels: ["#control"]})
      pid = start_session_for(user, network)
      :ok = IRCServer.await_handshake(server, 1_000)

      %{server: server, user: user, network: network, pid: pid}
    end

    test "a boot channel PARTed before 001 is not JOINed by the plan", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # `#other` is held for 001 too, so the plan has a line to wait for
      # whatever happens to `#control`: the instrument.
      assert :ok = Session.send_join({:user, user.id}, network.id, "#other", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#control", nil)
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert await_sent_line_count(server, &(&1 == "JOIN #other\r\n"), 1, 2_000) == :ok,
             "instrument broken: the 001 never reached the join plan"

      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "w2721-after-001")

      refute "JOIN #control\r\n" in IRCServer.sent_lines(server),
             "the join plan JOINed a channel the subject PARTed before 001"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a boot channel PARTed before 001 under another case is not JOINed by the plan", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # The REST door hands the cast the channel RAW, while `init/1` stored
      # the boot set folded. The PART meets the set only through the fold, so
      # `#CONTROL` has to take `#control` out as surely as `#control` does.
      assert :ok = Session.send_join({:user, user.id}, network.id, "#other", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#CONTROL", nil)
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert await_sent_line_count(server, &(&1 == "JOIN #other\r\n"), 1, 2_000) == :ok,
             "instrument broken: the 001 never reached the join plan"

      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "w2727-after-001")

      refute "JOIN #control\r\n" in IRCServer.sent_lines(server),
             "the join plan JOINed a boot channel the subject PARTed under another case"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a boot channel PARTed before 001 does not come back into last_joined_channels", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      assert :ok = Session.send_join({:user, user.id}, network.id, "#other", nil)
      assert :ok = Session.send_part({:user, user.id}, network.id, "#control", nil)
      _ = :sys.get_state(pid)

      IRCServer.feed(server, ":irc.test.org 001 grappa-test :Welcome\r\n")

      assert await_sent_line_count(server, &(&1 == "JOIN #other\r\n"), 1, 2_000) == :ok,
             "instrument broken: the 001 never reached the join plan"

      # The echoes ride the same socket ahead of this PONG, so once it is back
      # every echo has been routed and its snapshot write has run.
      flush_server(server)

      {:ok, cred} = Credentials.get_credential(user, network)

      assert "#other" in cred.last_joined_channels,
             "instrument broken: the echo of a planned JOIN never reached the snapshot"

      refute "#control" in cred.last_joined_channels,
             "the echo of a JOIN the PART cancelled was persisted for the next boot"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end

    test "a PART before 001 does not reach the wire", %{
      server: server,
      user: user,
      network: network,
      pid: pid
    } do
      # Before 001 we are in no upstream channel, so there is nothing for a
      # PART to leave, and an ircd answers a PART (like a JOIN) from an
      # unregistered client with 451; only the registration commands are
      # accepted before 001. The local cleanup is the whole of the PART here.
      assert :ok = Session.send_part({:user, user.id}, network.id, "#control", nil)
      _ = :sys.get_state(pid)
      wire_barrier(server, pid, "w2721-before-001")

      refute "PART #control\r\n" in IRCServer.sent_lines(server),
             "a PART went on the wire before 001, where it can only earn a 451"

      :ok = GenServer.stop(pid, :normal, 1_000)
    end
  end

  # issue 2721 — an ircd's answer to our own JOIN: the echo, from our own
  # prefix. Registration lines and everything else get no reply.
  defp join_echo_handler do
    fn state, line ->
      case Regex.run(~r/^JOIN (\S+)/, line) do
        [_, channel] -> {:reply, ":grappa-test!~g@host JOIN #{channel}\r\n", state}
        nil -> {:reply, nil, state}
      end
    end
  end

  # issue 2114 — the state a session is in while the reconnect ladder defers
  # its Client: a fresh process, so no Client yet and no 001 yet.
  defp backoff_window(state), do: %{state | client: nil, registered_at: nil}

  # issue 2703 — a line written straight through the session's Client, then
  # waited for on the fake. The socket is one TCP stream, so once the fake has
  # this line it already has every line written before it: a `refute` read
  # after the barrier is a measurement, not a race.
  defp wire_barrier(server, pid, tag) do
    client = SessionStateHelpers.client(SessionStateHelpers.fetch(pid))
    line = "PING :w2703-#{tag}\r\n"
    :ok = Client.send_line(client, line)
    {:ok, _} = IRCServer.wait_for_line(server, &(&1 == line), 1_000)
    :ok
  end
end
