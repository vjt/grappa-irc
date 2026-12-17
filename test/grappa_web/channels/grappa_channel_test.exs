defmodule GrappaWeb.GrappaChannelTest do
  @moduledoc """
  Channel tests for `GrappaWeb.GrappaChannel`.

  The channel is a thin pass-through: the framework's auto-installed
  fastlane (Phoenix.Channel.Server.init/1) subscribes the transport
  pid for the joined topic and writes any
  `%Phoenix.Socket.Broadcast{event: "event", payload: ...}` arriving
  via `Grappa.PubSub.broadcast_event/2` directly to the WS as a single
  frame. Tests verify the join shape (which topics are accepted, which
  are rejected), the authz check that rejects topics belonging to a
  different user, and the broadcast → push contract.

  BUG 6 (2026-05-05): the channel previously called
  `Phoenix.PubSub.subscribe/2` manually in `join/3` IN ADDITION to the
  framework fastlane, which double-pushed every event. Fixed by
  removing the manual subscribe and migrating all broadcasters to
  `Grappa.PubSub.broadcast_event/2`. The two regression tests below
  (`BUG 6 regression: ...`) lock in the single-push invariant.

  Sub-task 2h shifts every Grappa topic to be rooted in the user
  discriminator (`grappa:user:{name}/...`) so multi-user instances
  cannot cross-deliver broadcasts. The authz check on join enforces
  that no socket can subscribe to another user's topic, even if the
  string is well-formed.

  Sub-task S2.5 adds after-join snapshots:

    * Joining the user-level topic delivers `query_windows_list` (for
      authenticated users; skipped for visitors).
    * Joining a channel-level topic delivers cached `topic_changed` and
      `channel_modes_changed` snapshots (best-effort; skips gracefully
      when no session is running or the cache is empty).

  `Phoenix.PubSub` is process-routed but topics are global, so two
  `async: true` tests that share a topic name will see each other's
  broadcasts. Each test below uses a distinct identifier so the topic
  namespace is partitioned per-test.
  """
  use GrappaWeb.ChannelCase, async: false

  import Grappa.AuthFixtures

  alias Grappa.IRCServer

  alias Grappa.{
    Accounts,
    AdmissionStateHelpers,
    Networks,
    Protocol,
    QueryWindows,
    Repo,
    ScrollbackHelpers,
    Session,
    Subject,
    Visitors,
    WSPresence
  }

  alias Grappa.Networks.{Credentials, Servers}
  alias Grappa.PubSub.Topic
  alias Grappa.Scrollback.Wire
  alias Grappa.Visitors.Reaper
  alias Grappa.Visitors.SessionPlan, as: VisitorSessionPlan
  alias GrappaWeb.UserSocket

  # #653/#499 — this file spawns real `Session.Server`s (see
  # `setup_user_and_network_with_session/2`), but the app-wide singletons
  # those sessions touch — `NetworkCircuit` + `Backoff` ETS,
  # `SessionSupervisor`/`SessionRegistry` — survive the `Sandbox` across
  # tests, so a leftover row keyed by a sqlite-recycled `network_id` can
  # bleed from an earlier test into a later one (the #499 class). Clear all
  # three at the START of every test — the documented `AdmissionStateHelpers`
  # pattern the ~20 other singleton-touching test files already follow; this
  # file had only referenced it in a comment (the `on_exit` teardown below).
  setup do
    AdmissionStateHelpers.reset_all()
    :ok
  end

  # Mirrors `UserSocket.connect/3`'s assigns surface — assigns
  # `:user_name` AND `:current_subject` (V4: channel arms read the
  # bare-id subject directly so visitor watchlist arms can lift
  # without a per-arm visitor? branch). When `subject` is omitted,
  # derives from `user_name`'s `"visitor:" <> uuid` prefix:
  # everything-else is treated as a user. Tests that need a different
  # subject (e.g. user_name from the route but subject from a fixture)
  # pass `subject:` explicitly.
  defp build_socket(user_name, opts \\ []) do
    subject =
      Keyword.get_lazy(opts, :subject, fn ->
        case String.split(user_name, "visitor:", parts: 2) do
          ["", visitor_id] -> {:visitor, visitor_id}
          _ -> {:user, Ecto.UUID.generate()}
        end
      end)

    # Issue 2597 — `:assigns` adds what `UserSocket.connect/3` would set for
    # a particular bearer (`is_admin`, `current_session_kind`).
    socket(
      UserSocket,
      "user_socket:#{user_name}",
      Map.merge(
        %{
          user_name: user_name,
          current_subject: subject,
          # #630 — UserSocket.connect/3 always assigns `current_session_id`, and
          # the inbound `handle_in/3` request-budget guard reads it, so the
          # fixture must carry it too (a generated bearer is fine — the budget
          # only revokes on the sever crossing, which the generous test config
          # never reaches). Overridable for the budget/sever tests.
          current_session_id: Keyword.get(opts, :session_id, Ecto.UUID.generate()),
          # #1088 — `UserSocket.connect/3` mints one per CONNECTION, so two
          # fixture sockets are two connections. Generated per call on purpose:
          # a shared constant would make the addressed-delivery tests below pass
          # for the wrong reason (one topic, two subscribers = the fan-out again).
          socket_ref: Keyword.get(opts, :socket_ref, Ecto.UUID.generate())
        },
        Keyword.get(opts, :assigns, %{})
      )
    )
  end

  # Drain up to `max_attempts` query_windows_list pushes and return the
  # LAST one's `windows` map. Used in tests where a direct DB mutation
  # (via context fn) and a channel inbound event both fire broadcasts, so
  # there may be two consecutive query_windows_list pushes in the mailbox;
  # we want the last one (the authoritative post-mutation state).
  defp drain_for_query_windows_list(max_attempts) do
    drain_for_query_windows_list(max_attempts, nil)
  end

  defp drain_for_query_windows_list(0, last_windows), do: last_windows || %{}

  defp drain_for_query_windows_list(remaining, last_windows) do
    receive do
      %Phoenix.Socket.Message{event: "event", payload: %{kind: :query_windows_list, windows: w}} ->
        drain_for_query_windows_list(remaining - 1, w)
    after
      200 ->
        last_windows || %{}
    end
  end

  # Shared IRC-fake helpers for after-join snapshot tests.

  defp setup_user_and_network_with_session(port, extra_cred_attrs \\ %{}) do
    user_name = "ch-snap-#{System.unique_integer([:positive])}"
    user = user_fixture(name: user_name)

    slug = "snap-net-#{System.unique_integer([:positive])}"
    {:ok, network} = Networks.find_or_create_network(%{slug: slug})
    {:ok, _} = Servers.add_server(network, %{host: "127.0.0.1", port: port, tls: false})

    base = %{nick: "grappa-snap", auth_method: :none, autojoin_channels: ["#snap"]}
    {:ok, credential} = Credentials.bind_credential(user, network, Map.merge(base, extra_cred_attrs))
    preloaded = Repo.preload(credential, :network)

    {:ok, plan} = Networks.SessionPlan.resolve(preloaded)
    {:ok, _} = Session.start_session({:user, user.id}, network.id, plan)

    # Stop the Session at test end so the next test's
    # `AdmissionStateHelpers.reset_all/0` doesn't race a
    # post-IRC-fake-shutdown reconnect loop (upstream
    # `:econnrefused` → `:transient` respawn → orphan in
    # `SessionRegistry` not under `SessionSupervisor`). The
    # `Session.stop_session/2` verb is the production teardown
    # path: synchronous, supervisor-mediated, registry-drained.
    on_exit(fn -> Session.stop_session({:user, user.id}, network.id) end)

    {user, network}
  end

  # Visitor counterpart to `setup_user_and_network_with_session/1`. Mints a
  # `%Visitor{}` row pointing at a fresh per-test network slug, attaches one
  # server endpoint to the network at `port`, then resolves the visitor plan
  # via `Visitors.SessionPlan.resolve/1` and starts a real `Session.Server`
  # under the `{:visitor, visitor.id}` subject. Returns the visitor +
  # network so tests can build a `"visitor:#{visitor.id}"` socket and push
  # ops verbs through `Session.send_*` end-to-end.
  defp setup_visitor_and_network_with_session(port) do
    slug = "snap-visitor-net-#{System.unique_integer([:positive])}"
    {:ok, network} = Networks.find_or_create_network(%{slug: slug})
    {:ok, _} = Servers.add_server(network, %{host: "127.0.0.1", port: port, tls: false})

    visitor =
      visitor_fixture(
        nick: "grappa-snap-v#{System.unique_integer([:positive])}",
        network_slug: slug
      )

    {:ok, plan} = VisitorSessionPlan.resolve(visitor, network)
    {:ok, _} = Session.start_session({:visitor, visitor.id}, network.id, plan)

    on_exit(fn -> Session.stop_session({:visitor, visitor.id}, network.id) end)

    {visitor, network}
  end

  # #211 phase 7 — the visitor nick lives on its per-network credential now
  # (the `visitors.nick` scalar is dropped). Resolve the representative
  # (identity-anchor) credential's nick for tests that need to interpolate
  # the visitor's own nick into fed IRC lines.
  defp visitor_nick(visitor) do
    {:ok, cred} = Credentials.representative_visitor_credential(visitor.id)
    cred.nick
  end

  defp welcome_session_on_channel(server, channel) do
    :ok = IRCServer.await_handshake(server, 1_000)
    IRCServer.feed(server, ":irc.test.org 001 grappa-snap :Welcome\r\n")
    {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #{channel}"), 1_000)
    IRCServer.feed(server, ":grappa-snap!u@h JOIN :#{channel}\r\n")
    flush_server(server)
  end

  # Visitor counterpart: welcomes the session using the visitor's own nick
  # (`grappa-snap` is hard-coded above for the user-class helper and would
  # not match the visitor's `state.nick`). Visitor session_plan carries
  # `autojoin = []` (visitor's `last_joined_channels` empty for a fresh
  # row), so the JOIN is driven explicitly via `Session.send_join/4` rather
  # than waiting for the 001-autojoin loop.
  defp welcome_visitor_on_channel(server, subject, network_id, nick, channel) do
    :ok = IRCServer.await_handshake(server, 1_000)
    IRCServer.feed(server, ":irc.test.org 001 #{nick} :Welcome\r\n")
    :ok = Session.send_join(subject, network_id, channel, nil)
    {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "JOIN #{channel}"), 1_000)
    IRCServer.feed(server, ":#{nick}!u@h JOIN :#{channel}\r\n")
    flush_server(server)
  end

  defp flush_server(server) do
    token = "flush-#{System.unique_integer([:positive])}"
    IRCServer.feed(server, "PING :#{token}\r\n")
    {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PONG :#{token}\r\n"), 1_000)
  end

  describe "join grappa:user:{user}/network:{net}/channel:{chan}" do
    test "delivers PubSub-broadcast events verbatim when authz passes" do
      user_name = "vjt-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "ch-happy-#{System.unique_integer([:positive])}"})

      chan = "#ch_happy"
      topic = Topic.channel(user_name, network.slug, chan)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      {:ok, message} =
        ScrollbackHelpers.insert(%{
          user_id: user.id,
          network_id: network.id,
          channel: chan,
          server_time: 1_700_000_000_000,
          kind: :privmsg,
          sender: "<local>",
          body: "ciao raga"
        })

      # #1657b — the broadcast door takes the slug it is publishing under; no
      # preload, mirroring what `Session.Persistor` does in production.
      payload = Wire.message_payload(message, network.slug)

      Grappa.PubSub.broadcast_event(topic, payload)

      assert_push("event", ^payload)
    end

    test "broadcasts on a sibling channel topic do NOT reach this socket" do
      user_name = "vjt-#{System.unique_integer([:positive])}"
      net = "ch_sibling_net-#{System.unique_integer([:positive])}"
      joined = Topic.channel(user_name, net, "#ch_joined")
      other = Topic.channel(user_name, net, "#ch_other")

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(joined, %{})

      Grappa.PubSub.broadcast_event(other, %{kind: :message})

      refute_push("event", _, 50)
    end

    test "after-join snapshot: pushes cached topic_changed if session has topic cached" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # Seed the topic cache via 332 RPL_TOPIC
      IRCServer.feed(irc_server, ":irc.test.org 332 grappa-snap #snap :Snapshot topic\r\n")
      flush_server(irc_server)

      # Now join the channel-level Phoenix Channel topic
      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # Must receive the cached topic_changed snapshot
      assert_push("event", %{kind: :topic_changed, channel: "#snap", topic: %{text: "Snapshot topic"}})
    end

    test "after-join snapshot: pushes cached channel_modes_changed if session has modes cached" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # Seed modes cache via 324 RPL_CHANNELMODEIS
      IRCServer.feed(irc_server, ":irc.test.org 324 grappa-snap #snap +nt\r\n")
      flush_server(irc_server)

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :channel_modes_changed, channel: "#snap", modes: %{modes: modes}})
      assert "n" in modes
      assert "t" in modes
    end

    # #1255 — ISUPPORT is a per-NETWORK fact and the live broadcast always
    # rode the user topic. Only the cold replay was mis-scoped, onto the
    # per-channel snapshot: a client in ten channels got ten byte-identical
    # copies, and a client in none got zero. This is the fan-out half.
    test "after-join snapshot: does NOT push ISUPPORT on a channel topic (#1255)" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      IRCServer.feed(
        irc_server,
        ":irc.test.org 005 grappa-snap CHANMODES=beI,k,l,imnpst PREFIX=(qaohv)~&@%+ :are supported\r\n"
      )

      # Seed the modes cache (324 RPL_CHANNELMODEIS) purely as a WITNESS:
      # without it a refutation would also pass against a snapshot that had
      # stopped pushing anything at all.
      IRCServer.feed(irc_server, ":irc.test.org 324 grappa-snap #snap +nt\r\n")

      flush_server(irc_server)

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # The channel snapshot still delivers the facts that ARE channel
      # properties; ISUPPORT, which is not one, no longer rides along.
      assert_push("event", %{kind: :channel_modes_changed, channel: "#snap"})
      refute_push("event", %{kind: :isupport_changed}, 200)
    end

    test "after-join snapshot: no push when no session is running for channel" do
      user_name = "ch-nosession-#{System.unique_integer([:positive])}"
      net_slug = "nosession-net-#{System.unique_integer([:positive])}"
      # No session started — snapshot is best-effort, no crash expected
      topic = Topic.channel(user_name, net_slug, "#nowhere")

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # No topic_changed push; no crash
      refute_push("event", %{kind: :topic_changed}, 100)
      refute_push("event", %{kind: :channel_modes_changed}, 100)
      # CP15 B3 closes the deploy-reconnect race for window_state +
      # members too; cold subscribe with no session must not push these.
      refute_push("event", %{kind: :joined}, 100)
      refute_push("event", %{kind: :kicked}, 100)
      refute_push("event", %{kind: :join_failed}, 100)
      refute_push("event", %{kind: :members_seeded}, 100)
    end

    test "after-join snapshot: pushes cached members_seeded if session has members for channel (CP15 B3)" do
      # B3 deploy-reconnect race fix: cic reconnects to a session whose
      # members_seeded broadcast already fired before the WS subscribe
      # landed → without snapshot push, cic's members pane stays empty.
      # The snapshot push closes the race by re-emitting the seeded list
      # on the cold subscribe.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # Seed members via 353 RPL_NAMREPLY + 366 RPL_ENDOFNAMES.
      IRCServer.feed(
        irc_server,
        ":irc.test.org 353 grappa-snap = #snap :@op_a +voice_a plain_b\r\n"
      )

      IRCServer.feed(
        irc_server,
        ":irc.test.org 366 grappa-snap #snap :End of /NAMES list\r\n"
      )

      flush_server(irc_server)

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :members_seeded,
        channel: "#snap",
        members: members
      })

      assert Enum.any?(members, &match?(%{nick: "op_a"}, &1))
      assert Enum.any?(members, &match?(%{nick: "voice_a"}, &1))
      assert Enum.any?(members, &match?(%{nick: "plain_b"}, &1))
    end

    test "after-join snapshot: pushes window_state joined when session is in :joined state (CP15 B3)" do
      # Same race motivation as members_seeded: B1's :joined broadcast
      # may have fired before WS subscribe; the snapshot push must
      # re-emit it so cic transitions the window from :pending to
      # :joined on reconnect without polling.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      # welcome_session_on_channel feeds the self-JOIN echo, which sets
      # window_states["#snap"] = :joined via the B1 apply_effects arm.
      welcome_session_on_channel(irc_server, "#snap")

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :joined,
        channel: "#snap",
        state: :joined
      })
    end

    test "after-join snapshot: pushes window_state kicked with by + reason when session is :kicked (CP15 B3)" do
      # Snapshot payload must be byte-identical to the event-time
      # broadcast — including by + reason — so cic's renderer doesn't
      # branch on origin. Validates the window_kicked_meta mirror map.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # Drive into :kicked via an inbound KICK targeting our nick.
      IRCServer.feed(irc_server, ":alice!u@h KICK #snap grappa-snap :behave\r\n")
      flush_server(irc_server)

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :kicked,
        channel: "#snap",
        state: :kicked,
        by: "alice",
        reason: "behave"
      })
    end

    test "after-join snapshot: pushes cached members_seeded for visitor subjects (2026-05-27)" do
      # Pre-fix `push_channel_snapshot/4` routed through `safe_get_user/1`
      # which raised `Ecto.NoResultsError` on the `"visitor:" <> id`
      # prefix and was rescued to `:error` — visitor snapshots never
      # pushed. Live incident: a visitor `/join`ed `#sbiffo`, server
      # received NAMES (state.members + seeded_channels populated) and
      # broadcast `members_seeded` BEFORE cic's WS topic subscribe
      # landed → no subscriber, broadcast dropped → cic's MembersPane
      # stayed empty. The user-class equivalent of this test
      # ("CP15 B3") already covered the user path; this is the visitor
      # parity case.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)

      welcome_visitor_on_channel(
        irc_server,
        {:visitor, visitor.id},
        network.id,
        visitor_nick(visitor),
        "#snap"
      )

      IRCServer.feed(
        irc_server,
        ":irc.test.org 353 #{visitor_nick(visitor)} = #snap :@op_a +voice_a plain_b\r\n"
      )

      IRCServer.feed(
        irc_server,
        ":irc.test.org 366 #{visitor_nick(visitor)} #snap :End of /NAMES list\r\n"
      )

      flush_server(irc_server)

      topic = Topic.channel("visitor:" <> visitor.id, network.slug, "#snap")

      {:ok, _, _} =
        ("visitor:" <> visitor.id)
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :members_seeded,
        channel: "#snap",
        members: members
      })

      assert Enum.any?(members, &match?(%{nick: "op_a"}, &1))
      assert Enum.any?(members, &match?(%{nick: "voice_a"}, &1))
      assert Enum.any?(members, &match?(%{nick: "plain_b"}, &1))
    end

    test "after-join snapshot: pushes window_state join_failed with reason + numeric when session is :failed (CP15 B3)" do
      # Validates the window_failure_numerics mirror — the snapshot
      # carries `numeric` as a stable cross-language key for a future
      # cic-side i18n layer (server-provided reasons are
      # upstream-language-locked; numerics are RFC).
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 grappa-snap :Welcome\r\n")
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "JOIN #snap"), 1_000)

      # Now feed a 473 ERR_INVITEONLYCHAN — autojoin recorded
      # in_flight_joins["#snap"] so the failure correlates and
      # window_states["#snap"] flips to :failed.
      IRCServer.feed(
        irc_server,
        ":irc.test.org 473 grappa-snap #snap :Cannot join channel (+i)\r\n"
      )

      flush_server(irc_server)

      topic = Topic.channel(user.name, network.slug, "#snap")

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :join_failed,
        channel: "#snap",
        state: :failed,
        reason: "Cannot join channel (+i)",
        numeric: 473
      })
    end
  end

  # CP29 R-3 — channel join reply carries the current read cursor (or
  # nil when no cursor exists yet). cic uses this to skip a per-window
  # REST round-trip on subscribe; the bulk envelope from /me is the
  # boot-time path.
  describe "join reply — read cursor (CP29 R-3) + unread count (2026-06-01)" do
    test "channel topic join returns nil cursor + zero unread when no cursor exists and channel empty" do
      user_name = "rc-cursor-nil-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "rc-net-#{System.unique_integer([:positive])}"})

      topic = Topic.channel(user_name, network.slug, "#fresh")

      {:ok, reply, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{
               read_cursor: nil,
               window_counts: %{messages: 0, mentions: 0, events: 0, severity: :none}
             }
    end

    test "channel topic join returns the cursor id and unread count (cursor at tail → 0)" do
      user_name = "rc-cursor-hit-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "rc-net-#{System.unique_integer([:positive])}"})

      {:ok, msg} =
        ScrollbackHelpers.insert(%{
          user_id: user.id,
          network_id: network.id,
          channel: "#hit",
          server_time: 1,
          kind: :privmsg,
          sender: "vjt",
          body: "hi"
        })

      {:ok, _} = Grappa.ReadCursor.set({:user, user.id}, network.id, "#hit", msg.id)

      topic = Topic.channel(user_name, network.slug, "#hit")

      {:ok, reply, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{
               read_cursor: msg.id,
               window_counts: %{messages: 0, mentions: 0, events: 0, severity: :none}
             }
    end

    test "channel topic join surfaces the unread count when rows exist past the cursor" do
      user_name = "rc-unread-count-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "rc-net-#{System.unique_integer([:positive])}"})

      {:ok, anchor} =
        ScrollbackHelpers.insert(%{
          user_id: user.id,
          network_id: network.id,
          channel: "#busy",
          server_time: 1,
          kind: :privmsg,
          sender: "vjt",
          body: "old"
        })

      {:ok, _} = Grappa.ReadCursor.set({:user, user.id}, network.id, "#busy", anchor.id)

      for i <- 1..3 do
        {:ok, _} =
          ScrollbackHelpers.insert(%{
            user_id: user.id,
            network_id: network.id,
            channel: "#busy",
            server_time: 1 + i,
            kind: :privmsg,
            sender: "peer",
            body: "msg #{i}"
          })
      end

      topic = Topic.channel(user_name, network.slug, "#busy")

      {:ok, reply, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{
               read_cursor: anchor.id,
               window_counts: %{messages: 3, mentions: 0, events: 0, severity: :message}
             }
    end

    test "channel topic join with no cursor yet counts every row as unread" do
      user_name = "rc-no-cursor-all-unread-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "rc-net-#{System.unique_integer([:positive])}"})

      for i <- 1..2 do
        {:ok, _} =
          ScrollbackHelpers.insert(%{
            user_id: user.id,
            network_id: network.id,
            channel: "#never-opened",
            server_time: i,
            kind: :privmsg,
            sender: "peer",
            body: "msg #{i}"
          })
      end

      topic = Topic.channel(user_name, network.slug, "#never-opened")

      {:ok, reply, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{
               read_cursor: nil,
               window_counts: %{messages: 2, mentions: 0, events: 0, severity: :message}
             }
    end

    test "channel topic join surfaces the unread count for visitor subjects too" do
      slug = "rc-net-visitor-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      {:ok, anchor} =
        ScrollbackHelpers.insert(%{
          visitor_id: visitor.id,
          network_id: network.id,
          channel: "#visited",
          server_time: 1,
          kind: :privmsg,
          sender: "vjt",
          body: "anchor"
        })

      {:ok, _} = Grappa.ReadCursor.set({:visitor, visitor.id}, network.id, "#visited", anchor.id)

      for i <- 1..2 do
        {:ok, _} =
          ScrollbackHelpers.insert(%{
            visitor_id: visitor.id,
            network_id: network.id,
            channel: "#visited",
            server_time: 1 + i,
            kind: :privmsg,
            sender: "peer",
            body: "msg #{i}"
          })
      end

      topic = Topic.channel("visitor:" <> visitor.id, network.slug, "#visited")

      {:ok, reply, _} =
        ("visitor:" <> visitor.id)
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{
               read_cursor: anchor.id,
               window_counts: %{messages: 2, mentions: 0, events: 0, severity: :message}
             }
    end

    # #447 — the user topic is the FIRST topic cic joins, so its join reply
    # is the "initial WS payload": it carries `protocol_version` (and only
    # that — no per-channel cursor concept at the user level). Mirrors
    # `GET /api/config` so a client that skipped the REST probe still learns
    # the protocol on connect. Pre-#447 this reply was `%{}`.
    test "user-level topic join reply carries protocol_version (initial WS payload)" do
      user_name = "rc-user-proto-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)

      topic = Topic.user(user_name)

      {:ok, reply, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert reply == %{protocol_version: Protocol.version()}
    end
  end

  describe "join grappa:user:{user}" do
    test "subscribes to the user-level topic and pushes events verbatim" do
      user_name = "ch_user_test-#{System.unique_integer([:positive])}"
      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      payload = %{kind: :motd, body: "welcome"}
      Grappa.PubSub.broadcast_event(topic, payload)

      assert_push("event", ^payload)
    end

    # #364 web S4 — the #247 after-join snapshot pushes (push_notify_list +
    # push_presence_if_live) had zero channel-test coverage. These pin the
    # three contract branches: the full notify_list snapshot always fires;
    # presence_snapshot fires per bound network with a live, non-empty map;
    # it is skipped when no session is running.
    test "user-topic join pushes the notify_list snapshot (#364 web S4)" do
      user_name = "ch-notify-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "notify-snap-#{System.unique_integer([:positive])}"})

      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user_name)

      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket(subject: {:user, user.id})
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :notify_list, networks: networks})
      assert [%{nick: "Foo"}] = networks[network.id]
    end

    test "user-topic join skips presence_snapshot when no session is live (#364 web S4)" do
      user_name = "ch-nopres-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "nopres-#{System.unique_integer([:positive])}"})

      # A watch entry exists but NO Session.Server runs (parked/absent), so
      # presence_snapshot has nothing live to read → must be skipped.
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user_name)

      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket(subject: {:user, user.id})
        |> subscribe_and_join(topic, %{})

      # notify_list still fires (DB read); presence_snapshot never does.
      assert_push("event", %{kind: :notify_list})
      refute_push("event", %{kind: :presence_snapshot}, 100)
    end

    test "user-topic join pushes presence_snapshot for a live non-empty map (#364 web S4)" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      # Seed the watch list BEFORE end-of-MOTD so arm_presence reads it.
      {:ok, _} = Grappa.Notify.add({:user, user.id}, network.id, ["Foo"], user.name)

      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 grappa-snap :Welcome\r\n")
      IRCServer.feed(irc_server, ":irc.test.org 005 grappa-snap WATCH=128 :are supported\r\n")
      IRCServer.feed(irc_server, ":irc.test.org 376 grappa-snap :End of MOTD\r\n")
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WATCH +Foo\r\n"), 1_000)

      # Baseline: Foo already online — populates the session presence map.
      IRCServer.feed(irc_server, ":irc.test.org 604 grappa-snap Foo user host 0 :is online\r\n")
      flush_server(irc_server)

      topic = Topic.user(user.name)

      {:ok, _, _} =
        user.name
        |> build_socket(subject: {:user, user.id})
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :presence_snapshot, network_id: nid, nicks: %{"foo" => :online}})
      assert nid == network.id
    end

    # BUG 6 regression: every channel topic used to have TWO subscribers
    # (the channel pid registered twice — manual subscribe with no metadata
    # AND the framework's auto-installed fastlane), so a single broadcast
    # produced TWO WS pushes per connected socket. Cicchetto's sidebar bumped
    # the unread badge by 2 on every PRIVMSG. Fix: removed the manual
    # `Phoenix.PubSub.subscribe/2` from `GrappaChannel.join/3` and migrated
    # all broadcasters to `Grappa.PubSub.broadcast_event/2` (which goes
    # through `Phoenix.Channel.Server.broadcast/4` and the framework's
    # fastlane). One broadcast → exactly one push.
    test "BUG 6 regression: one broadcast_event yields exactly ONE push per socket" do
      user_name = "ch_bug6-#{System.unique_integer([:positive])}"
      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      payload = %{kind: :motd, body: "single please"}
      Grappa.PubSub.broadcast_event(topic, payload)

      # First push must arrive...
      assert_push("event", ^payload, 200)
      # ...and no second push must follow.
      refute_push("event", ^payload, 200)
    end

    # BUG 6 regression on the channel-level topic — the topic shape that
    # actually triggered the user-visible badge=2 bug (sidebar message
    # counter for #grappa).
    test "BUG 6 regression: channel-level broadcast_event yields exactly ONE push" do
      user_name = "ch_bug6_chan-#{System.unique_integer([:positive])}"
      topic = Topic.channel(user_name, "irc.example", "#grappa")

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      payload = %{kind: :message, message: %{body: "ciao"}}
      Grappa.PubSub.broadcast_event(topic, payload)

      assert_push("event", ^payload, 200)
      refute_push("event", ^payload, 200)
    end

    test "after-join snapshot: visitor socket receives query_windows_list (V2 visitor parity)" do
      # V2 visitor parity (2026-05-15): visitor sockets get the same
      # after_join query_windows_list snapshot as user sockets, so cic
      # restores DM windows across reload regardless of subject kind.
      # Pre-V2 the snapshot was visitor-skipped; V2 lifts the skip.
      visitor_name = "visitor:#{Ecto.UUID.generate()}"
      topic = Topic.user(visitor_name)

      {:ok, _, _} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :query_windows_list, windows: %{}}, 200)
    end

    test "after-join snapshot: authenticated user receives query_windows_list (empty when no windows)" do
      user_name = "qwsnap-#{System.unique_integer([:positive])}"
      user_fixture(name: user_name)
      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # Must receive query_windows_list with empty map
      assert_push("event", %{kind: :query_windows_list, windows: windows})
      assert windows == %{}
    end

    test "after-join snapshot: query_windows_list includes pre-existing open windows" do
      user_name = "qwsnap2-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)
      {:ok, network} = Networks.find_or_create_network(%{slug: "qwsnet-#{System.unique_integer([:positive])}"})
      {:ok, _} = QueryWindows.open({:user, user.id}, network.id, "alice", user_name)

      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :query_windows_list, windows: windows})
      assert is_map(windows)
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      assert "alice" in nicks
    end

    # #1255 — the cold replay, on the topic the fact is scoped to. Two
    # halves, one per consequence named in the issue: the payload reaches a
    # client on the user topic, and it reaches a client that is in NO
    # channel at all — which the per-channel snapshot could never serve.
    test "after-join snapshot: pushes the network's ISUPPORT on the user topic (#216/#1255)" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # Advertise a non-default CHANMODES/PREFIX/CHANTYPES so the pushed
      # snapshot can only have come from the live session, never from cic's
      # built-in default.
      IRCServer.feed(
        irc_server,
        ":irc.test.org 005 grappa-snap CHANMODES=beI,k,l,imnpst PREFIX=(qaohv)~&@%+ CHANTYPES=# LINELEN=600 :are supported\r\n"
      )

      flush_server(irc_server)

      topic = Topic.user(user.name)

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :isupport_changed,
        network_id: net_id,
        prefix: prefix,
        chantypes: chantypes,
        frame_budget_base: base
      })

      assert net_id == network.id
      assert prefix["q"] == "~"
      assert chantypes == ["#"]
      # #1108 — the budget rides the same payload, so moving the replay must
      # not leave the compose-box warning dark on a client with no channels.
      assert base - byte_size("#snap") == Grappa.IRC.LineSplit.frame_budget("#snap", 600)
    end

    test "after-join snapshot: a client in NO channel still gets ISUPPORT (#1255)" do
      # A session parked on the server window, a fresh account before its
      # first JOIN, a user who only reads DMs: none of them subscribe to a
      # topic for a real channel, and the per-network fact must reach them
      # from the per-network topic.
      #
      # This deliberately does NOT claim the pre-#1255 code delivered them
      # nothing — that was asserted from the shape of the code and MEASURED
      # FALSE (see DESIGN_NOTES 2026-08-13). cic also joins the `$server`
      # pseudo-window, which the server cannot distinguish from a channel
      # and which cic wires to the ordinary channel handler, so the old
      # replay did arrive — through a window unrelated to the fact it
      # carried. What this pins is the door, not a rescue.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      # Registration WITHOUT joining any channel — the deliberate difference
      # from `welcome_session_on_channel/2`, which is the only reason this
      # test does the handshake by hand.
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 grappa-snap :Welcome\r\n")

      IRCServer.feed(
        irc_server,
        ":irc.test.org 005 grappa-snap PREFIX=(qaohv)~&@%+ :are supported\r\n"
      )

      flush_server(irc_server)

      topic = Topic.user(user.name)

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :isupport_changed, network_id: net_id, prefix: prefix})
      assert net_id == network.id
      assert prefix["q"] == "~"
    end

    test "after-join snapshot: ISUPPORT reaches a client exactly ONCE per network (#1255)" do
      # The residual defect, and the one worth pinning. Multiplicity is a
      # property of the WIRE: the cic store is a last-write-wins seed, so it
      # cannot observe a payload arriving three times, and no browser test
      # can either. Here the broadcast is directly countable.
      #
      # The client below opens what a real one opens: the user topic, a topic
      # per joined channel, and the `$server` pseudo-window — which is a
      # `{:channel, …}` topic the server cannot tell from a real channel, and
      # is exactly how the pre-fix replay reached a channel-less client. With
      # the replay back inside `push_channel_snapshot/4` this receives THREE
      # byte-identical copies and the refutation below fails; the payload
      # describes the network, so one is the only defensible number.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # A second channel, so the count scales with windows if the scoping
      # regresses — one channel could not tell "per network" from "per
      # channel".
      :ok = Session.send_join({:user, user.id}, network.id, "#snap2", nil)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "JOIN #snap2"), 1_000)
      IRCServer.feed(irc_server, ":grappa-snap!u@h JOIN :#snap2\r\n")

      IRCServer.feed(
        irc_server,
        ":irc.test.org 005 grappa-snap PREFIX=(qaohv)~&@%+ :are supported\r\n"
      )

      flush_server(irc_server)

      socket = build_socket(user.name)

      {:ok, _, _} = subscribe_and_join(socket, Topic.user(user.name), %{})

      for window <- ["#snap", "#snap2", "$server"] do
        {:ok, _, _} =
          user.name
          |> build_socket()
          |> subscribe_and_join(Topic.channel(user.name, network.slug, window), %{})
      end

      # Exactly one: the user-topic replay lands, and nothing follows it from
      # any of the three channel-shaped topics.
      assert_push("event", %{kind: :isupport_changed, network_id: net_id})
      assert net_id == network.id
      refute_push("event", %{kind: :isupport_changed}, 500)
    end

    test "after-join snapshot: pushes the session's umodes on the user topic (#229)" do
      # #229 cold-WS-subscribe race: umodes are per-session (reachable with
      # ZERO channels), so — unlike #216's per-channel isupport snapshot —
      # the umode snapshot rides the USER-topic after_join. cic reconnects
      # its WS long after the 221 RPL_UMODEIS fired, so without this the
      # /mode <nick> modal would stay blank until a mid-session change.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # The upstream reports the connect-time umode set (answering the
      # welcome-time bare MODE query).
      IRCServer.feed(irc_server, ":irc.test.org 221 grappa-snap +iwS\r\n")
      flush_server(irc_server)

      topic = Topic.user(user.name)

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :umode_changed, network_id: net_id, modes: modes})
      assert net_id == network.id
      assert modes == ["S", "i", "w"]
    end

    test "after-join snapshot: replays window_invited — inviter included — for every :invited window on the user topic (#482/#902)" do
      # #482 cold-WS-subscribe: an inbound INVITE we didn't request flips the
      # channel to :invited and broadcasts window_invited on the USER topic
      # ONCE, at INVITE time. A client that subscribes later (reload,
      # backgrounded PWA, WS re-subscribe) misses that single broadcast and
      # the surface evaporates — the invite survives only in scrollback,
      # invisible. The user-topic snapshot must re-surface it, mirroring the
      # umode / query_windows backfill.
      #
      # #902 — the replay must carry `inviter` too. There is no INVITE
      # message in hand on this path, so the nick can only come from the
      # `invited_by` window metadata; if it were still a scrollback-only
      # field, the banner would come back nameless after every reload. This
      # is the assertion that makes that storage load-bearing rather than
      # incidental.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      # An inbound INVITE to OUR nick for a channel we are not in — flips the
      # window to :invited. The event-time broadcast fires HERE, with NO
      # socket subscribed yet: the exact cold-load gap #482 closes.
      IRCServer.feed(irc_server, ":someguy!u@h INVITE grappa-snap #random\r\n")
      flush_server(irc_server)

      topic = Topic.user(user.name)

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :window_invited,
        network: net_slug,
        channel: "#random",
        state: :invited,
        inviter: "someguy"
      })

      assert net_slug == network.slug
    end

    test "after-join snapshot: replays kicked for a :kicked window on the user topic (issue 2323)" do
      # The KICK broadcast `kicked` on the user topic ONCE, with NO socket
      # subscribed yet. The channel left the live keyset with it, so unless it
      # is in autojoin (it happens to be here; the snapshot must not care)
      # `GET /channels` no longer lists it, and a client subscribing later
      # only learns the greyed row exists from this snapshot.
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)

      welcome_session_on_channel(irc_server, "#snap")

      IRCServer.feed(irc_server, ":void!u@h KICK #snap grappa-snap :loser\r\n")
      flush_server(irc_server)

      {:ok, _, _} =
        user.name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user.name), %{})

      assert_push("event", %{
        kind: :kicked,
        network: net_slug,
        channel: "#snap",
        state: :kicked,
        by: "void",
        reason: "loser"
      })

      assert net_slug == network.slug
    end

    # CP23 S4 B4 — bundle_hash push on user-topic join.
    #
    # The `Grappa.Cic.Bundle` reader live-reads `runtime/cicchetto-dist/
    # index.html` on every call. In the test env that file may or may
    # not exist (cicchetto-build is a prod-profile oneshot, not a test
    # prereq). Both shapes are valid contract: hash present → push;
    # absent → skip silently.
    test "after-join snapshot: pushes bundle_hash when cic bundle is on disk, otherwise skips" do
      user_name = "bundlehash-#{System.unique_integer([:positive])}"
      user_fixture(name: user_name)
      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # Drain query_windows_list snapshot first (always pushed for users).
      assert_push("event", %{kind: :query_windows_list})

      case Grappa.Cic.Bundle.current_hash() do
        nil ->
          refute_push("event", %{kind: :bundle_hash}, 100)

        hash when is_binary(hash) ->
          assert_push("event", %{kind: :bundle_hash, hash: ^hash})
      end
    end

    test "after-join snapshot: visitor socket also receives bundle_hash when bundle exists" do
      visitor_name = "visitor:#{Ecto.UUID.generate()}"
      topic = Topic.user(visitor_name)

      {:ok, _, _} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      case Grappa.Cic.Bundle.current_hash() do
        nil ->
          refute_push("event", %{kind: :bundle_hash}, 100)

        hash when is_binary(hash) ->
          assert_push("event", %{kind: :bundle_hash, hash: ^hash})
      end
    end

    # UX-6-B2 (2026-05-21) — `server_settings_changed` after-join push.
    # Cold-WS-subscribe parity with the put-time fan-out emitted by
    # `Admin.SettingsController.update/2`: cic's reactive
    # `serverSettings()` signal is populated before the first
    # ComposeBox render reads `activeHost()`. Parity-with-bundle_hash
    # test pattern.
    test "after-join snapshot: pushes server_settings_changed for user socket" do
      user_name = "settingssnap-#{System.unique_integer([:positive])}"
      user_fixture(name: user_name)
      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :server_settings_changed,
        upload: %{
          active_host: active_host,
          image_per_file_cap_bytes: image_cap,
          video_per_file_cap_bytes: video_cap,
          document_per_file_cap_bytes: document_cap,
          audio_per_file_cap_bytes: audio_cap,
          global_cap_bytes: global_cap_bytes,
          per_user_cap_bytes: per_user_cap,
          per_visitor_cap_bytes: per_visitor_cap,
          video_max_duration_seconds: video_max_duration
        }
      })

      assert active_host in [:embedded, :litterbox]
      assert is_integer(image_cap) and image_cap > 0
      assert is_integer(video_cap) and video_cap > 0
      assert is_integer(document_cap) and document_cap > 0
      assert is_integer(audio_cap) and audio_cap > 0
      assert is_integer(global_cap_bytes) and global_cap_bytes > 0
      # issue 2175 — the per-subject ceilings ride the same snapshot.
      assert is_integer(per_user_cap) and per_user_cap > 0
      assert is_integer(per_visitor_cap) and per_visitor_cap > 0
      assert is_integer(video_max_duration) and video_max_duration > 0
    end

    test "after-join snapshot: pushes server_settings_changed for visitor socket" do
      visitor_name = "visitor:#{Ecto.UUID.generate()}"
      topic = Topic.user(visitor_name)

      {:ok, _, _} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{
        kind: :server_settings_changed,
        upload: %{active_host: active_host}
      })

      assert active_host in [:embedded, :litterbox]
    end

    # Issue 2537 — a pairing offered to the account's other devices is pushed
    # once, when it opens, and PubSub does not replay: a device that logs in
    # while it lives (the usual order: "add a device" on the phone, then the
    # login on the PC) reads it from this snapshot, the same payload the live
    # push carries.
    test "after-join snapshot: pushes the account's live pairing offer" do
      user_name = "pairoffer-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)
      curve = Base.encode64(:crypto.strong_rand_bytes(32), padding: false)
      {:ok, r} = Grappa.E2ePairing.open({:user, user.id}, user_name, session_fixture(user).id, curve)
      expires_at = DateTime.to_iso8601(r.expires_at)
      rendezvous_id = r.id

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user_name), %{})

      assert_push("event", %{
        kind: :e2e_pairing_offered,
        rendezvous_id: ^rendezvous_id,
        curve: ^curve,
        expires_at: ^expires_at
      })
    end

    test "after-join snapshot: no pairing offer without a live one" do
      user_name = "nopairoffer-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)
      {:ok, _} = Grappa.E2ePairing.open({:user, user.id}, user_name, session_fixture(user).id, nil)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user_name), %{})

      assert_push("event", %{kind: :server_settings_changed})
      refute_push("event", %{kind: :e2e_pairing_offered}, 100)
    end

    test "after-join snapshot: query_windows_list payload is JSON-serializable (regression)" do
      # Regression: the prod bug raised Protocol.UndefinedError for
      # Jason.Encoder on %QueryWindows.Window{} structs because the schema
      # was pushed verbatim. The fix renders to plain maps at the boundary;
      # this test guards by exercising the actual JSON encoder path.
      user_name = "qwjson-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)
      {:ok, network} = Networks.find_or_create_network(%{slug: "qwjsonnet-#{System.unique_integer([:positive])}"})
      {:ok, _} = QueryWindows.open({:user, user.id}, network.id, "bob", user_name)

      topic = Topic.user(user_name)

      {:ok, _, _} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :query_windows_list, windows: windows} = payload)
      # Push through Jason — Window schema would raise Protocol.UndefinedError.
      assert {:ok, json} = Jason.encode(payload)
      assert is_binary(json)
      assert json =~ "bob"
      # Each rendered window is a map with the three published fields.
      [first | _] = windows |> Map.values() |> List.flatten()
      assert %{network_id: _, target_nick: "bob", opened_at: opened_at} = first
      assert is_binary(opened_at)
    end
  end

  describe "join authz — cross-user topics are forbidden" do
    test "user-level topic of a different user returns forbidden" do
      assert {:error, %{error: "forbidden"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join(Topic.user("alice"), %{})
    end

    test "network-level topic of a different user returns forbidden" do
      assert {:error, %{error: "forbidden"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join(Topic.network("alice", "azzurra"), %{})
    end

    test "channel-level topic of a different user returns forbidden" do
      assert {:error, %{error: "forbidden"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join(Topic.channel("alice", "azzurra", "#sniffo"), %{})
    end

    # A rejected join must not do work on behalf of the topic's user. The
    # channel-segment fold resolves the topic's subject + network and asks
    # THAT subject's `Session.Server` for its CASEMAPPING; `authorize/2`
    # reads only `Topic.user_of/1`, which the fold never touches, so the
    # authz decision is available before any of it. This test pins the
    # ordering: a stand-in registered under the victim's session key must
    # see no request at all.
    test "a forbidden channel join never calls the topic owner's session" do
      victim = user_fixture(name: "victim-#{System.unique_integer([:positive])}")

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "victimnet-#{System.unique_integer([:positive])}"})

      test_pid = self()
      key = Session.registry_key({:user, victim.id}, network.id)

      spy =
        spawn(fn ->
          {:ok, _} = Registry.register(Grappa.SessionRegistry, key, nil)
          send(test_pid, :spy_registered)

          receive do
            {:"$gen_call", from, request} ->
              send(test_pid, {:session_called, request})
              GenServer.reply(from, :ascii)
          end

          receive do: (:stop -> :ok)
        end)

      on_exit(fn -> Process.exit(spy, :kill) end)
      assert_receive :spy_registered

      assert {:error, %{error: "forbidden"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join(Topic.channel(victim.name, network.slug, "#sniffo"), %{})

      refute_receive {:session_called, _}, 100
    end
  end

  # ---------------------------------------------------------------------------
  # S5.3 — inbound ops events
  # ---------------------------------------------------------------------------
  #
  # Each test joins the user-level topic (simplest join shape), pushes an
  # event, and verifies:
  #   - The reply to the push is `:ok`.
  #   - The correct IRC line was emitted to the fake upstream.
  #
  # The channel-level join would also work but requires more setup; user-level
  # is sufficient to exercise the handle_in dispatch path.

  describe "S5.3 — ops verbs: inbound channel events" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")
      topic = Topic.user(user.name)

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      %{irc_server: irc_server, socket: socket, user: user, network: network}
    end

    test "op: sends MODE #chan +ooo upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "op", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice", "bob", "carol"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "MODE #snap +ooo"), 1_000)
    end

    test "deop: sends MODE #chan -ooo upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "deop", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice", "bob", "carol"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "MODE #snap -ooo"), 1_000)
    end

    test "voice: sends MODE #chan +v upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "voice", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "MODE #snap +v"), 1_000)
    end

    test "devoice: sends MODE #chan -v upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "devoice", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "MODE #snap -v"), 1_000)
    end

    test "kick: sends KICK #chan nick :reason upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "kick", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "alice",
          "reason" => "bye"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "KICK #snap alice :bye\r\n"), 1_000)
    end

    test "ban: sends MODE #chan +b with explicit mask", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "ban", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mask" => "*!*@evil.com"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE #snap +b *!*@evil.com\r\n"), 1_000)
    end

    test "unban: sends MODE #chan -b <mask> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "unban", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mask" => "*!*@evil.com"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE #snap -b *!*@evil.com\r\n"), 1_000)
    end

    test "invite: sends INVITE nick #chan upstream (nick first)", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "invite", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "alice"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "INVITE alice #snap\r\n"), 1_000)
    end

    test "banlist: sends MODE #chan b (query form, no sign)", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "banlist", %{
          "network_id" => network.id,
          "channel" => "#snap"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE #snap b\r\n"), 1_000)
    end

    # #1251 — the `mode` field is OPTIONAL and additive: absent means `b`
    # (asserted above, the pre-#1251 client's frame), present means that
    # letter. `e` is in the pre-005 default type-A seed, so this session
    # accepts it without a 005.
    test "banlist: an explicit mode queries THAT list, not the ban list", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "banlist", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mode" => "e"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE #snap e\r\n"), 1_000)
    end

    # #1251 — SHAPE gate at the web edge: a mode value that is not one ASCII
    # letter is refused before it can forge MODE arguments upstream.
    test "banlist: a multi-token mode is rejected with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "banlist", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mode" => "b *!*@forged"
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # #386 — resolve_userhost: on-demand per-nick userhost lookup, the surgical
    # host source the /kb + BanlistModal mask builder consume (cic has no
    # per-member host client-side). Read-only query over Session.lookup_userhost/3.
    test "resolve_userhost: cache hit returns {:ok, %{user, host}}", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      # A peer JOINs with a full nick!user@host prefix → userhost_cache populated.
      IRCServer.feed(irc_server, ":bob!bob_u@bob.host JOIN :#snap\r\n")
      flush_server(irc_server)

      ref =
        push(socket, "resolve_userhost", %{
          "network_id" => network.id,
          "nick" => "bob"
        })

      assert_reply(ref, :ok, %{user: "bob_u", host: "bob.host"})
    end

    test "resolve_userhost: cache miss returns {:error, not_cached} (fail-closed)", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "resolve_userhost", %{
          "network_id" => network.id,
          "nick" => "ghost"
        })

      assert_reply(ref, :error, %{error: "not_cached"})
    end

    test "resolve_userhost: unknown network_id returns {:error, no_session}", %{socket: socket} do
      ref =
        push(socket, "resolve_userhost", %{
          "network_id" => 999_999,
          "nick" => "bob"
        })

      assert_reply(ref, :error, %{error: "no_session"})
    end

    test "umode: sends MODE own_nick <modes> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "umode", %{
          "network_id" => network.id,
          "modes" => "+i"
        })

      assert_reply(ref, :ok)
      # grappa-snap is the nick used in setup
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE grappa-snap +i\r\n"), 1_000)
    end

    test "mode: sends raw verbatim MODE line, no chunking", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "mode", %{
          "network_id" => network.id,
          "target" => "#snap",
          "modes" => "+o-v",
          "params" => ["alice", "bob"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MODE #snap +o-v alice bob\r\n"), 1_000)
    end

    test "op: unknown network_id returns {:error, network_not_found}", %{socket: socket} do
      ref =
        push(socket, "op", %{
          "network_id" => 999_999,
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :error, %{error: "no_session"})
    end

    test "op (REV-E HIGH-1): dead Session.Server socket → typed upstream_unavailable reply, Channel survives",
         %{socket: socket, network: network, user: user} do
      # REV-E (H11) widened `Session.send_op/4`'s return shape from
      # `{:error, :no_session}` to include the dead-socket family
      # (`:no_socket | :closed | :invalid_line | :inet.posix()`). Pre-fix
      # the `dispatch_ops_verb/3` `with`/`else` chain had no arm for
      # those — the WITH-chain would have raised `WithClauseError`,
      # crashing the Channel process (same crash class as the original
      # MatchError, different victim).
      #
      # Repro: find the running Session.Server's linked Client pid and
      # nil its socket via `:sys.replace_state`, then fire /op. The
      # Channel's catch-all maps to `upstream_unavailable` and the
      # process stays alive.
      session_pid = Grappa.Session.whereis({:user, user.id}, network.id)
      assert is_pid(session_pid), "session must be live for this regression"

      client_pid = :sys.get_state(session_pid).client
      :sys.replace_state(client_pid, fn cs -> %{cs | socket: nil} end)

      socket_channel_pid = socket.channel_pid

      ref =
        push(socket, "op", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :error, %{error: "upstream_unavailable"})
      assert Process.alive?(socket_channel_pid), "Channel process must survive dead-socket /op"
      assert Process.alive?(session_pid), "Session.Server must survive dead-socket /op"
    end

    # Issue #153 (P0): every state-changing verb is visitor-eligible. A
    # VISITOR socket pushing "op" must NOT short-circuit — it reaches
    # `Session.send_op` and ships MODE upstream on the visitor's OWN
    # session (mirror of the #148 /oper carve-out, now generalized to
    # every verb). Safe because the registry key includes the
    # `{:visitor, id}` subject tag, so the visitor mode-sets only its own
    # upstream IRC link; the ircd is authoritative on channel-op status.
    # Pre-#153 this replied `visitor_not_allowed` via the removed
    # `dispatch_ops_verb`/`check_not_visitor` gate.
    test "op: visitor socket ships MODE upstream (issue #153 — no visitor gate)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "op", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(server, &String.starts_with?(&1, "MODE #snap +o alice"), 1_000)
    end

    test "topic_set: sends TOPIC #chan :text upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "topic_set", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "text" => "new topic text"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "TOPIC #snap :new topic text\r\n"), 1_000)
    end

    test "topic_set: rejects CRLF/NUL in text at the channel boundary", %{
      socket: socket,
      network: network
    } do
      for evil <- ["new\r\nQUIT :pwn", "new\nfoo", "new\rfoo", "new\x00foo"] do
        ref =
          push(socket, "topic_set", %{
            "network_id" => network.id,
            "channel" => "#snap",
            "text" => evil
          })

        assert_reply(ref, :error, %{error: "invalid_line"})
      end
    end

    test "topic_set: rejects malformed channel at the channel boundary", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "topic_set", %{
          "network_id" => network.id,
          "channel" => "#snap\r\nJOIN #pwn",
          "text" => "ok"
        })

      assert_reply(ref, :error, %{error: "invalid_channel"})
    end

    # CP24 bucket E web/S6: tag-by-source regression. Pre-fix the
    # `with`/`else` matched by raw `true`/`false` value so ANY new
    # boolean check above the visitor check would silently flip the
    # error message. These tests pin per-source tag mapping by sending
    # a malformed-AND-visitor payload and asserting the error tag comes
    # from the EARLIER check (channel/line gates), NOT the later one
    # (`visitor_not_allowed`) — proving the `with` short-circuits at
    # the right step and the `else` arm targets the correct source.
    test "topic_set: visitor + invalid_channel returns invalid_channel (earlier source wins)" do
      visitor_name = "visitor:#{Ecto.UUID.generate()}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "topic_set", %{
          "network_id" => 1,
          "channel" => "#snap\r\nQUIT :pwn",
          "text" => "ok"
        })

      assert_reply(ref, :error, %{error: "invalid_channel"})
    end

    # Issue #153: topic_set is visitor-eligible. A VISITOR with a live
    # session ships TOPIC upstream (pre-#153 this replied
    # `visitor_not_allowed` via the removed topic_set_dispatch gate). The
    # "earlier source wins" test above still pins that validate_args
    # runs BEFORE identity resolution — a malformed channel from a
    # visitor is still rejected with `invalid_channel`, not dispatched.
    test "topic_set: visitor socket ships TOPIC upstream (issue #153)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "topic_set", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "text" => "visitor topic"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "TOPIC #snap :visitor topic\r\n"), 1_000)
    end

    test "topic_clear: sends TOPIC #chan : (empty trailing) upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "topic_clear", %{
          "network_id" => network.id,
          "channel" => "#snap"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "TOPIC #snap :\r\n"), 1_000)
    end

    # Bundle C (#20 follow-up) — /oper bridge
    test "oper: sends OPER <name> <password> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "oper", %{
          "network_id" => network.id,
          "name" => "vjt",
          "password" => "s3cret"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "OPER vjt s3cret\r\n"), 1_000)
    end

    # Issue #148 (P0): /oper is visitor-eligible. A VISITOR socket pushing
    # "oper" must NOT short-circuit with `visitor_not_allowed` — it reaches
    # `Session.send_oper` and ships OPER upstream on the visitor's OWN
    # session. Safe because the registry key includes the `{:visitor, id}`
    # subject tag (`Session.registry_key/2`), so the visitor opers
    # only its own upstream IRC link (no shared/pooled session), and the
    # ircd O:line is authoritative on whether the creds are accepted. #153
    # generalized this to EVERY verb — see the sibling "op:/topic_set:/raw:
    # visitor socket ships … upstream" tests.
    test "oper: visitor socket ships OPER upstream (issue #148 — not visitor_not_allowed)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "oper", %{
          "network_id" => network.id,
          "name" => "testoper",
          "password" => "testoperpass"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "OPER testoper testoperpass\r\n"), 1_000)
    end

    test "oper: rejects CRLF in either field at the channel boundary", %{
      socket: socket,
      network: network
    } do
      for evil <- ["bad\r\nKILL", "bad\nfoo", "bad\rfoo", "bad\x00foo"] do
        ref_a =
          push(socket, "oper", %{
            "network_id" => network.id,
            "name" => evil,
            "password" => "pw"
          })

        assert_reply(ref_a, :error, %{error: "invalid_line"})

        ref_b =
          push(socket, "oper", %{
            "network_id" => network.id,
            "name" => "vjt",
            "password" => evil
          })

        assert_reply(ref_b, :error, %{error: "invalid_line"})
      end
    end

    # Bundle C (#20 follow-up) — stricter `:oper_token` validator
    # rejects empty fields and embedded whitespace at the channel
    # boundary (defense-in-depth — Session.send_oper also gates, but
    # this catches malformed pushes before they hop the GenServer).
    test "oper: rejects empty name or password at the channel boundary", %{
      socket: socket,
      network: network
    } do
      for {name, pw} <- [{"", "pw"}, {"vjt", ""}, {"", ""}] do
        ref =
          push(socket, "oper", %{
            "network_id" => network.id,
            "name" => name,
            "password" => pw
          })

        assert_reply(ref, :error, %{error: "invalid_line"})
      end
    end

    test "oper: rejects whitespace in name or password at the channel boundary", %{
      socket: socket,
      network: network
    } do
      for {name, pw} <- [
            {"vjt extra", "pw"},
            {"vjt", "pw with spaces"},
            {"vjt\textra", "pw"}
          ] do
        ref =
          push(socket, "oper", %{
            "network_id" => network.id,
            "name" => name,
            "password" => pw
          })

        assert_reply(ref, :error, %{error: "invalid_line"})
      end
    end

    # Bundle C (#20 follow-up) — /quote bridge
    test "raw: ships the line verbatim with trailing CRLF", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "raw", %{
          "network_id" => network.id,
          "line" => "PING :foo.bar"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "PING :foo.bar\r\n"), 1_000)
    end

    test "raw: rejects embedded CRLF (no frame-smuggling)", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "raw", %{
          "network_id" => network.id,
          "line" => "PING\r\nQUIT :pwn"
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # Issue #153: /quote (the raw escape hatch) is visitor-eligible. A
    # VISITOR ships the raw line verbatim upstream — the ircd/services are
    # the authority on what the line is allowed to do; the bouncer keeps
    # only the CRLF/NUL frame-safety gate (asserted by the sibling
    # "raw: rejects embedded CRLF" test, which still holds for visitors
    # since validate_args runs before identity resolution).
    test "raw: visitor socket ships the line verbatim upstream (issue #153)" do
      {server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(server, 1_000)
      IRCServer.feed(server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "raw", %{
          "network_id" => network.id,
          "line" => "PING :visitor-raw-153"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(server, &(&1 == "PING :visitor-raw-153\r\n"), 1_000)
    end

    # CP22 cluster B (channel-client-polish #14) — /who bridge: cic pushes
    # `"who"` with %{network_id, channel}; channel relays to
    # Session.send_who/3, which primes who_pending + emits WHO upstream.
    # Smoke-tests the dispatch plumbing (the bundle / persist / broadcast
    # paths are covered by Session.Server end-to-end tests).
    test "who: sends WHO #chan upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "who", %{
          "network_id" => network.id,
          "channel" => "#snap"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHO #snap\r\n"), 1_000)
    end

    # #221 — /who <mask> bridge: a host/nick mask is a legitimate WHO target
    # (RFC 2812 §3.6.1), NOT just a channel. Pre-#221 the channel handler
    # validated `:channel`, so a mask bounced with invalid_channel and never
    # reached upstream. Now validated as `:who_target` (single wire token).
    test "who: sends WHO <mask> upstream for a host mask", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "who", %{
          "network_id" => network.id,
          "channel" => "*!*@*.libera.chat"
        })

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(irc_server, &(&1 == "WHO *!*@*.libera.chat\r\n"), 1_000)
    end

    # #540 A1/A2 — extended WHO flag args forward verbatim, NOT folded as a
    # channel. cic sends the full argument string (`+S HelloWorld`) in the
    # `channel` slot; the server must (1) accept the space (multi-token WHO),
    # and (2) NOT run it through canonical_target/1 — folding the `+`-sigil
    # token would lowercase the away-message/server arg (`+s helloworld`),
    # corrupting a case-sensitive value. The raw args reach upstream.
    test "who: forwards extended flag args upstream, case-preserved (#540 A1/A2)", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "who", %{
          "network_id" => network.id,
          "channel" => "+A HelloWorld"
        })

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(irc_server, &(&1 == "WHO +A HelloWorld\r\n"), 1_000)
    end

    test "who: rejects a CRLF-injecting target with invalid_mask (#540)", %{
      socket: socket,
      network: network
    } do
      # A space is a legit WHO arg separator now (#540); the injection vector
      # that still MUST bounce is CRLF (a spliced follow-up command).
      ref =
        push(socket, "who", %{
          "network_id" => network.id,
          "channel" => "#chan\r\nQUIT"
        })

      assert_reply(ref, :error, %{error: "invalid_mask"})
    end

    # CP22 cluster B (channel-client-polish #14) — /names bridge: cic
    # pushes `"names"` with %{network_id, channel}; channel relays to
    # Session.send_names/3, which primes names_pending + emits NAMES
    # upstream. Smoke-tests the dispatch plumbing (the fold + drain +
    # persist paths are covered by Session.Server end-to-end tests).
    test "names: sends NAMES #chan upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "names", %{
          "network_id" => network.id,
          "channel" => "#snap"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "NAMES #snap\r\n"), 1_000)
    end

    # #127 — /info, /version, /motd bridges: cic pushes the bare verb with
    # %{network_id}; the channel relays to Session.send_{info,version,motd}/2
    # which primes the matching accumulator + emits the command upstream.
    # Smoke-tests the dispatch plumbing (the drain + broadcast paths are
    # covered by the EventRouter #127 tests).
    test "info: sends INFO upstream", %{irc_server: irc_server, socket: socket, network: network} do
      ref = push(socket, "info", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "INFO\r\n"), 1_000)
    end

    test "version: sends VERSION upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "version", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "VERSION\r\n"), 1_000)
    end

    test "motd: sends MOTD upstream", %{irc_server: irc_server, socket: socket, network: network} do
      ref = push(socket, "motd", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "MOTD\r\n"), 1_000)
    end

    # #374 — /motd <target> threads the target server through to the wire so
    # upstream returns THAT server's MOTD (or a 402), not the current one.
    test "motd: with target sends MOTD <target> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "motd", %{"network_id" => network.id, "target" => "void.azzurra.chat"})

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(irc_server, &(&1 == "MOTD void.azzurra.chat\r\n"), 1_000)
    end

    # #374 — an injection-shaped target is rejected at the channel boundary
    # (safe_oper_token? via validate_args(server:)) before it reaches the wire.
    test "motd: rejects an injection target with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "motd", %{"network_id" => network.id, "target" => "srv\r\nQUIT"})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # #992 — /admin [<target>] bridge. Same door and same shared
    # single-wire-token validator as /motd: bahamut hands both arguments to
    # the same `hunt_server`, so one validator covers both and the injection
    # case must die here, not on the wire.
    test "admin: sends bare ADMIN upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "admin", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "ADMIN\r\n"), 1_000)
    end

    test "admin: with target sends ADMIN <target> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "admin", %{"network_id" => network.id, "target" => "void.azzurra.chat"})

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(irc_server, &(&1 == "ADMIN void.azzurra.chat\r\n"), 1_000)
    end

    # An injection-shaped target must never reach the wire. NOTE what this
    # test does and does not prove: BOTH the channel door and
    # Client.send_admin/2 gate on safe_oper_token?, and they produce the
    # SAME observable, so neutralising the door alone still leaves this
    # green (measured — the mutant survived). It pins the OUTCOME, which is
    # the thing that matters; the door itself is pinned by the next test.
    test "admin: rejects an injection target with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "admin", %{"network_id" => network.id, "target" => "srv\r\nQUIT"})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # This one DOES discriminate the layers. A non-binary target is rejected
    # by `validate_server_target/1`'s catch-all clause at the channel
    # boundary; nothing downstream would answer `invalid_line` for it —
    # `Session.send_admin/3`'s guard requires a binary or nil, so without the
    # door the call would raise instead of replying. So a green here is
    # evidence the door ran, not merely that the wire stayed clean.
    test "admin: rejects a non-binary target at the channel boundary", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "admin", %{"network_id" => network.id, "target" => 42})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # #238 — /links bridge: cic pushes the bare verb (or with a mask) with
    # %{network_id}; the channel relays to Session.send_links/3 which primes
    # links_pending + emits LINKS upstream. Smoke-tests dispatch plumbing;
    # the 364/365 fold + broadcast are covered by the EventRouter #238 tests.
    test "links: sends bare LINKS upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "links", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "LINKS\r\n"), 1_000)
    end

    test "links: with mask sends LINKS <mask> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "links", %{"network_id" => network.id, "mask" => "*.azzurra.org"})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "LINKS *.azzurra.org\r\n"), 1_000)
    end

    # An injection-shaped mask is rejected at the channel boundary
    # (safe_oper_token? via validate_args(server:)) before it reaches the wire.
    test "links: rejects an injection mask with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "links", %{"network_id" => network.id, "mask" => "x\r\nQUIT"})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # #571 — /lusers bridge: cic pushes the bare verb (or with a mask/server)
    # with %{network_id}; the channel relays to Session.send_lusers/4 which
    # emits LUSERS upstream. Pre-#571 the handler pattern-matched only
    # network_id and dropped mask/server, so an oper could never reach
    # bahamut's forced live recount. Smoke-tests dispatch plumbing; the
    # 251..266 fold + broadcast are covered by the server_test P-0d test.
    test "lusers: sends bare LUSERS upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "lusers", %{"network_id" => network.id})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "LUSERS\r\n"), 1_000)
    end

    test "lusers: with a mask sends LUSERS <mask> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "lusers", %{"network_id" => network.id, "mask" => "*.azzurra.org"})

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "LUSERS *.azzurra.org\r\n"), 1_000)
    end

    test "lusers: with mask + server sends LUSERS <mask> <server> upstream", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "lusers", %{
          "network_id" => network.id,
          "mask" => "*.azzurra.org",
          "server" => "void.azzurra.chat"
        })

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(
          irc_server,
          &(&1 == "LUSERS *.azzurra.org void.azzurra.chat\r\n"),
          1_000
        )
    end

    # An injection-shaped mask/server is rejected at the channel boundary
    # (safe_oper_token? via validate_args(server:)) before it reaches the wire.
    test "lusers: rejects an injection mask with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "lusers", %{"network_id" => network.id, "mask" => "x\r\nQUIT"})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # A server without a mask cannot be framed positionally (RFC 2812 §3.4.2)
    # — rejected at the boundary rather than silently dropped.
    test "lusers: rejects a server without a mask with invalid_line", %{
      socket: socket,
      network: network
    } do
      ref = push(socket, "lusers", %{"network_id" => network.id, "server" => "void.azzurra.chat"})

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    # #513b — a 2nd /links while the 1st is still in flight is REFUSED (not
    # clobbered) so the 1st bundle survives; the channel MUST surface the
    # typed `links_in_flight` token (→ cic "network map already loading"),
    # never the catch-all upstream_unavailable. The fake IRC server feeds no
    # 365, so links_pending stays primed with a fresh requested_at and the 2nd
    # push lands inside @links_stale_ms.
    test "links: a 2nd request in flight is refused with links_in_flight", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref1 = push(socket, "links", %{"network_id" => network.id})
      assert_reply(ref1, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "LINKS\r\n"), 1_000)

      ref2 = push(socket, "links", %{"network_id" => network.id})
      assert_reply(ref2, :error, %{error: "links_in_flight"})
    end

    test "whois (REV-F H10): dead Session.Server socket → typed upstream_unavailable reply, Channel survives",
         %{socket: socket, network: network, user: user} do
      # REV-F (H10): `dispatch_subject_verb/3` (sister of `dispatch_ops_verb/3`)
      # was missing the catch-all `{:error, reason}` arm REV-E HIGH-1 added
      # to its sibling. `Session.send_whois/4` (and other subject-verb
      # facades — `send_who`, `send_names`, `send_banlist`) post-U-cluster
      # CAN return `Session.send_transport_error/0` shapes (`:no_socket
      # | :closed | :inet.posix()`) when the underlying client socket is
      # dead. Pre-REV-F those crashed the Channel pid with
      # `WithClauseError` — same crash class as REV-E HIGH-1 relocated
      # to the sibling helper.
      #
      # Repro mirrors the REV-E HIGH-1 test exactly (line 959), only
      # the verb differs (whois vs op) to exercise the subject-verb
      # path instead of ops-verb.
      session_pid = Grappa.Session.whereis({:user, user.id}, network.id)
      assert is_pid(session_pid), "session must be live for this regression"

      client_pid = :sys.get_state(session_pid).client
      :sys.replace_state(client_pid, fn cs -> %{cs | socket: nil} end)

      socket_channel_pid = socket.channel_pid

      ref =
        push(socket, "whois", %{
          "network_id" => network.id,
          "nick" => "alice"
        })

      assert_reply(ref, :error, %{error: "upstream_unavailable"})
      assert Process.alive?(socket_channel_pid), "Channel process must survive dead-socket /whois"
      assert Process.alive?(session_pid), "Session.Server must survive dead-socket /whois"
    end
  end

  # C3 (CRITICAL — 2026-05-12 codebase review): WHOIS is a read-only verb
  # carved out of the visitor-rejection rule (see `dispatch_subject_verb/2`
  # contract in grappa_channel.ex). Visitor sockets pushing `"whois"` MUST
  # reach `Session.send_whois({:visitor, _}, ...)` instead of bouncing on
  # `visitor_not_allowed`. Pre-fix the implementation routed through
  # `dispatch_ops_verb/2` despite the comment flagging the bug, so the
  # visitor reply was `visitor_not_allowed` for every WHOIS — these tests
  # pin the post-fix behaviour and would have caught the original
  # asymmetry.
  # issue 2728 — the session's `{:error, :not_registered}` must reach the
  # client as itself through both channel doors that map session errors: the
  # topic door (whose catch-all would call it `persist_failed`) and
  # `dispatch_subject_verb/3` (whose catch-all would call it
  # `upstream_unavailable`). The session is up with its socket connected,
  # and no 001 has arrived: `passthrough_handler` never sends one.
  describe "a gated verb before 001 replies not_registered" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user.name), %{})

      %{socket: socket, network: network}
    end

    test "topic_set, through the topic door", %{socket: socket, network: network} do
      ref = push(socket, "topic_set", %{"network_id" => network.id, "channel" => "#snap", "text" => "early"})

      assert_reply(ref, :error, %{error: "not_registered"})
    end

    test "whois, through dispatch_subject_verb/3", %{socket: socket, network: network} do
      ref = push(socket, "whois", %{"network_id" => network.id, "nick" => "alice"})

      assert_reply(ref, :error, %{error: "not_registered"})
    end
  end

  describe "C3 — visitor WHOIS dispatch carve-out" do
    test "visitor socket: whois with live session sends WHOIS upstream" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "whois", %{
          "network_id" => network.id,
          "nick" => "alice"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHOIS alice\r\n"), 1_000)
    end

    # #198 — two-arg `/whois <server> <nick>` (RFC 2812 §3.6.2 target-server
    # routing). When the push carries a non-null "server" field, the bouncer
    # emits `WHOIS <server> <nick>` upstream so the query is answered by that
    # server; single-arg behaviour is byte-identical when "server" is absent.
    test "visitor socket: whois with server emits WHOIS <server> <nick> upstream (#198)" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "whois", %{
          "network_id" => network.id,
          "nick" => "alice",
          "server" => "irc.example.org"
        })

      assert_reply(ref, :ok)

      {:ok, _} =
        IRCServer.wait_for_line(irc_server, &(&1 == "WHOIS irc.example.org alice\r\n"), 1_000)
    end

    test "visitor socket: whois without session returns no_session (NOT visitor_not_allowed)" do
      # No `setup_visitor_and_network_with_session/1` here — the visitor
      # exists but has no live `Session.Server`. The fix MUST surface
      # `no_session` from `Session.send_whois/4` rather than short-circuit
      # on the visitor gate the way the pre-fix `dispatch_ops_verb/2` did.
      slug = "snap-visitor-noses-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "whois", %{
          "network_id" => network.id,
          "nick" => "alice"
        })

      assert_reply(ref, :error, %{error: "no_session"})
    end

    test "visitor socket: whois with malformed nick returns invalid_nick" do
      # Belt-and-braces — bucket E web/S7 added `Identifier.wire_nick?`
      # gate at the channel inbound boundary. Pin that visitors hit the
      # same rejection users do (defense in depth — gate fires BEFORE
      # `Session.send_whois/4` is called).
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "whois", %{
          "network_id" => network.id,
          "nick" => "bad\r\nQUIT"
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    # #606 — the query rail tags its auto-fetch `"source" => "rail"`. The
    # channel boundary (`normalize_whois_origin/1`) maps that to `:rail`,
    # which rides the accumulator and re-emerges on the broadcast bundle so
    # cic routes it to the per-nick rail cache instead of the /whois card.
    # An absent/unknown token normalizes to :user (covered by the tests
    # above, which never send "source").
    test "whois with source: rail marks the broadcast bundle source: :rail" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "whois", %{
          "network_id" => network.id,
          "nick" => "alice",
          "source" => "rail"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHOIS alice\r\n"), 1_000)

      IRCServer.feed(irc_server, ":irc.test.org 311 #{visitor_nick(visitor)} alice u h * :Alice\r\n")
      IRCServer.feed(irc_server, ":irc.test.org 318 #{visitor_nick(visitor)} alice :End\r\n")

      assert_push("event", %{kind: :whois_bundle, target: "alice", source: :rail})
    end
  end

  # Issue 2597 — a WHOIS bundle names where the grappa user holding the nick
  # connects from when the asking client speaks for a grappa admin with a
  # full web session: the admin console's own predicate
  # (`AdminChannel.admin_socket?/1`), read at this door and carried to the
  # session with the request. The session's umode half of the gate, and the
  # lookup itself, are `Grappa.Session.WhoisClientIpTest`'s.
  #
  # The target here is the asker's own nick: the one grappa holder this
  # fixture has. No socket of it is in `WSPresence` (a fixture socket is no
  # transport), so an entitled answer is `[]` beside the newest login's
  # address — non-null either way, which is what tells the doors apart.
  # `server` picks the door's clause: `nil` is `/whois <nick>`, a server name
  # is `/whois <server> <nick>` (#198); each reads the flag on its own.
  defp whois_self(irc_server, user, network, assigns, server) do
    {:ok, _, socket} =
      user.name
      |> build_socket(subject: {:user, user.id}, assigns: assigns)
      |> subscribe_and_join(Topic.user(user.name), %{})

    {params, line} =
      case server do
        nil -> {%{}, "WHOIS grappa-snap\r\n"}
        server -> {%{"server" => server}, "WHOIS #{server} grappa-snap\r\n"}
      end

    ref = push(socket, "whois", Map.merge(%{"network_id" => network.id, "nick" => "grappa-snap"}, params))
    assert_reply(ref, :ok)
    {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == line), 1_000)

    IRCServer.feed(irc_server, ":irc.test.org 311 grappa-snap grappa-snap u h * :Snap\r\n")
    IRCServer.feed(irc_server, ":irc.test.org 318 grappa-snap grappa-snap :End of /WHOIS list.\r\n")

    assert_push("event", %{kind: :whois_bundle, target: "grappa-snap"} = bundle)
    bundle
  end

  describe "issue 2597 — the client addresses follow the asker's admin-ness" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")
      {:ok, _} = Accounts.create_session({:user, user.id}, "198.51.100.7", "ua", [])

      %{irc_server: irc_server, user: user, network: network}
    end

    test "an admin's web socket gets the addresses", %{irc_server: irc_server, user: user, network: network} do
      bundle = whois_self(irc_server, user, network, %{is_admin: true, current_session_kind: :web}, nil)

      assert bundle.grappa_client_ips == []
      assert bundle.grappa_client_last_known_ip == "198.51.100.7"
    end

    test "a non-admin's socket gets null for both", %{irc_server: irc_server, user: user, network: network} do
      bundle = whois_self(irc_server, user, network, %{is_admin: false, current_session_kind: :web}, nil)

      assert bundle.grappa_client_ips == nil
      assert bundle.grappa_client_last_known_ip == nil
    end

    # #1196 — a per-client token an admin minted is a scoped credential, and
    # this door refuses it exactly as the console's join does.
    test "an admin's per-client token gets null for both", %{irc_server: irc_server, user: user, network: network} do
      bundle = whois_self(irc_server, user, network, %{is_admin: true, current_session_kind: :client}, nil)

      assert bundle.grappa_client_ips == nil
      assert bundle.grappa_client_last_known_ip == nil
    end

    test "an admin's web socket asking /whois <server> <nick> gets the addresses",
         %{irc_server: irc_server, user: user, network: network} do
      bundle = whois_self(irc_server, user, network, %{is_admin: true, current_session_kind: :web}, "irc.test.org")

      assert bundle.grappa_client_ips == []
      assert bundle.grappa_client_last_known_ip == "198.51.100.7"
    end

    test "a non-admin's socket asking /whois <server> <nick> gets null for both",
         %{irc_server: irc_server, user: user, network: network} do
      bundle = whois_self(irc_server, user, network, %{is_admin: false, current_session_kind: :web}, "irc.test.org")

      assert bundle.grappa_client_ips == nil
      assert bundle.grappa_client_last_known_ip == nil
    end
  end

  # Issue #62: `/away` returned a bare "Send failed" for visitors because
  # the channel `handle_in("away", ...)` arms short-circuited every visitor
  # subject with `visitor_no_away`. The rationale ("the facade only routes
  # to user sessions") was factually wrong — each visitor owns a private,
  # isolated `Session.Server` + upstream IRC connection, and
  # `Session.set_explicit_away/3,4` already accepts `t:Session.subject/0`.
  # Explicit `/away` is a per-connection user action (distinct from the
  # WSPresence-driven auto-away that genuinely stays user-only). These tests
  # mirror the C3 WHOIS carve-out: subject-aware dispatch so visitors hit
  # the same `Session.set_explicit_away/unset_explicit_away` path users do.
  describe "S3.4 — /away explicit away dispatch (user + visitor, issue #62)" do
    test "user socket: away set sends AWAY :reason upstream and returns :ok" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")
      topic = Topic.user(user.name)

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(socket, "away", %{
          "action" => "set",
          "network" => network.slug,
          "reason" => "brb"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "AWAY :brb\r\n"), 1_000)
    end

    test "visitor socket: away set with live session sends AWAY :reason upstream" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "away", %{
          "action" => "set",
          "network" => network.slug,
          "reason" => "gone-fishing"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "AWAY :gone-fishing\r\n"), 1_000)
    end

    test "visitor socket: away unset after set issues bare AWAY upstream" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      set_ref =
        push(visitor_socket, "away", %{
          "action" => "set",
          "network" => network.slug,
          "reason" => "afk"
        })

      assert_reply(set_ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &String.starts_with?(&1, "AWAY :afk"), 1_000)

      unset_ref =
        push(visitor_socket, "away", %{
          "action" => "unset",
          "network" => network.slug
        })

      assert_reply(unset_ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "AWAY\r\n"), 1_000)
    end

    test "visitor socket: away set without live session returns no_session (NOT visitor_no_away)" do
      # The gate is gone; a visitor without a live `Session.Server` must now
      # surface the SAME real reason a user does — `no_session` from the
      # facade — never the dropped `visitor_no_away` short-circuit.
      slug = "snap-visitor-away-noses-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "away", %{
          "action" => "set",
          "network" => network.slug,
          "reason" => "brb"
        })

      assert_reply(ref, :error, %{error: "no_session"})
    end
  end

  # Issue #31: visitors could not `/invite` — the channel
  # `handle_in("invite", ...)` arm routed through `dispatch_ops_verb/2`,
  # which short-circuits every visitor subject with `visitor_not_allowed`
  # before the verb dispatches. INVITE is a write verb, but visitors are
  # entitled to issue it: each visitor owns a private, isolated
  # `Session.Server` + upstream IRC connection, `Session.send_invite/4`
  # already accepts `t:Session.subject/0`, and the upstream IRC server is
  # the real authority on whether the invite is permitted (must be on the
  # channel; must be an op for +i). Mirrors the #62 `/away` + C3 WHOIS
  # carve-outs: subject-aware dispatch so visitors hit the same
  # `Session.send_invite/4` path users do.
  describe "issue #31 — visitor /invite dispatch carve-out" do
    test "visitor socket: invite with live session sends INVITE nick #chan upstream" do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "invite", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "alice"
        })

      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "INVITE alice #snap\r\n"), 1_000)
    end

    test "visitor socket: invite without session returns no_session (NOT visitor_not_allowed)" do
      # The visitor exists but has no live `Session.Server`. The fix MUST
      # surface `no_session` from `Session.send_invite/4`, never the
      # pre-fix `dispatch_ops_verb/2` `visitor_not_allowed` short-circuit.
      slug = "snap-visitor-inv-noses-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "invite", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "alice"
        })

      assert_reply(ref, :error, %{error: "no_session"})
    end

    test "visitor socket: invite with malformed nick returns invalid_nick" do
      # Defense in depth — the inbound `Identifier.wire_nick?` gate fires
      # BEFORE `Session.send_invite/4`, so visitors hit the same rejection
      # users do (mirror of the C3 WHOIS malformed-nick test).
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {visitor, network} = setup_visitor_and_network_with_session(port)
      :ok = IRCServer.await_handshake(irc_server, 1_000)
      IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
      flush_server(irc_server)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      ref =
        push(visitor_socket, "invite", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "bad\r\nQUIT"
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end
  end

  # CP24 cluster post-cr-review bucket B reviewer add-on: read-only
  # ops verbs (`who`, `names`, `banlist`) were still routing through
  # `dispatch_ops_verb/2` post-bucket-A — visitors got `visitor_not_allowed`
  # despite the same spec-#2 carve-out logic that drove C3 (read-only
  # verbs broadcast on the visitor's own subject_label topic, so visitors
  # ARE entitled to issue them). These tests mirror the C3 WHOIS trio
  # for each verb: live-session ↔ upstream wire, no-session → `no_session`,
  # malformed channel → `invalid_line`.
  describe "bucket B reviewer add-on — visitor read-only verb carve-out (who/names/banlist)" do
    for {verb, wire_prefix} <- [
          {"who", "WHO "},
          {"names", "NAMES "},
          {"banlist", "MODE "}
        ] do
      @verb verb
      @wire_prefix wire_prefix

      test "visitor socket: #{@verb} with live session sends upstream line" do
        {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
        {visitor, network} = setup_visitor_and_network_with_session(port)
        :ok = IRCServer.await_handshake(irc_server, 1_000)
        IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
        flush_server(irc_server)

        visitor_name = "visitor:#{visitor.id}"
        topic = Topic.user(visitor_name)

        {:ok, _, visitor_socket} =
          visitor_name
          |> build_socket()
          |> subscribe_and_join(topic, %{})

        ref =
          push(visitor_socket, @verb, %{
            "network_id" => network.id,
            "channel" => "#test"
          })

        assert_reply(ref, :ok)

        {:ok, _} =
          IRCServer.wait_for_line(
            irc_server,
            &String.starts_with?(&1, @wire_prefix <> "#test"),
            1_000
          )
      end

      test "visitor socket: #{@verb} without session returns no_session" do
        # Slug constrained to 32 chars (Identifier.valid_network_slug?/1).
        # Use first 3 chars of verb + random suffix to fit comfortably.
        slug =
          "snv-#{String.slice(@verb, 0..2)}-#{System.unique_integer([:positive])}"

        {:ok, network} = Networks.find_or_create_network(%{slug: slug})
        visitor = visitor_fixture(network_slug: slug)

        visitor_name = "visitor:#{visitor.id}"
        topic = Topic.user(visitor_name)

        {:ok, _, visitor_socket} =
          visitor_name
          |> build_socket()
          |> subscribe_and_join(topic, %{})

        ref =
          push(visitor_socket, @verb, %{
            "network_id" => network.id,
            "channel" => "#test"
          })

        assert_reply(ref, :error, %{error: "no_session"})
      end

      test "visitor socket: #{@verb} with malformed channel returns a validation error" do
        {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
        {visitor, network} = setup_visitor_and_network_with_session(port)
        :ok = IRCServer.await_handshake(irc_server, 1_000)
        IRCServer.feed(irc_server, ":irc.test.org 001 #{visitor_nick(visitor)} :Welcome\r\n")
        flush_server(irc_server)

        visitor_name = "visitor:#{visitor.id}"
        topic = Topic.user(visitor_name)

        {:ok, _, visitor_socket} =
          visitor_name
          |> build_socket()
          |> subscribe_and_join(topic, %{})

        ref =
          push(visitor_socket, @verb, %{
            "network_id" => network.id,
            "channel" => "#bad\r\nQUIT"
          })

        # #221 — WHO validates its target as a channel-OR-mask single wire
        # token (`:who_target` → `:invalid_mask`); names/banlist stay
        # channel-only (`:invalid_channel`). The CRLF is rejected either way
        # — the point is the malformed target never reaches upstream.
        expected_error = if @verb == "who", do: "invalid_mask", else: "invalid_channel"
        assert_reply(ref, :error, %{error: ^expected_error})
      end
    end
  end

  # ---------------------------------------------------------------------------
  # #1088 — an informational reply belongs to the connection that asked
  # ---------------------------------------------------------------------------
  #
  # Reported by an operator whose IRC client issued `/who` against their own
  # grappa: the WHO modal opened in cicchetto, on a client that had asked for
  # nothing. Every one of these replies rode `Topic.user/1`, which partitions
  # by SUBJECT and has no per-connection dimension, so one question produced a
  # modal on every device of that subject.
  #
  # The oracle is the FAN-OUT ITSELF, observed as a plain `Phoenix.PubSub`
  # subscriber on the user topic — which is structurally what a second device
  # is, since the fan-out reaches other clients precisely by being published
  # there. Two shapes arrive in this one mailbox and they are distinguishable:
  # the joined channel delivers `%Phoenix.Socket.Message{}` (what the asking
  # socket sees), the plain subscription delivers `%Phoenix.Socket.Broadcast{}`
  # (what every other device would have seen).
  #
  # A second REAL socket is deliberately NOT used here:
  # `Phoenix.ChannelTest.socket/3` may only be called from the test process, so
  # a bystander cannot own its own mailbox, and a second socket in THIS process
  # is indistinguishable from the first. The two-real-clients demonstration
  # lives in `cicchetto/e2e/tests/issue1088-addressed-informational-replies.spec.ts`,
  # which drives two browser contexts on one account.
  describe "#1088 — addressed informational replies" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")

      {:ok, _, socket} =
        user.name
        |> build_socket(subject: {:user, user.id})
        |> subscribe_and_join(Topic.user(user.name), %{})

      # The bystander's ear. Subscribed AFTER the join so it cannot swallow the
      # after-join snapshot, and BEFORE any verb is issued so it cannot miss a
      # reply for having arrived late.
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(user.name))

      %{irc_server: irc_server, socket: socket, user: user, network: network}
    end

    test "a /who reply reaches the asking socket and is NOT fanned out", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "who", %{"network_id" => network.id, "channel" => "#snap"})
      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHO #snap\r\n"), 1_000)

      IRCServer.feed(
        irc_server,
        ":irc.test.org 352 grappa-snap #snap alice host irc.test.org alice H :0 Alice\r\n"
      )

      IRCServer.feed(irc_server, ":irc.test.org 315 grappa-snap #snap :End of /WHO list.\r\n")

      # The operator who typed it gets the modal…
      assert_push("event", %{kind: :who_reply, target: "#snap"})

      # …and nothing was published where the other devices are listening. This
      # is the assertion the defect killed: pre-#1088 the same reply arrived
      # here too, on every connection of the account.
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :who_reply}}, 200
    end

    test "a /whois bundle reaches the asking socket and is NOT fanned out", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      ref = push(socket, "whois", %{"network_id" => network.id, "nick" => "alice"})
      assert_reply(ref, :ok)
      {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHOIS alice\r\n"), 1_000)

      IRCServer.feed(irc_server, ":irc.test.org 311 grappa-snap alice user host * :Alice\r\n")
      IRCServer.feed(irc_server, ":irc.test.org 318 grappa-snap alice :End of /WHOIS list.\r\n")

      # #606 survives: the bundle still carries `source: :user`, so the
      # scrollback card and the rail cache stay disjoint on the client that
      # asked. Addressing is a different axis from origin.
      assert_push("event", %{kind: :whois_bundle, target: "alice", source: :user})

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :whois_bundle}}, 200
    end

    # The addressed topic must never be reachable by typing it. It is
    # deliberately absent from `Topic.parse/1`'s grammar, so a client that
    # learned (or guessed) another connection's ref still cannot subscribe to
    # the replies addressed to it.
    test "the per-connection topic is not joinable", %{user: user, socket: socket} do
      assert {:error, %{error: "unknown_topic"}} =
               user.name
               |> build_socket(subject: {:user, user.id})
               |> subscribe_and_join(Topic.socket(user.name, socket.assigns.socket_ref), %{})
    end
  end

  describe "join rejects malformed topics" do
    test "rejects Phase 1 grappa:network: shape (regression check)" do
      # Sub-task 2h removed the Phase 1 `grappa:network:*` channel
      # route from UserSocket. Pin the contract at the router lookup
      # layer (UserSocket.__channel__/1) — that's the actual mechanism
      # rejecting old-shape joins; depending on Phoenix's
      # subscribe_and_join error wording would couple the test to
      # framework internals.
      assert UserSocket.__channel__("grappa:network:azzurra/channel:#sniffo") == nil

      # Sanity check the new shape DOES route to GrappaChannel —
      # otherwise the assertion above is satisfied trivially by
      # everything failing.
      assert {GrappaWeb.GrappaChannel, _} =
               UserSocket.__channel__("grappa:user:vjt/network:azzurra/channel:#sniffo")
    end

    test "rejects malformed network suffix" do
      assert {:error, %{error: "unknown_topic"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join("grappa:user:vjt/network:azzurra/wrong:foo", %{})
    end

    test "rejects empty network slug after network: prefix" do
      assert {:error, %{error: "unknown_topic"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join("grappa:user:vjt/network:", %{})
    end

    test "rejects empty channel name after channel: prefix" do
      assert {:error, %{error: "unknown_topic"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join("grappa:user:vjt/network:azzurra/channel:", %{})
    end

    test "rejects empty user segment" do
      assert {:error, %{error: "unknown_topic"}} =
               "vjt"
               |> build_socket()
               |> subscribe_and_join("grappa:user:", %{})
    end
  end

  # ---------------------------------------------------------------------------
  # C1.2 / C1.4 — open_query_window / close_query_window inbound events
  # ---------------------------------------------------------------------------
  #
  # Verifies that pushing `open_query_window` and `close_query_window`
  # on the user-level channel calls the correct `QueryWindows` context
  # functions and broadcasts the updated `query_windows_list` back to
  # the socket (via PubSub after the DB mutation).

  describe "C1.2/C1.4 — open_query_window / close_query_window" do
    setup do
      user_name = "qw-inbound-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)

      {:ok, network} =
        Networks.find_or_create_network(%{slug: "qw-net-#{System.unique_integer([:positive])}"})

      topic = Topic.user(user_name)

      {:ok, _, socket} =
        user_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      # Flush the after_join query_windows_list snapshot
      assert_push("event", %{kind: :query_windows_list})

      %{socket: socket, user: user, network: network}
    end

    test "open_query_window: opens the DM window and broadcasts updated list", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "open_query_window", %{
          "network_id" => network.id,
          "target_nick" => "alice"
        })

      assert_reply(ref, :ok)
      assert_push("event", %{kind: :query_windows_list, windows: windows})
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      assert "alice" in nicks
    end

    test "open_query_window: idempotent — second open returns ok without duplicating", %{
      socket: socket,
      network: network
    } do
      ref1 =
        push(socket, "open_query_window", %{
          "network_id" => network.id,
          "target_nick" => "bob"
        })

      assert_reply(ref1, :ok)
      assert_push("event", %{kind: :query_windows_list})

      ref2 =
        push(socket, "open_query_window", %{
          "network_id" => network.id,
          "target_nick" => "bob"
        })

      assert_reply(ref2, :ok)
      assert_push("event", %{kind: :query_windows_list, windows: windows})
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      assert Enum.count(nicks, &(&1 == "bob")) == 1
    end

    test "close_query_window: closes the DM window and broadcasts updated list", %{
      socket: socket,
      user: user,
      network: network
    } do
      # Pre-open a window synchronously via the context (not via channel push)
      # to set up state without going through the inbound event path.
      # QueryWindows.open/4 broadcasts query_windows_list — flush it.
      {:ok, _} = QueryWindows.open({:user, user.id}, network.id, "carol", user.name)
      assert_push("event", %{kind: :query_windows_list})

      ref =
        push(socket, "close_query_window", %{
          "network_id" => network.id,
          "target_nick" => "carol"
        })

      assert_reply(ref, :ok)

      # After close, the server broadcasts the updated list (without carol).
      # There may also be a stale broadcast from the open above that hasn't
      # arrived yet. Drain pushes until we find the post-close snapshot.
      windows = drain_for_query_windows_list(3)
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      refute "carol" in nicks
    end

    test "close_query_window: idempotent — closing non-existent window returns ok", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "close_query_window", %{
          "network_id" => network.id,
          "target_nick" => "nobody"
        })

      assert_reply(ref, :ok)
      assert_push("event", %{kind: :query_windows_list})
    end

    # #594 — the WS `close_failed` terminal. A sustained transient SQLITE_BUSY
    # on the window delete must degrade to a clean channel error and leave the
    # socket OPEN — never a raise that tears the connection down. This is one
    # of the two out-of-process terminals the process-dictionary seam can't
    # reach (the handler runs in the channel's own pid), so it is armed via the
    # cross-process ETS seam on `socket.channel_pid`. Pinning it matters
    # because Dialyzer does NOT flag a non-exhaustive `case` — a refactor
    # dropping the `{:error, :db_unavailable}` arm would crash the channel
    # here, unseen, exactly like the `maybe_open_query_window` CaseClauseError.
    test "close_query_window: a sustained DB busy replies close_failed and keeps the socket open", %{
      socket: socket,
      user: user,
      network: network
    } do
      {:ok, _} = QueryWindows.open({:user, user.id}, network.id, "dave", user.name)
      assert_push("event", %{kind: :query_windows_list})

      # Arm the fault against the CHANNEL process — QueryWindows.close/4's
      # BusyRetry.run runs there, so its budget exhausts to :db_unavailable.
      # fire_on: 1 = the very next check: the close is the first (only)
      # BusyRetry.run in the channel pid for this push, so it faults immediately.
      Grappa.Repo.BusyRetry.arm_faults(socket.channel_pid, 10_000, fire_on: 1)
      on_exit(fn -> Grappa.Repo.BusyRetry.disarm_faults(socket.channel_pid) end)

      ref =
        push(socket, "close_query_window", %{
          "network_id" => network.id,
          "target_nick" => "dave"
        })

      # Observable terminal: a typed error reply, NOT a crash — and the
      # channel process is still alive to serve the next push.
      #
      # QueryWindows.close routes the delete through BusyRetry.run, which
      # retries against the test :busy_retry budget (config/test.exs — 300ms)
      # before degrading to {:error, :db_unavailable}. The reply therefore
      # lands at ~300ms, past assert_reply's 100ms default, so wait well past
      # the budget for the deliberately-delayed terminal.
      assert_reply(ref, :error, %{error: "close_failed"}, 2_000)
      assert Process.alive?(socket.channel_pid)
    end

    # V2 — visitor parity: visitors persist DM windows alongside users.
    # Pre-V2 the channel handlers short-circuited `visitor_not_allowed`;
    # V2 lifts the gate so visitor sockets get the same broadcast +
    # persistence path as users. Per-subject XOR FK (V1) means rows
    # land in `query_windows.visitor_id` and CASCADE on TTL expiry.
    test "open_query_window: visitor socket persists window and broadcasts list" do
      slug = "qw-visitor-net-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :query_windows_list})

      ref =
        push(visitor_socket, "open_query_window", %{
          "network_id" => network.id,
          "target_nick" => "alice"
        })

      assert_reply(ref, :ok)
      assert_push("event", %{kind: :query_windows_list, windows: windows})
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      assert "alice" in nicks

      # Belt-and-braces: row landed under visitor_id, NOT user_id.
      stored = QueryWindows.list_for_subject({:visitor, visitor.id})
      stored_nicks = stored |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      assert "alice" in stored_nicks
    end

    test "close_query_window: visitor socket deletes the persisted window" do
      slug = "qw-visitor-close-net-#{System.unique_integer([:positive])}"
      {:ok, network} = Networks.find_or_create_network(%{slug: slug})
      visitor = visitor_fixture(network_slug: slug)

      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      assert_push("event", %{kind: :query_windows_list})

      # Pre-open via context (mirrors the user variant's setup pattern).
      {:ok, _} =
        QueryWindows.open({:visitor, visitor.id}, network.id, "carol", visitor_name)

      assert_push("event", %{kind: :query_windows_list})

      ref =
        push(visitor_socket, "close_query_window", %{
          "network_id" => network.id,
          "target_nick" => "carol"
        })

      assert_reply(ref, :ok)

      windows = drain_for_query_windows_list(3)
      nicks = windows |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      refute "carol" in nicks

      # Storage check — row really gone, not just hidden.
      stored = QueryWindows.list_for_subject({:visitor, visitor.id})
      stored_nicks = stored |> Map.values() |> List.flatten() |> Enum.map(& &1.target_nick)
      refute "carol" in stored_nicks
    end
  end

  # ---------------------------------------------------------------------------
  # C8 — /watch /highlight channel handlers
  #
  # `watchlist` handle_in dispatches: add / del / list. Stores persist
  # in UserSettings. Idempotent add / :not_found del. Visitors lifted
  # to first-class subjects (V4 visitor-parity, 2026-05-15).
  # ---------------------------------------------------------------------------

  describe "watchlist — /watch /highlight verbs" do
    setup do
      user_name = "watch-#{System.unique_integer([:positive])}"
      user = user_fixture(name: user_name)
      topic = Topic.user(user_name)

      {:ok, _, socket} =
        user_name
        |> build_socket(subject: {:user, user.id})
        |> subscribe_and_join(topic, %{})

      %{user: user, socket: socket, topic: topic}
    end

    test "list returns empty patterns for new user", %{socket: socket} do
      ref = push(socket, "watchlist", %{"action" => "list"})
      assert_reply(ref, :ok, %{patterns: []})
    end

    test "add inserts pattern and list returns it", %{socket: socket} do
      ref = push(socket, "watchlist", %{"action" => "add", "pattern" => "grappa"})
      assert_reply(ref, :ok, %{patterns: ["grappa"]})

      ref2 = push(socket, "watchlist", %{"action" => "list"})
      assert_reply(ref2, :ok, %{patterns: ["grappa"]})
    end

    test "add is idempotent — duplicate pattern is a no-op success", %{socket: socket} do
      push(socket, "watchlist", %{"action" => "add", "pattern" => "foo"})
      ref = push(socket, "watchlist", %{"action" => "add", "pattern" => "foo"})
      assert_reply(ref, :ok, %{patterns: patterns})
      assert Enum.count(patterns, &(&1 == "foo")) == 1
    end

    test "add refuses a pattern that is not a string and leaves the list alone", %{socket: socket} do
      for bogus <- [42, nil, true, ["foo"], %{"pattern" => "foo"}] do
        ref = push(socket, "watchlist", %{"action" => "add", "pattern" => bogus})
        assert_reply(ref, :error, %{error: "unknown_event"})
      end

      ref = push(socket, "watchlist", %{"action" => "list"})
      assert_reply(ref, :ok, %{patterns: []})
    end

    test "add answers save_failed for an empty pattern", %{socket: socket} do
      ref = push(socket, "watchlist", %{"action" => "add", "pattern" => ""})
      assert_reply(ref, :error, %{error: "save_failed"})
    end

    test "del removes pattern and list reflects the change", %{socket: socket} do
      push(socket, "watchlist", %{"action" => "add", "pattern" => "bar"})
      ref = push(socket, "watchlist", %{"action" => "del", "pattern" => "bar"})
      assert_reply(ref, :ok, %{patterns: []})
    end

    test "del of missing pattern returns :error :not_found", %{socket: socket} do
      ref = push(socket, "watchlist", %{"action" => "del", "pattern" => "nonexistent"})
      assert_reply(ref, :error, %{error: "not_found"})
    end

    test "visitor socket can list/add/del watchlist patterns — visitor-parity V4" do
      visitor = visitor_fixture()
      visitor_name = "visitor:#{visitor.id}"
      topic = Topic.user(visitor_name)

      {:ok, _, visitor_socket} =
        visitor_name
        |> build_socket(subject: {:visitor, visitor.id})
        |> subscribe_and_join(topic, %{})

      ref_list = push(visitor_socket, "watchlist", %{"action" => "list"})
      assert_reply(ref_list, :ok, %{patterns: []})

      ref_add = push(visitor_socket, "watchlist", %{"action" => "add", "pattern" => "testnick"})
      assert_reply(ref_add, :ok, %{patterns: ["testnick"]})

      ref_del = push(visitor_socket, "watchlist", %{"action" => "del", "pattern" => "testnick"})
      assert_reply(ref_del, :ok, %{patterns: []})
    end
  end

  # CP24 cluster post-cr-review bucket E web/S7: defense-in-depth at the
  # Channel inbound (WS) boundary. Pre-bucket-E `handle_in/3` clauses
  # accepted any binary `channel`/`nick`/`mask`/`target_nick` and let the
  # upstream `Identifier.safe_line_token?` gate (inside `IRC.Client`) do
  # the rejection. Bucket E adds explicit `Identifier.valid_channel?` /
  # `wire_nick?` / `safe_line_token?` gates at the WS inbound boundary
  # — a hostile cic instance (or compromised user) cannot inject
  # malformed/CRLF/NUL bytes via WS even if the upstream `Identifier`
  # gate ever loosens. Mirror of bucket C's irc/S5 self-defending
  # `AuthFSM.new/1` boundary at the IRC core.
  describe "bucket E web/S7 — Channel inbound IRC-shape validation" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")
      topic = Topic.user(user.name)

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(topic, %{})

      %{socket: socket, network: network}
    end

    test "op: malformed channel returns invalid_channel", %{socket: socket, network: network} do
      ref =
        push(socket, "op", %{
          "network_id" => network.id,
          "channel" => "no-sigil",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :error, %{error: "invalid_channel"})
    end

    test "op: malformed nick returns invalid_nick", %{socket: socket, network: network} do
      ref =
        push(socket, "op", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => ["bad nick"]
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    test "op: empty nicks list returns invalid_nick", %{socket: socket, network: network} do
      ref =
        push(socket, "op", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nicks" => []
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    test "kick: malformed nick returns invalid_nick", %{socket: socket, network: network} do
      ref =
        push(socket, "kick", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "no spaces",
          "reason" => "bye"
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    test "kick: CRLF reason returns invalid_line", %{socket: socket, network: network} do
      ref =
        push(socket, "kick", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "alice",
          "reason" => "bye\r\nQUIT :pwn"
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    test "ban: CRLF mask returns invalid_mask", %{socket: socket, network: network} do
      ref =
        push(socket, "ban", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mask" => "*!*@evil.com\r\nQUIT"
        })

      assert_reply(ref, :error, %{error: "invalid_mask"})
    end

    test "ban: empty mask returns invalid_mask", %{socket: socket, network: network} do
      ref =
        push(socket, "ban", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "mask" => ""
        })

      assert_reply(ref, :error, %{error: "invalid_mask"})
    end

    test "invite: malformed nick returns invalid_nick", %{socket: socket, network: network} do
      ref =
        push(socket, "invite", %{
          "network_id" => network.id,
          "channel" => "#snap",
          "nick" => "bad,comma"
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    test "open_query_window: malformed nick returns invalid_nick", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "open_query_window", %{
          "network_id" => network.id,
          "target_nick" => "bad nick"
        })

      assert_reply(ref, :error, %{error: "invalid_nick"})
    end

    test "mode: CRLF in modes returns invalid_line", %{socket: socket, network: network} do
      ref =
        push(socket, "mode", %{
          "network_id" => network.id,
          "target" => "#snap",
          "modes" => "+o\r\nQUIT",
          "params" => ["alice"]
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    test "mode: CRLF in params returns invalid_line", %{socket: socket, network: network} do
      ref =
        push(socket, "mode", %{
          "network_id" => network.id,
          "target" => "#snap",
          "modes" => "+o",
          "params" => ["alice\r\nQUIT"]
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    test "umode: CRLF in modes returns invalid_line", %{socket: socket, network: network} do
      ref =
        push(socket, "umode", %{
          "network_id" => network.id,
          "modes" => "+i\r\nQUIT"
        })

      assert_reply(ref, :error, %{error: "invalid_line"})
    end

    test "topic_clear: malformed channel returns invalid_channel", %{
      socket: socket,
      network: network
    } do
      ref =
        push(socket, "topic_clear", %{
          "network_id" => network.id,
          "channel" => "no-sigil"
        })

      assert_reply(ref, :error, %{error: "invalid_channel"})
    end
  end

  # issue 2599 — a verb naming SOMEBODY ELSE takes the nick the upstream
  # allows, not the portable charset we register with: IRCnet's `foo~` and
  # `~foo`, and the UID a collision renames a client to.
  describe "a nick the upstream allows reaches it (issue 2599)" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user.name), %{})

      %{irc_server: irc_server, socket: socket, network: network}
    end

    test "every verb that names a nick puts it on the wire", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      for nick <- ["foo~", "~foo", "0AAAAAAAB"] do
        id = network.id

        for {verb, payload, wire} <- [
              {"op", %{"channel" => "#snap", "nicks" => [nick]}, "MODE #snap +o #{nick}\r\n"},
              {"deop", %{"channel" => "#snap", "nicks" => [nick]}, "MODE #snap -o #{nick}\r\n"},
              {"voice", %{"channel" => "#snap", "nicks" => [nick]}, "MODE #snap +v #{nick}\r\n"},
              {"devoice", %{"channel" => "#snap", "nicks" => [nick]}, "MODE #snap -v #{nick}\r\n"},
              {"kick", %{"channel" => "#snap", "nick" => nick, "reason" => "bye"}, "KICK #snap #{nick} :bye\r\n"},
              {"invite", %{"channel" => "#snap", "nick" => nick}, "INVITE #{nick} #snap\r\n"},
              {"whois", %{"nick" => nick}, "WHOIS #{nick}\r\n"},
              {"whois", %{"nick" => nick, "server" => "irc.test.org"}, "WHOIS irc.test.org #{nick}\r\n"},
              {"whowas", %{"nick" => nick}, "WHOWAS #{nick}\r\n"}
            ] do
          ref = push(socket, verb, Map.put(payload, "network_id", id))
          assert_reply(ref, :ok)

          assert {:ok, ^wire} = IRCServer.wait_for_line(irc_server, &(&1 == wire), 1_000),
                 "#{verb} #{inspect(nick)} never reached the wire"
        end

        open_ref = push(socket, "open_query_window", %{"network_id" => id, "target_nick" => nick})
        assert_reply(open_ref, :ok)

        close_ref = push(socket, "close_query_window", %{"network_id" => id, "target_nick" => nick})
        assert_reply(close_ref, :ok)

        # Nothing cached for this nick: the lookup answers, the shape gate
        # no longer refuses it.
        lookup_ref = push(socket, "resolve_userhost", %{"network_id" => id, "nick" => nick})
        assert_reply(lookup_ref, :error, %{error: "not_cached"})
      end
    end

    # Our OWN nick as the ircd set it is the server's word too: a collision
    # renames us to our UID, and `/umode` must still address it.
    test "umode addresses our nick after the ircd renames us to a UID", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      IRCServer.feed(irc_server, ":grappa-snap!u@h NICK :0AAAAAAAB\r\n")
      assert_push("event", %{kind: :own_nick_changed, nick: "0AAAAAAAB"})

      ref = push(socket, "umode", %{"network_id" => network.id, "modes" => "+i"})
      assert_reply(ref, :ok)

      assert {:ok, _} =
               IRCServer.wait_for_line(irc_server, &(&1 == "MODE 0AAAAAAAB +i\r\n"), 1_000)
    end

    # The acceptance is "/whois foo~ works", not "the command leaves": its
    # replies must land where a portable nick's do. 616 is a leg no typed
    # handler knows, so it rides the `whois_leg?` correlation and would
    # otherwise reach the param-scan classifier.
    test "a /whois for foo~ folds its replies into the same bundle a portable nick gets", %{
      irc_server: irc_server,
      socket: socket,
      network: network
    } do
      portable = whois_round_trip(irc_server, socket, network, "alice")
      wire = whois_round_trip(irc_server, socket, network, "foo~")

      assert wire.target == "foo~"
      assert wire.user == "user"
      assert wire.server == "irc.test.org"
      assert wire.idle_seconds == 42
      assert length(wire.extra_lines) == 1
      assert Map.drop(wire, [:target, :extra_lines]) == Map.drop(portable, [:target, :extra_lines])
      assert length(wire.extra_lines) == length(portable.extra_lines)
    end
  end

  defp whois_round_trip(irc_server, socket, network, nick) do
    ref = push(socket, "whois", %{"network_id" => network.id, "nick" => nick})
    assert_reply(ref, :ok)
    {:ok, _} = IRCServer.wait_for_line(irc_server, &(&1 == "WHOIS #{nick}\r\n"), 1_000)

    for line <- [
          "311 grappa-snap #{nick} user host * :Real Name",
          "312 grappa-snap #{nick} irc.test.org :Test server",
          "317 grappa-snap #{nick} 42 1700000000 :seconds idle, signon time",
          "616 grappa-snap #{nick} :an unhandled leg",
          "318 grappa-snap #{nick} :End of /WHOIS list."
        ] do
      IRCServer.feed(irc_server, ":irc.test.org #{line}\r\n")
    end

    assert_push("event", %{kind: :whois_bundle, target: ^nick} = bundle)
    bundle
  end

  # #182 — foreground-suppression: the page reports its PWA visibility over
  # the user-level channel; the handler forwards it to WSPresence keyed by
  # the SAME transport_pid UserSocket.connect registers.
  describe "handle_in visibility (#182)" do
    setup do
      :ok = WSPresence.reset_for_test()
      :ok
    end

    defp join_user_socket(user_name) do
      # Mirror UserSocket.connect: register the transport pid with
      # WSPresence, then join the user-level channel. In ChannelTest the
      # transport pid is the test process, so register/set_visibility both
      # key off the same pid.
      {:ok, _, socket} =
        user_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user_name), %{})

      :ok = WSPresence.register(user_name, socket.transport_pid)
      socket
    end

    test "visibility=true marks the transport pid visible" do
      user_name = "ch-vis-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)
      socket = join_user_socket(user_name)
      refute WSPresence.any_visible?(user_name)

      ref = push(socket, "visibility", %{"visible" => true})
      assert_reply(ref, :ok)

      assert WSPresence.any_visible?(user_name)
    end

    test "visibility=false marks the transport pid hidden again" do
      user_name = "ch-vis-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)
      socket = join_user_socket(user_name)

      ref1 = push(socket, "visibility", %{"visible" => true})
      assert_reply(ref1, :ok)
      assert WSPresence.any_visible?(user_name)

      ref2 = push(socket, "visibility", %{"visible" => false})
      assert_reply(ref2, :ok)
      refute WSPresence.any_visible?(user_name)
    end

    test "a non-boolean payload is rejected at the boundary" do
      user_name = "ch-vis-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)
      socket = join_user_socket(user_name)

      ref = push(socket, "visibility", %{"visible" => "yes"})
      assert_reply(ref, :error, %{error: "invalid_payload"})

      refute WSPresence.any_visible?(user_name)
    end
  end

  # #364 bucket G / web S2 — a hostile or buggy cic must not be able to
  # crash its channel pid by sending a malformed `origin_window`. Pre-fix
  # `dispatch_set_away/4` / `dispatch_unset_away/3` had clauses only for
  # `nil` and `is_map/1`; a string/number/list `origin_window` raised
  # FunctionClauseError and killed the channel process. The boundary now
  # rejects it loudly (mirroring the sibling "visibility" handler).
  describe "#364 web/S2 — away rejects a malformed origin_window" do
    setup do
      {irc_server, port} = IRCServer.start_server(IRCServer.passthrough_handler())
      {user, network} = setup_user_and_network_with_session(port)
      welcome_session_on_channel(irc_server, "#snap")

      {:ok, _, socket} =
        user.name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user.name), %{})

      %{socket: socket, network: network}
    end

    test "away set: non-map origin_window is rejected, channel survives", %{
      socket: socket,
      network: network
    } do
      chan_pid = socket.channel_pid

      for bad <- ["main", 42, ["a"]] do
        ref =
          push(socket, "away", %{
            "action" => "set",
            "network" => network.slug,
            "reason" => "brb",
            "origin_window" => bad
          })

        assert_reply(ref, :error, %{error: "invalid_payload"})
      end

      assert Process.alive?(chan_pid), "channel must survive a malformed away payload"
    end

    test "away unset: non-map origin_window is rejected, channel survives", %{
      socket: socket,
      network: network
    } do
      chan_pid = socket.channel_pid

      ref =
        push(socket, "away", %{
          "action" => "unset",
          "network" => network.slug,
          "origin_window" => "main"
        })

      assert_reply(ref, :error, %{error: "invalid_payload"})
      assert Process.alive?(chan_pid), "channel must survive a malformed away payload"
    end
  end

  # #364 bucket G / web S3 — every specific `handle_in/3` clause is tightly
  # guarded (`is_integer(network_id)` etc.) and, pre-fix, there was no
  # terminal catch-all. An unknown event name — or a known event carrying a
  # wrong-typed field — matched no clause, so Phoenix's default raised
  # FunctionClauseError and crashed the channel pid. The catch-all now
  # replies `unknown_event`, mirroring AdminChannel's documented posture.
  describe "#364 web/S3 — handle_in catch-all keeps the channel alive" do
    setup do
      user_name = "ch-catchall-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)

      {:ok, _, socket} =
        user_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user_name), %{})

      %{socket: socket}
    end

    test "an unknown event is rejected, channel survives", %{socket: socket} do
      chan_pid = socket.channel_pid

      ref = push(socket, "totally_unknown_event", %{"junk" => true})
      assert_reply(ref, :error, %{error: "unknown_event"})

      assert Process.alive?(chan_pid), "channel must survive an unknown event"
    end

    test "a known event with a wrong-typed field is rejected, channel survives", %{
      socket: socket
    } do
      chan_pid = socket.channel_pid

      # `op`'s clause guard is `is_integer(network_id)`; a string network_id
      # matches no clause and, pre-fix, crashed the pid.
      ref =
        push(socket, "op", %{
          "network_id" => "not-an-integer",
          "channel" => "#snap",
          "nicks" => ["alice"]
        })

      assert_reply(ref, :error, %{error: "unknown_event"})
      assert Process.alive?(chan_pid), "channel must survive a wrong-typed known event"
    end
  end

  # #1770 (item 2 of #363) — `client_closing` used to terminate in the
  # auto-away FSM. For an incognito visitor it must also be a `/quit`: the
  # channel arms the fast close, and the row is gone without waiting out the
  # 1h linger. The decision itself belongs to `Reaper.close_incognito/1` and is
  # exercised there; what these two pin is the ROUTING, which is the part that
  # was missing.
  describe "client_closing — incognito fast close (#1770)" do
    setup do
      :ok = WSPresence.reset_for_test()
      # The channel casts to the AMBIENT Reaper; grant it this test's shared
      # sandbox connection so its delete lands on the DB the test can read.
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), Process.whereis(Reaper))
      :ok
    end

    test "an incognito visitor's client_closing wipes the row once the grace elapses" do
      slug = "azzurra-cc-#{System.unique_integer([:positive])}"
      _ = network_fixture(slug: slug)
      {:ok, ghost} = Visitors.find_or_provision_anon("ghost", slug, nil, true)
      visitor_name = Subject.label({:visitor, ghost.id})

      {:ok, _, socket} =
        visitor_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(visitor_name), %{})

      # No transport registered: the state the grace exists to detect is "the
      # socket is gone", which is where a real close lands before the window
      # elapses. `WSPresence.client_closing/2` no-ops on an untracked pid, so
      # the S3.3 leg is unchanged (pinned in ws_presence_test).
      push(socket, "client_closing", %{})

      assert wait_until(fn -> Repo.reload(ghost) == nil end),
             "an incognito visitor's row must be wiped on client_closing, not left to the linger"
    end

    test "a USER's client_closing marks the tab hidden and arms nothing" do
      user_name = "ch-cc-#{System.unique_integer([:positive])}"
      _ = user_fixture(name: user_name)

      {:ok, _, socket} =
        user_name
        |> build_socket()
        |> subscribe_and_join(Topic.user(user_name), %{})

      :ok = WSPresence.register(user_name, socket.transport_pid)
      :ok = WSPresence.set_visibility(user_name, socket.transport_pid, true)
      assert WSPresence.any_visible?(user_name)

      push(socket, "client_closing", %{})

      # The S3.3 contract is all a user gets — and the channel must not have
      # tried to route a `{:user, _}` subject into the visitor door.
      assert wait_until(fn -> not WSPresence.any_visible?(user_name) end)
      assert Process.alive?(socket.channel_pid)
    end
  end

  # Poll to a deadline rather than sleep past the configured grace: a fixed
  # sleep would either flake or hardcode a twin of `:incognito_close_grace_ms`.
  defp wait_until(fun) do
    deadline = System.monotonic_time(:millisecond) + 2_000
    poll_until(fun, deadline)
  end

  defp poll_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        poll_until(fun, deadline)
    end
  end
end
