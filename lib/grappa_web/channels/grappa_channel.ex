defmodule GrappaWeb.GrappaChannel do
  @moduledoc """
  Single channel module for all Grappa real-time topics.

  ## Join behavior

  1. Parse the topic via `Grappa.PubSub.Topic.parse/1`. Unknown
     shapes (including the Phase 1 `grappa:network:...` shape, which
     sub-task 2h removed) get `{:error, %{error: "unknown_topic"}}`.
  2. Cross-user authz: every Grappa topic is rooted in a user_name.
     If `socket.assigns.user_name` does not match the topic's
     embedded user, return `{:error, %{error: "forbidden"}}`. This
     is the LOAD-BEARING check — `Phoenix.PubSub` topics are a
     global namespace, so without this any authn'd socket could
     subscribe to any other user's topic by string-typing it.
  3. Accept the join. **The framework auto-installs a fastlane
     subscription** on the channel topic when the join completes —
     DO NOT call `Phoenix.PubSub.subscribe/2` manually here. Doing so
     registers a SECOND subscriber (no metadata) on the same topic,
     and any subsequent `Grappa.PubSub.broadcast_event/2` (sent as a
     `%Phoenix.Socket.Broadcast{}` via the framework's channel-server
     dispatcher) fans out to BOTH the manual subscriber (delivered as
     a struct to `handle_info/2` → `push/3` → 1 WS frame) AND the
     fastlane (encoded once and written directly to the transport →
     another WS frame). Net effect: 1 broadcast → 2 frames per
     message. This was BUG 6 — the sidebar unread badge bumped by 2
     on every PRIVMSG. The rule is about the channel's OWN topic: a
     FOREIGN topic carries no fastlane, so subscribing to one is the
     supported way to receive on a second channel (#1088's
     `subscribe_socket_topic/2`, mirroring `AdminChannel`'s #215 leg).
  4. Kick off the after-join snapshot via `Process.send_after/3` with
     `:after_join` so the costly DB + session queries run after the
     join callback returns — `join/3` must be fast (Phoenix blocks the
     client until it returns).

  ## After-join snapshots

  ### User-level topic (`grappa:user:{user}`)

  Pushes:
  - `query_windows_list` — full current DM window list for the subject
    (user or visitor — V2 visitor parity, 2026-05-15).
  - One `topic_changed` per (network, channel) where the session has a
    cached topic.
  - One `channel_modes_changed` per (network, channel) where the session
    has cached modes.

  All snapshots are best-effort: missing sessions (parked, failed,
  never started) are silently skipped per channel.

  ### Channel-level topic (`grappa:user:{user}/network:{net}/channel:{chan}`)

  Pushes:
  - `topic_changed` for the specific channel, if cached.
  - `channel_modes_changed` for the specific channel, if cached.

  ### Network-level topic (`grappa:user:{user}/network:{net}`)

  No snapshot — the network-level topic carries connection-state events
  only; topic+modes are delivered per-channel.

  ## Inbound events

  - `"client_closing"` — pagehide / beforeunload hint from cicchetto.
    Calls `Grappa.WSPresence.client_closing/2` so the auto-away debounce
    fires immediately (no 30s wait) if this is the last socket for the
    user. Visitors are excluded (no auto-away for visitor sessions).
    Fire-and-forget; no reply.

  - `"away"` — set or unset explicit away. Payload: `%{"action" => "set"|"unset",
    "network" => slug, "reason" => reason}`. Optional `"origin_window"` for
    305/306 numeric routing (S4.3). Visitors rejected.

  - `"op"` / `"deop"` / `"voice"` / `"devoice"` — channel mode change on a list
    of nicks. Payload: `%{"network_id" => id, "channel" => chan, "nicks" => [...]}`.
    Fans out to N `MODE` lines if nicks exceed the ISUPPORT MODES= limit.

  - `"kick"` — eject a nick. Payload: `%{"network_id" => id, "channel" => chan,
    "nick" => nick, "reason" => reason}`.

  - `"ban"` / `"unban"` — add/remove a ban mask. Payload: `%{"network_id" => id,
    "channel" => chan, "mask" => mask_or_nick}`. Bare nicks undergo WHOIS-cache
    mask derivation in `Session.Server`.

  - `"invite"` — invite a nick. Payload: `%{"network_id" => id, "channel" => chan,
    "nick" => nick}`.

  - `"banlist"` — query one of the channel's type-A (list) modes. Payload:
    `%{"network_id" => id, "channel" => chan}`, plus an OPTIONAL
    `"mode" => letter` (#1251) which defaults to `"b"`. Issues
    `MODE #chan <letter>` (no sign); the ircd replies with that list's row +
    end numerics (`b` 367/368, `e` 348/349, `I` 346/347, `R` 344/345,
    `z`/`q` 728/729).
    The letter must be in the network's `list_modes_queryable` (published on
    `isupport_changed`), else `unsupported_list_mode`.

  - `"resolve_userhost"` — on-demand per-nick userhost lookup (#386). Payload:
    `%{"network_id" => id, "nick" => nick}`. Replies `{:ok, %{user, host}}` from
    the session's `userhost_cache` (populated from JOIN prefix / 311 / 352), or
    `{:error, %{error: "not_cached"}}` on a miss (the fail-closed signal cic's
    `/kb` + BanlistModal mask builder surface as "run /whois first"). Read-only,
    so visitors are entitled (own session only).

  - `"whois"` — issue WHOIS on a nick. Payload: `%{"network_id" => id, "nick" => nick}`,
    with an optional `"server"` (#198 — RFC 2812 §3.6.2 target-server routing:
    when present the emitted frame is `WHOIS <server> <nick>`, else `WHOIS <nick>`).
    Server primes the per-target accumulator and emits `WHOIS nick`; EventRouter
    folds 311/312/313/317/319 into a bundle and broadcasts it on `Topic.user/1`
    when 318 RPL_ENDOFWHOIS arrives. Per spec #2: bundle is ephemeral — NOT
    persisted in scrollback. cic renders inline via the `whois_bundle` event.
    Asked by a grappa admin (`AdminChannel.admin_socket?/1`) or from a session
    holding umode `o`/`O`, the bundle also names where the grappa user holding
    the nick connects from (issue 2597); otherwise those fields are `null`.

  - `"umode"` — user-mode change on own nick. Payload: `%{"network_id" => id,
    "modes" => modes}`.

  - `"mode"` — raw verbatim MODE line, no chunking. Payload: `%{"network_id" => id,
    "target" => target, "modes" => modes, "params" => [...]}`.

  - `"topic_set"` — set channel topic. Payload: `%{"network_id" => id, "channel" => chan,
    "text" => text}`. Persists a scrollback `:topic` row. Rejects CRLF injection.

  - `"topic_clear"` — clear channel topic (irssi `/topic -delete` convention).
    Payload: `%{"network_id" => id, "channel" => chan}`. Sends `TOPIC #chan :`.

  - `"open_query_window"` — open a DM (query) window. Payload: `%{"network_id" => id,
    "target_nick" => nick}`. Upserts a `query_windows` row (idempotent via unique idx)
    and broadcasts the updated `query_windows_list` on the user topic. Subject-scoped
    per V2 (visitor and user sockets share the path).

  - `"close_query_window"` — close a DM (query) window. Payload: `%{"network_id" => id,
    "target_nick" => nick}`. Deletes the `query_windows` row (idempotent — no-op if
    missing) and broadcasts the updated `query_windows_list` on the user topic.
    Subject-scoped per V2.

  Visitor sockets may issue EVERY verb — the state-mutating channel ops
  (op/deop/voice/devoice/kick/ban/unban/umode/mode/topic_set/topic_clear),
  the read-only queries (whois/whowas/who/names/banlist/lusers), `/away`
  (#62), `/invite` (#31), `/oper` (#148), and the `/raw` escape hatch
  (#153). Every verb resolves the socket to a `t:Grappa.Session.subject/0`
  via `resolve_subject/1` (`{:visitor, id}` or `{:user, id}`) and
  dispatches through `dispatch_subject_verb/3`: each visitor owns a
  private `Session.Server` + upstream connection, and the upstream IRC
  server (O:lines, channel-op status, services) is the authority on
  whether a given verb is permitted — the bouncer only enforces
  IRC-shape validation (identifier/CRLF/NUL) + body-size caps, never an
  identity gate. See the per-clause comments.

  ## Outbound event shapes

  All events pushed by this channel share the `kind:` discriminator (string
  for JSON-friendliness in cicchetto):

  - `"topic_changed"` — `%{kind: "topic_changed", network: slug, channel: chan, topic: entry}`
  - `"channel_modes_changed"` — `%{kind: "channel_modes_changed", network: slug, channel: chan, modes: entry}`
  - `"query_windows_list"` — `%{kind: "query_windows_list", windows: %{network_id => [%Window{}]}}`

  Server-side broadcasters call `Grappa.PubSub.broadcast_event(topic,
  payload)`, which goes through the framework's channel-server
  dispatcher and the per-socket fastlane — a single WS frame per
  connected socket on the topic. The wire-shape contract lives at the
  broadcasting boundary (`Grappa.Session.Server` via
  `Grappa.Scrollback.Wire.message_payload/2`). For the channel's own
  topic the fastlane bypasses `handle_info/2` entirely; the ONE
  `handle_info(%Phoenix.Socket.Broadcast{}, _)` clause here serves
  #1088's foreign per-connection topic, which has no fastlane.

  Accepted topic shapes (single source of truth in `Grappa.PubSub.Topic`):

    - `"grappa:user:{user}"`
    - `"grappa:user:{user}/network:{net}"`
    - `"grappa:user:{user}/network:{net}/channel:{chan}"`

  Phase 1 still hardcodes the socket's `user_name` as `"vjt"` in
  `UserSocket.connect/3`; a later Phase 2 sub-task switches it to a
  token-derived value and the authz check below starts rejecting
  cross-user joins for real.
  """
  use GrappaWeb, :channel

  alias Grappa.{
    Accounts,
    E2ePairing,
    Networks,
    Notify,
    QueryWindows,
    ReadCursor,
    Session,
    UserSettings,
    WindowCounts,
    WSPresence
  }

  alias Grappa.Cic.Bundle, as: CicBundle
  alias Grappa.Cic.Wire, as: CicWire
  alias Grappa.E2ePairing.Wire, as: E2ePairingWire
  alias Grappa.IRC.Identifier
  alias Grappa.Networks.Network
  alias Grappa.PresenceFilter.Resolver
  alias Grappa.PubSub.Topic
  alias Grappa.Scrollback.Message, as: ScrollbackMessage
  alias Grappa.Scrollback.Wire, as: ScrollbackWire
  alias Grappa.ServerSettings
  alias Grappa.ServerSettings.Wire, as: ServerSettingsWire
  alias Grappa.Session.Wire, as: SessionWire
  alias Grappa.Visitors.Reaper
  alias GrappaWeb.{AdminChannel, BodyLimit, Subject}

  require Logger

  @typedoc "Wire payload for `topic_changed` events pushed by this channel."
  @type topic_changed_payload :: %{
          kind: String.t(),
          network: String.t(),
          channel: String.t(),
          topic: map()
        }

  @typedoc "Wire payload for `channel_modes_changed` events pushed by this channel."
  @type channel_modes_changed_payload :: %{
          kind: String.t(),
          network: String.t(),
          channel: String.t(),
          modes: map()
        }

  @typedoc "Wire payload for `query_windows_list` events pushed by this channel."
  @type query_windows_list_payload :: QueryWindows.Wire.windows_list_payload()

  @typedoc """
  Wire payload for the `members_seeded` cold-WS-subscribe snapshot
  push (see `push_members_if_seeded/4`). Byte-identical to the
  event-time broadcast emitted on `366 RPL_ENDOFNAMES`; the canonical
  shape is owned by `Grappa.Session.Wire.members_seeded/3`.
  """
  @type members_seeded_payload :: SessionWire.members_seeded_payload()

  @typedoc """
  Wire payload for the `window_state` cold-WS-subscribe snapshot push
  (see `push_window_state_if_known/4`). Byte-identical to the
  event-time broadcast for the same `joined | window_pending |
  join_failed | kicked` transition; the canonical union is owned by
  `t:Grappa.Session.window_state_snapshot/0`.
  """
  @type window_state_snapshot_payload :: Session.window_state_snapshot()

  @impl Phoenix.Channel
  def join(topic, params, socket) do
    with {:ok, parsed} <- Topic.parse(topic),
         :ok <- authorize(parsed, socket) do
      # `authorize/2` runs on the PARSED topic, before `canonicalize_topic/1`:
      # the decision reads only `Topic.user_of/1`, which the channel-segment
      # fold never touches, while the fold itself resolves the topic's subject
      # + network and queries that subject's session. A rejected join must not
      # do work on behalf of the user named in the topic — see the authz test
      # in `GrappaWeb.GrappaChannelTest`.
      # #1759 — resolve `(subject, network)` ONCE for the whole join. Four
      # legs need that same pair, and each used to resolve it from scratch:
      # `canonicalize_topic/2`, `assign_presence_suppression/4`'s own-nick
      # carve-out, `join_reply/2`, and the after-join `push_channel_snapshot/2`.
      # Measured before this change (`GrappaWeb.JoinSeedCostTest`): a live
      # per-channel join cost 11 queries of which SIX were that one pair,
      # resolved three times — half the door, and it fires once per window at
      # a phoenix.js auto-rejoin, which is the instant after a saturation.
      #
      # Carried as `{:ok, {subject, network}} | :error` rather than unwrapped,
      # so every leg keeps the fall-through it already had (`:ascii`, a zero
      # snapshot, `nil`, `:ok`) instead of a shared one invented here.
      context = channel_context(parsed)
      parsed = canonicalize_topic(parsed, context)

      # #1769 — the ONLY join param this channel reads. Resolved here so the
      # after-join leg (which swaps the fastlane) and `handle_out/3` (which
      # filters) both read one decided assign rather than re-parsing params.
      socket = assign_presence_suppression(parsed, params, context, socket)

      # The after-join leg runs as a separate message, so the pair has to
      # survive the return. It is a snapshot taken at join time: a user or
      # network deleted in the microseconds between the two legs is served
      # from the pre-deletion struct instead of degrading to the `:error`
      # branch — a race whose loser is a snapshot pushed onto a socket that
      # is already being torn down, which is why it is accepted and named.
      socket = assign(socket, :channel_context, context)

      # NO manual `Phoenix.PubSub.subscribe/2` on THIS channel's own topic —
      # the framework's fastlane subscription (installed by
      # Phoenix.Channel.Server.init/1) is the ONLY subscriber needed. See
      # moduledoc + BUG 6.
      subscribe_socket_topic(parsed, socket)
      Process.send_after(self(), {:after_join, parsed}, 0)
      {:ok, join_reply(parsed, context), socket}
    else
      :error -> {:error, %{error: "unknown_topic"}}
      {:error, :forbidden} -> {:error, %{error: "forbidden"}}
    end
  end

  # #1769 — the server half of #1680's presence pause. cic joins a per-channel
  # topic with `%{"presence" => false}` for a window it has stopped watching;
  # this decides, ONCE per join, whether that socket is a suppressing one and
  # caches the identity the own-presence carve-out needs.
  #
  # ONLY `false` suppresses. An absent key, `true`, a string, or anything else
  # is the DEFAULT — everything — because the compatibility guarantee is the
  # whole reason the shape is join params: a client that joins the way it
  # joins today receives what it receives today, by construction, so
  # third-party clients need no coordination (vjt, 2026-08-25). That also
  # makes the param unknown-is-never-fatal in the client→server direction.
  #
  # Presence only ever travels a per-channel topic, so the user- and
  # network-level clauses ignore the param outright rather than carrying a
  # flag that could never fire.
  @spec assign_presence_suppression(
          Topic.parsed(),
          map(),
          channel_context(),
          Phoenix.Socket.t()
        ) :: Phoenix.Socket.t()
  defp assign_presence_suppression({:channel, _, _, _}, params, context, socket)
       when is_map(params) do
    case params do
      %{"presence" => false} ->
        socket
        |> assign(:presence_suppressed, true)
        |> assign(:presence_own_nick, own_nick_or_nil(context))

      _ ->
        assign(socket, :presence_suppressed, false)
    end
  end

  defp assign_presence_suppression(_, _, _, socket),
    do: assign(socket, :presence_suppressed, false)

  # The own nick at join time, or `nil` when there is no live session to ask
  # (a cold socket on a parked network). `nil` never matches a sender, so the
  # carve-out degrades toward DELIVERING presence rather than dropping it —
  # the safe direction, since a dropped own PART strands a dead window while a
  # delivered peer JOIN only costs a frame.
  @spec own_nick_or_nil(channel_context()) :: String.t() | nil
  defp own_nick_or_nil({:ok, {subject, %Network{} = network}}) do
    case Session.current_nick(subject, network.id) do
      {:ok, nick} -> nick
      _ -> nil
    end
  end

  defp own_nick_or_nil(:error), do: nil

  # #1769 — trade this socket's fastlane subscription for a plain one, so its
  # broadcasts arrive as `%Phoenix.Socket.Broadcast{}` structs the channel
  # process can filter, instead of being encoded once and written straight to
  # the transport.
  #
  # WHY NOT `intercept ["event"]`, THE OBVIOUS PHOENIX IDIOM
  #
  # `Phoenix.Channel.intercept/1` compiles to `__intercepts__/0`, a
  # per-MODULE, all-sockets switch: `Phoenix.Channel.Server.init_join/3`
  # copies it into EVERY socket's fastlane metadata. Declaring it here would
  # route every "event" broadcast — on every topic, for every client — through
  # the channel process, which is a regression on the default path of a
  # PERF issue and hands each channel process the whole flood in its mailbox
  # during exactly the netsplit bursts this work exists to survive. Measured
  # in Phoenix's own dispatcher (`channel/server.ex:93-118`): the fastlane
  # branch does one `send` of a once-encoded frame, the intercept branch does
  # a `send` to the channel plus a per-socket `encode!`.
  #
  # The intercept list lives in the SUBSCRIPTION METADATA, not in a global, so
  # a per-socket answer is expressible: drop the metadata and this pid becomes
  # an ordinary subscriber. `Registry.unregister/2` (what
  # `Phoenix.PubSub.unsubscribe/2` calls) removes ALL of this pid's entries for
  # the key, so the pair below leaves exactly ONE subscription — it does not
  # reintroduce BUG 6, which was a manual subscription ADDED alongside the
  # fastlane. `grappa_channel_presence_params_test.exs` pins that with an
  # exactly-once assertion on a message.
  #
  # Run from `:after_join` because `join/3` returns BEFORE the framework
  # subscribes (`Phoenix.Channel.Server.channel_join/4` calls `init_join/3` on
  # the way out), so there is nothing to unsubscribe from yet. The gap between
  # the two is the few microseconds it takes the channel to return and read its
  # mailbox; a presence frame landing inside it is delivered, and cic's
  # dispatch-edge drop (`presencePause.ts`) is what makes that harmless.
  @spec drop_fastlane_if_suppressing(Phoenix.Socket.t()) :: :ok
  defp drop_fastlane_if_suppressing(%{assigns: %{presence_suppressed: true}, topic: topic}) do
    :ok = Phoenix.PubSub.unsubscribe(Grappa.PubSub, topic)
    :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, topic)
  end

  defp drop_fastlane_if_suppressing(_), do: :ok

  # #1088 — addressed delivery. This IS a manual `Phoenix.PubSub.subscribe/2`
  # and it does NOT reintroduce BUG 6: the doubled push happened because a
  # manual subscription sat on the SAME topic as the framework's fastlane, so
  # one broadcast was written twice to one transport. `Topic.socket/2` is a
  # DIFFERENT topic that no fastlane is installed on — the only subscriber is
  # this process, delivery arrives as a `%Phoenix.Socket.Broadcast{}` in
  # `handle_info/2`, and `push/3` turns it into exactly one frame. Same
  # foreign-topic idiom `GrappaWeb.AdminChannel` already uses for #215's
  # session log.
  #
  # Subscribed here rather than in `:after_join` on purpose: `after_join` is
  # a `send_after(…, 0)`, so it races the first inbound verb, and a reply
  # broadcast before the subscription lands is silently dropped. Also cheap
  # (an ETS insert), which `join/3` requires — Phoenix blocks the client
  # until it returns.
  #
  # ONLY the user topic subscribes. A socket holds one GrappaChannel process
  # per joined topic (user + network + one per channel), all sharing the same
  # `socket_ref`; subscribing from each would deliver N copies of one reply to
  # one browser. The user topic is the right one because cic joins it first
  # and dispatches every informational reply from `lib/userTopic.ts` — an
  # addressed reply must arrive on the same client-side door the fan-out used,
  # which is what makes this change invisible to cic.
  @spec subscribe_socket_topic(Topic.parsed(), Phoenix.Socket.t()) :: :ok
  defp subscribe_socket_topic({:user, user_name}, socket) do
    :ok =
      Phoenix.PubSub.subscribe(
        Grappa.PubSub,
        Topic.socket(user_name, socket.assigns.socket_ref)
      )
  end

  defp subscribe_socket_topic(_, _), do: :ok

  # #1088 — the connection an informational reply must come back to. Read off
  # the socket that carried the command rather than off the payload: the
  # client never names itself, so a hostile or buggy one cannot claim another
  # connection's replies, and the whole change stays invisible to cic.
  #
  # Every GrappaChannel process of a socket sees the same value (it is a
  # connect-time assign), so it does not matter which topic the verb was
  # pushed on — the reply is delivered on the socket's user topic, which is
  # where cic dispatches informational events from.
  @spec reply_to(Phoenix.Socket.t()) :: Session.reply_to()
  defp reply_to(socket), do: socket.assigns.socket_ref

  # UX-4 bucket A — canonicalise the channel segment of a per-channel
  # topic so the read-side (cursor, window_counts, snapshot) resolves the
  # SAME key the broadcasters emit on. `Topic.channel/3` canonicalises at
  # build time (on the Server's already-folded key); this mirrors it at
  # parse time so a cic-side `socket.channel("grappa:user:vjt/network:az/
  # channel:#Chan")` resolves to the canonical `#chan` window regardless of
  # input casing. User + network topics carry no channel segment and pass
  # through unchanged. Admin events likewise.
  #
  # #537 INC-2.3 — network-aware `canonical_target/2`: the topic join is a
  # STATELESS web-edge, so it reaches the network's CASEMAPPING via
  # `Session.casemapping/2` (the Server + EventRouter read `state.isupport`).
  # An rfc1459 `#Foo[1]` folds to `#foo{1}` — the one window the Server keyed
  # folded. `:ascii` (no live session, unresolvable user/network, or an ascii
  # network — all of production) makes the normalise step a no-op, so this is
  # byte-identical to the pre-#537 ASCII fold. cic normally joins with the
  # already-folded key it learned from server events (a no-op here); the
  # network-aware fold is the robustness path for a raw user-typed topic.
  defp canonicalize_topic({:channel, user_name, network_slug, channel}, context) do
    casemapping = topic_casemapping(context)
    {:channel, user_name, network_slug, Identifier.canonical_target(channel, casemapping)}
  end

  defp canonicalize_topic(other, _), do: other

  # The network's CASEMAPPING for a stateless per-channel topic join.
  # `Session.casemapping/2` reads the live Server (`:ascii` when no pid), and
  # an unresolvable context degrades to `:ascii` — the safe, prod-invariant
  # default, unchanged from when this resolved the pair itself (#1759).
  @spec topic_casemapping(channel_context()) :: Identifier.casemapping()
  defp topic_casemapping({:ok, {subject, %Network{} = network}}),
    do: Session.casemapping(subject, network.id)

  defp topic_casemapping(:error), do: :ascii

  # CP29 R-3: per-channel topic joins return the current read cursor in
  # the join reply so cic doesn't need a per-window REST round-trip on
  # subscribe. `nil` for channels with no cursor yet (fresh subject) or
  # for cases the server can't resolve cleanly (deleted user, missing
  # network) — cic treats both as "no cursor" and falls back to the
  # bulk envelope from `/me`. User + network topics get an empty map
  # (no per-channel cursor concept; bulk fetch lives at `/me`).
  #
  # #267 (server-authoritative counters): the reply ALSO carries
  # `:window_counts` — the full `Grappa.WindowCounts.snapshot/7`
  # (`%{messages, mentions, events, severity}`) for the window relative to
  # the cursor. This REPLACED the former scalar `:unread_count`: cic now
  # renders the message / mention / event counts + severity colour
  # directly from server truth and no longer derives counts from the raw
  # event stream. The mention count is server-computed via the SSOT
  # `Mentions.mentioned?/3` (own_nick ∪ highlight patterns), so it
  # reconstructs identically on reconnect / across tabs — the
  # inconsistency the client-side mention bump could not fix.
  #
  # `:window_counts = WindowCounts.zero()` for the unresolvable-context
  # fall-through (deleted user, missing network, no session at all) so cic
  # renders a zero badge instead of branching on null. The cursor remains
  # `nil` in that same fall-through; cic uses that as the "no cursor yet"
  # signal, not the count.
  # `:protocol_version => 2` is the literal (not `pos_integer()`) so the
  # spec matches `Grappa.Protocol.version/0`'s success typing under Dialyzer
  # `:underspecs` — same constant-literal idiom as `Grappa.Protocol` itself.
  # A protocol bump updates both specs, and since #1393d that is every
  # wire-shape change rather than a rare one — so this literal is the second
  # place Dialyzer stops a bump that was only done half-way.
  @spec join_reply(Topic.parsed(), channel_context()) :: %{
          optional(:read_cursor) => integer() | nil,
          optional(:window_counts) => WindowCounts.t(),
          optional(:protocol_version) => 2
        }
  defp join_reply({:channel, _, _, channel}, {:ok, {subject, %Network{} = network}}) do
    cursor =
      case ReadCursor.get(subject, network.id, channel) do
        %ReadCursor.Cursor{last_read_message_id: id} -> id
        _ -> nil
      end

    own_nick =
      case Session.current_nick(subject, network.id) do
        {:ok, nick} -> nick
        {:error, :no_session} -> nil
      end

    # #267 — the per-channel WS seed is the full server-authoritative
    # `WindowCounts.snapshot/7` (messages/mentions/events + severity),
    # NOT the former scalar unread_count. cic renders these directly and
    # stops deriving counts client-side. cursor == nil → snapshot counts
    # from row 0 (all unread); cic treats `:read_cursor = nil` as "no
    # cursor yet". Highlight patterns feed the mention count (SSOT).
    patterns = UserSettings.get_highlight_patterns(subject)

    # #505 — the seed must apply the channel's presence filter, or the
    # faint `events` count includes rows the pane never renders and drops
    # the moment cic hydrates. Same resolver the history fetch uses
    # (#458), so the seed and the page agree on which rows exist.
    hide_presence = Resolver.hidden?(subject, network.slug, network.id, channel)

    counts =
      WindowCounts.snapshot(
        subject,
        network.id,
        channel,
        cursor,
        own_nick,
        patterns,
        hide_presence
      )

    %{read_cursor: cursor, window_counts: counts}
  end

  # The unresolvable-context fall-through, unchanged in behaviour: it used to
  # be this clause's own `else`, and #1759 only moved the resolution that
  # selects it out to the one call in `join/3`.
  defp join_reply({:channel, _, _, _}, :error),
    do: %{read_cursor: nil, window_counts: WindowCounts.zero()}

  # #447 — the user topic is the FIRST topic cic joins, so its join reply
  # is the "initial WS payload": it carries `protocol_version`, the wire
  # protocol the server speaks, mirroring `GET /api/config` so a client
  # that skipped the REST probe still learns it on connect. Additive (a new
  # field) — an existing client that ignores it is unaffected
  # (unknown-is-never-fatal). The floor (`min_protocol_version`) is NOT
  # here: a client already past the handshake was, by definition, at or
  # above the floor, so it needs the floor only pre-connect (via /api/config
  # + the 426 refusal), not after.
  defp join_reply({:user, _}, _) do
    %{protocol_version: Grappa.Protocol.version()}
  end

  defp join_reply(_, _), do: %{}

  @impl Phoenix.Channel
  def handle_info({:after_join, {:user, user_name}}, socket) do
    push_user_snapshot(user_name, socket)
    {:noreply, socket}
  end

  def handle_info({:after_join, {:channel, _, _, channel}}, socket) do
    # #1769 — FIRST, before the snapshot's DB + session round-trips: every
    # millisecond spent here is a millisecond of presence still fastlaning
    # past a socket that asked not to see it.
    :ok = drop_fastlane_if_suppressing(socket)
    push_channel_snapshot(channel, socket)
    {:noreply, socket}
  end

  def handle_info({:after_join, {:network, _, _}}, socket) do
    # No snapshot for network-level topics — they carry connection-state
    # events only; topic+modes are delivered per-channel.
    {:noreply, socket}
  end

  # #1088 — the addressed-delivery leg. Only the user-topic channel is
  # subscribed to `Topic.socket/2` (see `subscribe_socket_topic/2`), and that
  # topic carries no fastlane, so the broadcast lands here as a struct and is
  # forwarded verbatim: same `"event"` name, same payload the fan-out used to
  # carry, one frame. cic cannot tell the difference — which is the point.
  #
  # No catch-all `handle_info/2` follows, deliberately: an unmatched message
  # in a channel process should crash loudly rather than be absorbed by a net
  # that hides the next bug (CLAUDE.md, "no silent-swallow at boundaries").
  def handle_info(%Phoenix.Socket.Broadcast{event: event, payload: payload}, socket) do
    push(socket, event, payload)
    {:noreply, socket}
  end

  # #1769 — the per-channel filter. Reached ONLY by a socket that joined with
  # `presence: false`: `drop_fastlane_if_suppressing/1` traded that socket's
  # fastlane for a plain subscription, and Phoenix routes a `%Broadcast{}`
  # whose topic equals the socket's own topic to `handle_out/3` rather than to
  # `handle_info/2` (`Phoenix.Channel.Server.handle_info/2`). Every other
  # socket never gets here — its frames are still encoded once by the
  # dispatcher and written straight to the transport, byte-for-byte as before.
  #
  # No `intercept/1` declaration accompanies this, deliberately, and the head
  # is a VARIABLE rather than the `"event"` literal: `intercept` is the
  # per-module all-sockets switch this design exists to avoid (see
  # `drop_fastlane_if_suppressing/1`), and Phoenix's `__on_definition__` warning
  # fires only on a literal head — i.e. only for the case where the declaration
  # really would be missing. Stating it here rather than dodging it quietly.
  #
  # The `handle_out/3` contract is push-or-drop only: it must never mutate
  # anything a consumer reads as state, because a NON-suppressing socket does
  # not run it at all and would silently diverge.
  @impl Phoenix.Channel
  def handle_out(event, payload, socket) do
    socket = track_own_nick(payload, socket)

    if drop_presence?(payload, socket) do
      {:noreply, socket}
    else
      push(socket, event, payload)
      {:noreply, socket}
    end
  end

  # Is this frame peer presence a paused window can afford never to be told
  # about? Three conjuncts, and every one of them is load-bearing:
  #
  #   1. The socket ASKED (`presence_suppressed`) — nothing is ever dropped
  #      from a client that did not opt in.
  #   2. The kind is in `Message.pausable_presence_kinds/0`, the strict
  #      subset whose only consumer is the members map. `nick_change` and
  #      `mode` are OUT of that set on purpose (own-nick cache below, members
  #      map, channel-mode state), which is why this reads the pausable list
  #      and not `suppressed_presence_kinds/0`.
  #   3. The row is not OURS. An own PART tears the window down client-side,
  #      so dropping it would leak a subscription and strand a dead window —
  #      cic's `presencePause.shouldDrop/3` carves out the same case with
  #      `isOwnNick`, and this is its server twin.
  #
  # The identity test is `Identifier.canonical_target/1` on both sides, the
  # same folded compare `Push.Triggers.own_row?/2` uses (#121/#532 C). Known
  # gap, deliberate: on an rfc1459 network a national-char nick echoed in the
  # other spelling would not fold together here, because that would cost a
  # second `Session.casemapping/2` GenServer call on the join path. It is the
  # same rfc1459-only carve-out CLAUDE.md already records for `dm_with` and
  # the members map, and it fails toward DELIVERING.
  @spec drop_presence?(map(), Phoenix.Socket.t()) :: boolean()
  defp drop_presence?(payload, socket) do
    suppressing?(socket) and pausable_peer_presence?(payload, socket.assigns[:presence_own_nick])
  end

  defp suppressing?(socket), do: socket.assigns[:presence_suppressed] == true

  defp pausable_peer_presence?(%{kind: :message, message: %{kind: kind, sender: sender}}, own_nick)
       when is_binary(sender) do
    kind in ScrollbackMessage.pausable_presence_kinds() and not own?(sender, own_nick)
  end

  defp pausable_peer_presence?(_, _), do: false

  defp own?(_, nil), do: false

  defp own?(sender, own_nick) when is_binary(own_nick),
    do: Identifier.canonical_target(sender) == Identifier.canonical_target(own_nick)

  # The cached own nick has to survive a rename or the carve-out above starts
  # matching a nick nobody holds, and the very next own PART is dropped. The
  # signal is the `nick_change` row itself — which is NOT in the pausable set,
  # so a suppressing socket is guaranteed to see it (that carve-out was taken
  # for cic's #372/#373 migration, which issue 1365 deleted; this cache is
  # now one of the reasons it stays).
  #
  # Only OUR rename moves the cache: a peer's `nick_change` carries the peer's
  # old nick as `sender` and folds against a different identity.
  @spec track_own_nick(map(), Phoenix.Socket.t()) :: Phoenix.Socket.t()
  defp track_own_nick(
         %{kind: :message, message: %{kind: :nick_change, sender: sender, meta: meta}},
         socket
       )
       when is_binary(sender) do
    new_nick = meta[:new_nick]

    if is_binary(new_nick) and suppressing?(socket) and
         own?(sender, socket.assigns[:presence_own_nick]) do
      assign(socket, :presence_own_nick, new_nick)
    else
      socket
    end
  end

  defp track_own_nick(_, socket), do: socket

  # GH #630 — the SINGLE inbound choke point for this channel. Phoenix
  # offers no pre-dispatch hook, so EVERY inbound WS frame enters through
  # this one public `handle_in/3`, runs the coarse per-subject request
  # budget, and only on `:ok` delegates to the per-verb `do_handle_in/3`
  # clauses below. Routing every frame here — not just the verbs that pass
  # through `dispatch_subject_verb/3` — is what makes the budget cover the
  # CHEAP doors a flooder actually reaches for: `visibility`,
  # `client_closing`, the watchlist verbs, and the unknown-event catch-all.
  # It is the SAME `GrappaWeb.RequestBudget.guard/3` the REST write plug
  # calls: one decision + one sever code path, both doors.
  #
  # Over budget → a `rate_limited` error reply carrying the `retry_after_ms`
  # hint (the WS twin of the REST 429). On the sever crossing `guard/3` has
  # ALREADY broadcast the `web_session_severed` user-topic event, revoked
  # the bearer, and closed the socket out of band; the reply here is still
  # `rate_limited` (this frame WAS over budget) and the teardown follows.
  # 🔴 The IRC `Session.Server` is never touched.
  @impl Phoenix.Channel
  def handle_in(event, payload, socket) do
    subject = socket.assigns.current_subject
    session_id = socket.assigns.current_session_id
    user_name = socket.assigns.user_name

    case GrappaWeb.RequestBudget.guard(subject, session_id, user_name) do
      :ok ->
        do_handle_in(event, payload, socket)

      {:error, _} ->
        {:reply, {:error, %{error: "rate_limited", retry_after_ms: Grappa.RateLimit.RequestBudget.retry_after_ms()}},
         socket}
    end
  end

  # S3.3 — pagehide immediate-away hint.
  #
  # Cicchetto fires `client_closing` on `pagehide` / `beforeunload` via the
  # user-level channel so WSPresence marks the closing tab hidden and fires
  # `:ws_all_hidden` immediately if it was the last visible device, rather
  # than waiting for the 30s debounce. The transport_pid is the WS process
  # that UserSocket.connect/3 registered with WSPresence at connect time
  # (WSPresence tracks the transport process, not the channel process).
  defp do_handle_in("client_closing", _, socket) do
    user_name = socket.assigns.user_name
    # CP24 bucket E web/S5: forward client_closing for visitors too —
    # the WSPresence registry now tracks both subjects (visitor session
    # registration is a no-op on the auto-away path because visitor
    # `Session.Server` does not subscribe to `Topic.ws_presence/1`,
    # but registering keeps `list_user_names/0` complete for the
    # cic-bundle-changed broadcast). client_closing on a non-tracked
    # pid is idempotent (the map membership check inside
    # `WSPresence.handle_call({:client_closing, ...}, ...)` no-ops
    # if the pid was never registered).
    :ok = WSPresence.client_closing(user_name, socket.transport_pid)
    :ok = arm_incognito_close(socket.assigns.current_subject)

    {:noreply, socket}
  end

  # #182 — the page reports its PWA foreground visibility (page-context
  # `document.visibilitychange`, reliable on iOS unlike the SW's
  # `clients.matchAll`). WSPresence stores it per-transport-pid; the raw
  # signal feeds the push-suppression gate (Push.Triggers, immediate) and
  # the auto-away FSM (Session.Server, 30s-debounced). Keyed by the same
  # `transport_pid` UserSocket.connect registered, so DOWN cleanup is
  # automatic. Both users and visitors report (the gate applies to both);
  # only user sessions drive auto-away.
  defp do_handle_in("visibility", %{"visible" => visible}, socket) when is_boolean(visible) do
    :ok = WSPresence.set_visibility(socket.assigns.user_name, socket.transport_pid, visible)
    {:reply, {:ok, %{}}, socket}
  end

  # Boundary: reject a malformed payload loudly rather than silently
  # coercing — a non-boolean `visible` is a client bug.
  defp do_handle_in("visibility", _, socket) do
    {:reply, {:error, %{error: "invalid_payload"}}, socket}
  end

  # S3.4 — /away slash-command: set explicit away.
  #
  # Resolves the socket identity to a `t:Grappa.Session.subject/0` via
  # `resolve_subject/1` and the network slug to a network_id via
  # `Networks.get_network_by_slug/1`, then delegates to
  # `Session.set_explicit_away/3,4`. Returns `{:ok, _}` on success.
  #
  # Issue #62: visitors ARE allowed — each visitor owns a private, isolated
  # `Session.Server` + upstream IRC connection, and the `set_explicit_away`
  # facade already accepts any `subject()`. Explicit `/away` is a
  # per-connection user action; this is distinct from the WSPresence-driven
  # AUTO-away, which stays user-only because visitor sessions don't subscribe
  # to `WSPresence` (see DESIGN_NOTES, auto-away). Mirrors the C3 WHOIS
  # carve-out: subject-aware dispatch, not a `visitor?` short-circuit.
  #
  # S4.3: reads `origin_window` from the payload (if present) and passes it to
  # Session.set_explicit_away/4 so 305/306 reply numerics route back to the
  # originating cicchetto window.
  defp do_handle_in(
         "away",
         %{"action" => "set", "network" => slug, "reason" => reason} = payload,
         socket
       )
       when is_binary(slug) and is_binary(reason) do
    case validate_origin_window(payload) do
      {:ok, origin_window} ->
        with_body_check(socket, reason, fn ->
          away_set_dispatch(socket, slug, reason, origin_window)
        end)

      {:error, :invalid_payload} ->
        {:reply, {:error, %{error: "invalid_payload"}}, socket}
    end
  end

  # S3.4 — /away slash-command: unset explicit away.
  #
  # Issue #62: subject-aware (visitors allowed, see the `set` arm above).
  # Returns `{:error, %{error: "not_explicit"}}` if the session is not in
  # `:away_explicit` state (mirrors `Session.unset_explicit_away/2`'s
  # `{:error, :not_explicit}` return).
  #
  # S4.3: reads `origin_window` from payload and passes to Session facade.
  defp do_handle_in("away", %{"action" => "unset", "network" => slug} = payload, socket)
       when is_binary(slug) do
    with {:ok, origin_window} <- validate_origin_window(payload),
         {:ok, subject} <- resolve_subject(socket.assigns.user_name),
         {:ok, %Network{} = network} <- Networks.get_network_by_slug(slug),
         :ok <- dispatch_unset_away(subject, network, origin_window) do
      {:reply, :ok, socket}
    else
      {:error, :invalid_payload} -> {:reply, {:error, %{error: "invalid_payload"}}, socket}
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{error: "network_not_found"}}, socket}
      {:error, :no_session} -> {:reply, {:error, %{error: "no_session"}}, socket}
      {:error, :not_explicit} -> {:reply, {:error, %{error: "not_explicit"}}, socket}
    end
  end

  # ---------------------------------------------------------------------------
  # S5.3 — ops verb inbound events
  #
  # Each handle_in dispatches to the corresponding Session facade function.
  # Visitors are rejected — they have no upstream IRC session with operator
  # state. The `origin_window` field is accepted from the payload (consistency
  # with the S4.3 contract) but is not threaded to the Session facade: MODE /
  # KICK / INVITE do not produce correlated numeric replies that need routing
  # back to the originating window — the server's inbound MODE events come
  # through EventRouter on their own path.
  #
  # Auth path: user_name → safe_get_user → verify network_id belongs to the
  # user by resolving the session (call_session returns {:error, :no_session}
  # if no session is running for that (user, network_id) pair).
  # ---------------------------------------------------------------------------

  # /op alice bob carol  →  MODE #chan +ooo alice bob carol
  defp do_handle_in(
         "op",
         %{"network_id" => network_id, "channel" => channel, "nicks" => nicks},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_list(nicks) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, nicks: nicks) end,
      fn subject -> Session.send_op(subject, network_id, channel, nicks) end
    )
  end

  # /deop alice bob carol  →  MODE #chan -ooo alice bob carol
  defp do_handle_in(
         "deop",
         %{"network_id" => network_id, "channel" => channel, "nicks" => nicks},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_list(nicks) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, nicks: nicks) end,
      fn subject -> Session.send_deop(subject, network_id, channel, nicks) end
    )
  end

  # /voice alice  →  MODE #chan +v alice
  defp do_handle_in(
         "voice",
         %{"network_id" => network_id, "channel" => channel, "nicks" => nicks},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_list(nicks) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, nicks: nicks) end,
      fn subject -> Session.send_voice(subject, network_id, channel, nicks) end
    )
  end

  # /devoice alice  →  MODE #chan -v alice
  defp do_handle_in(
         "devoice",
         %{"network_id" => network_id, "channel" => channel, "nicks" => nicks},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_list(nicks) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, nicks: nicks) end,
      fn subject -> Session.send_devoice(subject, network_id, channel, nicks) end
    )
  end

  # /kick alice :bye  →  KICK #chan alice :bye
  defp do_handle_in(
         "kick",
         %{"network_id" => network_id, "channel" => channel, "nick" => nick, "reason" => reason},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_binary(nick) and
              is_binary(reason) do
    with_body_check(socket, reason, fn ->
      dispatch_subject_verb(
        socket,
        fn -> validate_args(channel: channel, nick: nick, line: reason) end,
        fn subject -> Session.send_kick(subject, network_id, channel, nick, reason) end
      )
    end)
  end

  # /ban *!*@evil.com or /ban alice (bare nick → mask derivation in Server)
  defp do_handle_in(
         "ban",
         %{"network_id" => network_id, "channel" => channel, "mask" => mask},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_binary(mask) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, mask: mask) end,
      fn subject -> Session.send_ban(subject, network_id, channel, mask) end
    )
  end

  # /unban *!*@evil.com  →  MODE #chan -b *!*@evil.com
  defp do_handle_in(
         "unban",
         %{"network_id" => network_id, "channel" => channel, "mask" => mask},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_binary(mask) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, mask: mask) end,
      fn subject -> Session.send_unban(subject, network_id, channel, mask) end
    )
  end

  # /invite alice  →  INVITE alice #chan (RFC 2812: nick first, channel second)
  #
  # Issue #31: routes via `dispatch_subject_verb/3` (as every verb does
  # post-#153). INVITE is a write verb, but visitors are entitled to issue
  # it — each visitor owns a private, isolated `Session.Server` + upstream
  # IRC connection, `Session.send_invite/4` already accepts
  # `t:Session.subject/0` (guarded on `is_subject/1` + routed via
  # `call_session/3`), and the upstream IRC server is the real authority on
  # whether the invite is permitted (issuer must be on the channel; op for
  # +i). A visitor without a live session gets `no_session`, never an
  # identity rejection.
  defp do_handle_in(
         "invite",
         %{"network_id" => network_id, "channel" => channel, "nick" => nick},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_binary(nick) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, nick: nick) end,
      fn subject -> Session.send_invite(subject, network_id, channel, nick) end
    )
  end

  # /banlist  →  MODE #chan <mode> (type-A list query form, no sign)
  #
  # CP24 bucket B reviewer add-on: read-only verb — visitors are
  # entitled to issue it. #376 wired the real handler: EventRouter
  # accumulates the list rows keyed by folded channel and the end numeric
  # emits a `banlist_bundle` broadcast on the
  # subject's own subject_label topic (mirror of WHOWAS), which cic's
  # `banlistCard.ts` store feeds to the #386 BanlistModal (the interactive
  # /banlist surface that superseded the original inline card). Pre-#376
  # this comment described the design but no such clause existed — 367/368
  # leaked the bare set-timestamp as a `$server` :notice row.
  #
  # #1251 — `mode` is OPTIONAL and defaults to `"b"`: the verb name and the
  # absent-field default are what keep a pre-#1251 client working unchanged
  # (additive-only wire, GH #447), while a current client asks for any
  # letter the server published in `isupport_changed.list_modes_queryable`.
  # The letter is authoritative-checked against THIS network's 005 in
  # `Session.Server` — `unsupported_list_mode` is the refusal, never a
  # query put on the wire on spec.
  defp do_handle_in(
         "banlist",
         %{"network_id" => network_id, "channel" => channel} = payload,
         socket
       )
       when is_integer(network_id) and is_binary(channel) do
    mode = Map.get(payload, "mode", "b")

    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel, list_mode: mode) end,
      fn subject ->
        Session.send_list_mode(subject, network_id, channel, mode, reply_to(socket))
      end
    )
  end

  # #386 — resolve_userhost: on-demand per-nick userhost lookup. cic has no
  # per-member host client-side (the members map is nick+modes only), so the
  # /kb command and the BanlistModal's mask builder ask the server for the
  # offender's `user`/`host` to build `*!*@host` (fail-closed on a miss, vjt
  # decision #1). This is the surgical exposure of the SERVER's userhost_cache
  # (populated from JOIN prefix / 311 / 352). Read-only query → visitors are
  # entitled (own session only, like /whois + /banlist). Returns the cached
  # entry, or {:error, not_cached} — the fail-closed signal cic surfaces so the
  # operator runs /whois rather than banning something wider than intended.
  defp do_handle_in(
         "resolve_userhost",
         %{"network_id" => network_id, "nick" => nick},
         socket
       )
       when is_integer(network_id) and is_binary(nick) do
    with {:ok, _} <- validate_args(nick: nick),
         {:ok, subject} <- resolve_subject(socket.assigns.user_name),
         {:ok, entry} <- Session.lookup_userhost(subject, network_id, nick) do
      {:reply, {:ok, %{user: entry.user, host: entry.host}}, socket}
    else
      {:error, :invalid_nick} -> {:reply, {:error, %{error: "invalid_nick"}}, socket}
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      {:error, :not_cached} -> {:reply, {:error, %{error: "not_cached"}}, socket}
      {:error, :no_session} -> {:reply, {:error, %{error: "no_session"}}, socket}
      # `Session.lookup_userhost/3` also surfaces `{:error, :timeout}` when the
      # callee Session.Server mailbox is saturated past the call deadline
      # (`call_session/4`). A catch-all keeps a slow lookup from raising
      # WithClauseError and crashing the channel (dropping the WS + every
      # subscription); it degrades to a typed reply like every sibling verb.
      {:error, _} -> {:reply, {:error, %{error: "lookup_failed"}}, socket}
    end
  end

  # C2 — /whois <nick>. Server primes the per-target accumulator and
  # emits `WHOIS nick`; EventRouter folds 311/312/313/317/319 and 318
  # broadcasts the bundle on `Topic.user/1`. Per spec #2: visitors not
  # rejected here (WHOIS is a read-only query and the visitor session
  # is allowed to issue it; the bundle's broadcast topic uses the
  # visitor's `subject_label` so the visitor's own cic surface is the
  # only consumer). Routes via `dispatch_subject_verb/3`, which accepts
  # BOTH `{:user, _}` and `{:visitor, _}` subjects and rejects only on
  # `:no_session`.
  # Issue 2597 — the asker's admin-ness travels with the request, read
  # here off the socket through the console's own predicate
  # (`AdminChannel.admin_socket?/1`): a bundle answered to a grappa admin
  # carries the client addresses of the grappa user holding the nick, as
  # one answered to an IRC operator does.
  # #198 — two-arg `/whois <server> <nick>` (RFC 2812 §3.6.2 target-server
  # routing). This clause matches ONLY when "server" is a non-null binary;
  # cic sends `server: null` for the single-arg + bare forms, so a null
  # server binary-fails the `is_binary(server)` guard and falls through to
  # the single-arg clause below (the extra "server" => nil map key is inert
  # in its pattern). The server token is validated with the single-token
  # `:server` predicate (server name or routing nick — no whitespace/CRLF).
  defp do_handle_in(
         "whois",
         %{"network_id" => network_id, "nick" => nick, "server" => server} = params,
         socket
       )
       when is_integer(network_id) and is_binary(nick) and is_binary(server) do
    origin = normalize_whois_origin(params)
    admin? = AdminChannel.admin_socket?(socket)

    dispatch_subject_verb(
      socket,
      fn -> validate_args(nick: nick, server: server) end,
      fn subject -> Session.send_whois(subject, network_id, nick, server, origin, reply_to(socket), admin?) end
    )
  end

  defp do_handle_in(
         "whois",
         %{"network_id" => network_id, "nick" => nick} = params,
         socket
       )
       when is_integer(network_id) and is_binary(nick) do
    origin = normalize_whois_origin(params)
    admin? = AdminChannel.admin_socket?(socket)

    dispatch_subject_verb(
      socket,
      fn -> validate_args(nick: nick) end,
      fn subject -> Session.send_whois(subject, network_id, nick, nil, origin, reply_to(socket), admin?) end
    )
  end

  # P-0c — /whowas <nick>. Read-only verb; visitors entitled to issue
  # it (mirrors WHOIS post-C3). Server primes whowas_pending and emits
  # WHOWAS upstream; EventRouter folds 314/312/369/406 and 369 (or 406)
  # broadcasts the bundle on `Topic.user/1` so the visitor's own cic
  # surface is the only consumer.
  defp do_handle_in(
         "whowas",
         %{"network_id" => network_id, "nick" => nick},
         socket
       )
       when is_integer(network_id) and is_binary(nick) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(nick: nick) end,
      fn subject -> Session.send_whowas(subject, network_id, nick, reply_to(socket)) end
    )
  end

  # P-0d/#571 — /lusers [<mask> [<server>]]. Read-only network query; visitors
  # are entitled to issue it (mirrors WHOIS post-C3); the LUSERS bundle's
  # broadcast topic uses the issuing subject's `subject_label` so the visitor's
  # own cic surface is the only consumer. #571 threads the OPTIONAL mask +
  # server through to the wire (RFC 2812 §3.4.2) — pre-#571 both were dropped,
  # so an oper could never reach bahamut's forced live recount (non-`*` mask)
  # and `LUSERS <mask> <server>` could not route remotely. Each is validated as
  # a single wire token (`safe_oper_token?/1`) before it reaches the wire; a
  # server with no mask is rejected (positional framing).
  defp do_handle_in(
         "lusers",
         %{"network_id" => network_id} = params,
         socket
       )
       when is_integer(network_id) do
    mask = Map.get(params, "mask")
    server = Map.get(params, "server")

    dispatch_subject_verb(
      socket,
      fn -> validate_lusers_args(mask, server) end,
      fn subject -> Session.send_lusers(subject, network_id, mask, server) end
    )
  end

  # #127 — /info, /version, /motd. No args, read-only server queries.
  # Visitors are entitled to issue them (mirror of /lusers). Each primes the
  # session's pending accumulator and emits the bare command upstream; the
  # reply burst drains ONE ephemeral `server_reply` event on the subject's
  # `subject_label` topic — cic renders a dismissable retro modal, nothing is
  # persisted. Connect-time MOTD is untouched (no pending flag → $server).
  defp do_handle_in(
         "info",
         %{"network_id" => network_id},
         socket
       )
       when is_integer(network_id) do
    dispatch_subject_verb(
      socket,
      fn -> {:ok, :ok} end,
      fn subject -> Session.send_info(subject, network_id, reply_to(socket)) end
    )
  end

  defp do_handle_in(
         "version",
         %{"network_id" => network_id},
         socket
       )
       when is_integer(network_id) do
    dispatch_subject_verb(
      socket,
      fn -> {:ok, :ok} end,
      fn subject -> Session.send_version(subject, network_id, reply_to(socket)) end
    )
  end

  # #374 — /motd [<target>]. Unlike /info + /version (bare, same family,
  # separate issue), MOTD carries an OPTIONAL target server (RFC 2812
  # §3.4.1). Absent → bare MOTD (current server); present → validated as a
  # single wire token (`{:server, _}` → `safe_oper_token?/1`) so an
  # injection-shaped target is rejected at the boundary before it reaches
  # the wire. An unknown target yields 402 ERR_NOSUCHSERVER upstream, which
  # surfaces via the same server_reply modal (never a wrong-server MOTD).
  defp do_handle_in(
         "motd",
         %{"network_id" => network_id} = params,
         socket
       )
       when is_integer(network_id) do
    target = Map.get(params, "target")

    dispatch_subject_verb(
      socket,
      fn -> validate_server_target(target) end,
      fn subject -> Session.send_motd(subject, network_id, target, reply_to(socket)) end
    )
  end

  # #992 — /admin [<target>] (RFC 2812 §3.4.4). Same door and same optional
  # server target as /motd — bahamut hands both to the same `hunt_server` —
  # so the target rides the shared single-wire-token validator and an
  # injection-shaped one dies here, not on the wire. Read-only server query;
  # visitors are entitled to issue it (mirror of /motd + /lusers).
  #
  # Worth knowing before this is ever wired to a BUTTON: upstream ADMIN is a
  # spy-level command (`sendto_realops_lev(SPY_LEV, …)` in `m_admin`), so
  # opers on the target server see who asked. Not a blocker for a typed
  # command the user chose to run.
  defp do_handle_in(
         "admin",
         %{"network_id" => network_id} = params,
         socket
       )
       when is_integer(network_id) do
    target = Map.get(params, "target")

    dispatch_subject_verb(
      socket,
      fn -> validate_server_target(target) end,
      fn subject -> Session.send_admin(subject, network_id, target, reply_to(socket)) end
    )
  end

  # #238 — /links [<mask>]. No-arg (full mesh) or an OPTIONAL server-name
  # mask (RFC 2812 §3.4.5). Read-only network query; visitors are entitled
  # to issue it (mirror of /lusers + /motd). The mask, when present, is
  # validated as a single wire token (`safe_oper_token?/1`) so an
  # injection-shaped mask is rejected at the boundary before it reaches the
  # wire. The 364/365 burst drains ONE ephemeral `links_bundle` event on
  # the subject's `subject_label` topic — cic renders the topology map,
  # nothing is persisted. A restricted/oper-only network yields an empty
  # bundle ("hides topology") or a red $server 481 row.
  defp do_handle_in(
         "links",
         %{"network_id" => network_id} = params,
         socket
       )
       when is_integer(network_id) do
    mask = Map.get(params, "mask")

    dispatch_subject_verb(
      socket,
      fn -> validate_links_mask(mask) end,
      fn subject -> Session.send_links(subject, network_id, mask, reply_to(socket)) end
    )
  end

  # #581 — "recover my identity". The ONE action path both `/recover` and
  # the home button ride (A3): acks immediately, and the multi-step
  # outcome (`IDENTIFY` → `+r` → `NICK` → `RECOVER`/`RELEASE` → `NICK`)
  # arrives asynchronously as `recover_progress`/`recover_result` events
  # on the user topic. Visitor-only + credential gating live in the
  # Server (the authority on live state), surfaced via the typed
  # `not_visitor`/`nothing_to_recover`/`already_identified`/
  # `recovery_in_progress` arms in `dispatch_subject_verb/3`. No args to
  # validate beyond the guarded `network_id`.
  defp do_handle_in("recover", %{"network_id" => network_id}, socket)
       when is_integer(network_id) do
    dispatch_subject_verb(
      socket,
      fn -> {:ok, nil} end,
      fn subject -> Session.recover_identity(subject, network_id) end
    )
  end

  # CP22 cluster B (channel-client-polish #14) — /who <#channel>. cic
  # pushes after the operator types `/who #chan`; the channel relays to
  # Session.send_who/3 which primes who_pending + emits WHO upstream.
  # The 352/315 burst then folds into N+1 :persist :notice rows routed
  # to the target channel (if joined) or $server (otherwise) — all
  # downstream of this bridge, no extra wiring needed here.
  #
  # CP24 bucket B reviewer add-on: read-only verb — visitors are
  # entitled to issue it. Routes via `dispatch_subject_verb/2` (mirror
  # of WHOIS post-C3); the WHO bundle's broadcast topic uses the
  # subject's `subject_label` so the visitor's own cic surface is the
  # only consumer.
  defp do_handle_in(
         "who",
         %{"network_id" => network_id, "channel" => channel},
         socket
       )
       when is_integer(network_id) and is_binary(channel) do
    dispatch_subject_verb(
      socket,
      # #221/#540 — WHO accepts a channel, a host/nick mask (RFC 2812
      # §3.6.1), OR bahamut's extended-WHO flag args (`+s <server>`), so the
      # arg is validated as line-safe `:who_target` (spaces allowed, only
      # CRLF/NUL rejected), NOT a channel. The map key stays `"channel"` for
      # wire back-compat with cic (pushWho still sends `{network_id,
      # channel}`); the value may be a mask or a multi-token flag string.
      fn -> validate_args(who_target: channel) end,
      fn subject -> Session.send_who(subject, network_id, channel, reply_to(socket)) end
    )
  end

  # #140 — /names <#channel>. cic pushes after the operator types
  # `/names #chan`; the channel relays to Session.send_names/3 which
  # primes names_pending + emits NAMES upstream. The 353/366 burst
  # drains into ONE ephemeral `names_reply` event on the user topic
  # (cic renders a grouped, dismissable modal) — NOT persisted. The
  # modal is network-scoped (last-write-wins), so no origin_window.
  #
  # CP24 bucket B reviewer add-on: read-only verb — visitors are
  # entitled to issue it. Routes via `dispatch_subject_verb/2`.
  defp do_handle_in(
         "names",
         %{"network_id" => network_id, "channel" => channel},
         socket
       )
       when is_integer(network_id) and is_binary(channel) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel) end,
      fn subject -> Session.send_names(subject, network_id, channel, reply_to(socket)) end
    )
  end

  # /umode +i  →  MODE own_nick +i
  defp do_handle_in(
         "umode",
         %{"network_id" => network_id, "modes" => modes},
         socket
       )
       when is_integer(network_id) and is_binary(modes) do
    with_body_check(socket, modes, fn ->
      dispatch_subject_verb(
        socket,
        fn -> validate_args(line: modes) end,
        fn subject -> Session.send_umode(subject, network_id, modes) end
      )
    end)
  end

  # /mode #chan +o-v alice bob  →  MODE #chan +o-v alice bob (verbatim, no chunking)
  defp do_handle_in(
         "mode",
         %{"network_id" => network_id, "target" => target, "modes" => modes, "params" => params},
         socket
       )
       when is_integer(network_id) and is_binary(target) and is_binary(modes) and is_list(params) do
    with_body_check(socket, modes, fn ->
      dispatch_subject_verb(
        socket,
        fn -> validate_args(line: target, line: modes, params: params) end,
        fn subject -> Session.send_mode(subject, network_id, target, modes, params) end
      )
    end)
  end

  # /topic <text>  →  TOPIC #chan :<text>
  # send_topic returns {:ok, message} on success (persists scrollback row).
  # The visitor check and user lookup use the shared helper path directly.
  #
  # W5: CRLF/NUL guard fires at the channel boundary BEFORE the cross-process
  # GenServer hop. The Session facade + IRC.Client both also gate via
  # `Identifier.safe_line_token?/1` (defense in depth — the channel boundary
  # is the OUTER untrusted-input surface).
  #
  # CP24 bucket E web/S6: `with`/`else` matches by tagged tuple per
  # CLAUDE.md "Atoms or `@type t :: literal | literal` — never untyped
  # strings". The pre-fix shape matched `with true <- ..., false <- ...`
  # and `else false ->`/`true ->` mapped raw boolean values — adding
  # any new boolean check above either site silently flipped the error
  # message because both branches reduce to the same `false`/`true`.
  # Tagged tuples make each `else` arm map to a single source.
  defp do_handle_in(
         "topic_set",
         %{"network_id" => network_id, "channel" => channel, "text" => text},
         socket
       )
       when is_integer(network_id) and is_binary(channel) and is_binary(text) do
    user_name = socket.assigns.user_name
    with_body_check(socket, text, fn -> topic_set_dispatch(socket, user_name, network_id, channel, text) end)
  end

  # /topic -delete  →  TOPIC #chan : (empty trailing — irssi convention, S5.4)
  defp do_handle_in(
         "topic_clear",
         %{"network_id" => network_id, "channel" => channel},
         socket
       )
       when is_integer(network_id) and is_binary(channel) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(channel: channel) end,
      fn subject -> Session.send_topic_clear(subject, network_id, channel) end
    )
  end

  # Bundle C (#20 follow-up) — /oper <name> <password> upstream.
  #
  # Issue #148: visitor-ELIGIBLE (routes via `dispatch_subject_verb/3`,
  # like every verb post-#153). A visitor opering is safe: the session
  # registry key includes the full `{:visitor, id}` subject tag
  # (`Session.registry_key/2`), so a visitor has its OWN
  # `Session.Server` and opers ONLY its own upstream IRC link — no
  # shared/pooled session to leak across. The ircd O:line is the real
  # authority (the visitor becomes oper only if the upstream accepts the
  # creds); the bouncer gate was belt-and-suspenders. #153 dropped that
  # identity gate for EVERY verb, not just `oper`.
  #
  # The password travels over the WS frame and is REDACTED in any
  # server-side log line (see `Session.Server.handle_call({:send_oper,
  # ...})`). Field validation uses the stricter `:oper_token` predicate
  # so a hand-crafted push with name/password containing spaces or empty
  # strings fails at this boundary — `OPER  \\r\\n` (empty) and
  # `OPER name extra pw\\r\\n` (space-leak) are both rejected here.
  defp do_handle_in(
         "oper",
         %{"network_id" => network_id, "name" => name, "password" => password},
         socket
       )
       when is_integer(network_id) and is_binary(name) and is_binary(password) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(oper_token: name, oper_token: password) end,
      fn subject -> Session.send_oper(subject, network_id, name, password) end
    )
  end

  # Bundle C (#20 follow-up) — /quote <raw IRC line>. Visitor-eligible
  # (#153): routes via `dispatch_subject_verb/3` like every other verb.
  # /quote is the unrestricted escape hatch — de-gating it means a
  # visitor (like a user) can send EVERYTHING, including
  # adminserv/as/stats/rehash. That is INTENDED: the ircd O:line +
  # services are the real authority, the bouncer only enforces the same
  # CRLF/NUL line-safety it applies to every other outbound verb.
  defp do_handle_in(
         "raw",
         %{"network_id" => network_id, "line" => line},
         socket
       )
       when is_integer(network_id) and is_binary(line) do
    dispatch_subject_verb(
      socket,
      fn -> validate_args(line: line) end,
      fn subject -> Session.send_raw(subject, network_id, line) end
    )
  end

  # C1.4 — open a DM (query) window.
  #
  # Payload: `%{"network_id" => integer, "target_nick" => string}`.
  # Delegates to `QueryWindows.open/4` (idempotent via unique idx).
  # After the DB upsert, QueryWindows.open/4 broadcasts the updated
  # `query_windows_list` on Topic.user/1 — all connected tabs of this
  # subject (user OR visitor) receive the push and update their window
  # list. Visitor parity (V2 cluster, 2026-05-15) — visitor sockets get
  # the same path; row lands under `query_windows.visitor_id` per V1's
  # XOR FK shape.
  defp do_handle_in(
         "open_query_window",
         %{"network_id" => network_id, "target_nick" => target_nick},
         socket
       )
       when is_integer(network_id) and is_binary(target_nick) do
    user_name = socket.assigns.user_name

    with {:ok, _} <- validate_args(nick: target_nick),
         {:ok, subject} <- resolve_subject(user_name),
         {:ok, _} <- QueryWindows.open(subject, network_id, target_nick, user_name) do
      {:reply, :ok, socket}
    else
      {:error, :invalid_nick} -> {:reply, {:error, %{error: "invalid_nick"}}, socket}
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      {:error, _} -> {:reply, {:error, %{error: "open_failed"}}, socket}
    end
  end

  # C1.2 — close a DM (query) window.
  #
  # Payload: `%{"network_id" => integer, "target_nick" => string}`.
  # Delegates to `QueryWindows.close/4` (idempotent — returns :ok
  # whether or not the row existed). After the DB delete, broadcasts
  # the updated `query_windows_list` on Topic.user/1. Visitor parity
  # per V2 — visitor sockets close visitor-FK rows.
  defp do_handle_in(
         "close_query_window",
         %{"network_id" => network_id, "target_nick" => target_nick},
         socket
       )
       when is_integer(network_id) and is_binary(target_nick) do
    user_name = socket.assigns.user_name

    with {:ok, _} <- validate_args(nick: target_nick),
         {:ok, subject} <- resolve_subject(user_name),
         :ok <- QueryWindows.close(subject, network_id, target_nick, user_name) do
      # UX-3 Z2 (2026-05-18): closing a query window makes its
      # scrollback (any peer DM rows) archive-eligible — list_archive/3
      # excludes open query targets via the `active_keyset`. Without
      # this broadcast, connected cic tabs only learn about the new
      # archive entry on next page reload. Best-effort slug lookup;
      # silent-skip on unknown network (extremely defensive — caller
      # already verified network_id implicitly via the close path).
      case Networks.get_network(network_id) do
        %Network{slug: slug} ->
          :ok =
            Grappa.PubSub.broadcast_event(
              Topic.user(user_name),
              ScrollbackWire.archive_changed_payload(slug)
            )

        nil ->
          :ok
      end

      {:reply, :ok, socket}
    else
      {:error, :invalid_nick} -> {:reply, {:error, %{error: "invalid_nick"}}, socket}
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      # #523/#518 — transient DB saturation on the delete degrades to a clean
      # channel error reply instead of crashing the socket with a raised busy.
      {:error, :db_unavailable} -> {:reply, {:error, %{error: "close_failed"}}, socket}
    end
  end

  # ---------------------------------------------------------------------------
  # C8 — /watch /highlight watchlist verbs
  #
  # Three action heads (add / del / list) for managing the per-subject
  # highlight watchlist stored in `user_settings`. Visitors lifted to
  # first-class subjects (V4 visitor-parity, 2026-05-15) — the bare-id
  # `Grappa.Subject.t()` tuple lives on the socket as
  # `:current_subject` so each arm dispatches straight to
  # `UserSettings.get_highlight_patterns/1`,
  # `UserSettings.add_highlight_pattern/2` or
  # `UserSettings.remove_highlight_pattern/2`. All heads reply with
  # `{:ok, %{patterns: [...]}}` on success or `{:error, %{error: ...}}` on
  # failure, matching the `away` handler's reply-shape convention.
  #
  # Forward-only per spec #19: changing the watchlist does NOT re-aggregate
  # past mentions. New patterns apply to incoming traffic and the NEXT
  # back-from-away aggregation only.
  # ---------------------------------------------------------------------------

  # /watch list  →  return current watchlist patterns for the subject.
  defp do_handle_in("watchlist", %{"action" => "list"}, socket) do
    subject = socket.assigns.current_subject
    patterns = UserSettings.get_highlight_patterns(subject)
    {:reply, {:ok, %{patterns: patterns}}, socket}
  end

  # /watch add <pattern>  →  add pattern to watchlist (idempotent — dup is no-op success).
  defp do_handle_in("watchlist", %{"action" => "add", "pattern" => pattern}, socket)
       when is_binary(pattern) do
    watchlist_add(socket.assigns.current_subject, pattern, socket)
  end

  # /watch del <pattern>  →  remove pattern from watchlist.
  # Returns {:error, :not_found} when the pattern is not in the list.
  defp do_handle_in("watchlist", %{"action" => "del", "pattern" => pattern}, socket)
       when is_binary(pattern) do
    watchlist_del(socket.assigns.current_subject, pattern, socket)
  end

  # #364 web/S3 — terminal catch-all for any inbound frame that matched no
  # specific clause above: an unknown event name, or a KNOWN event carrying a
  # wrong-typed field that fails its guard (e.g. a string `network_id`
  # against the `is_integer(network_id)` guard). Without this clause Phoenix's
  # default `handle_in/3` raises FunctionClauseError and crashes the channel
  # pid, so a hostile or buggy cic can repeatedly take down its own socket
  # and flood operator crash reports. Reply a typed error rather than crash,
  # mirroring AdminChannel's documented catch-all posture.
  defp do_handle_in(_, _, socket) do
    {:reply, {:error, %{error: "unknown_event"}}, socket}
  end

  # #1770 (item 2 of #363) — `client_closing` also arms the incognito fast
  # close for a VISITOR. Closing the PWA on an incognito session is meant to
  # be a `/quit`; before this it only flipped presence to hidden and the row
  # survived until the 1h linger elapsed.
  #
  # The channel routes and nothing else. Every gate that decides whether
  # anything is wiped — incognito? anon? any socket left once the grace
  # elapses? — lives in `Reaper.close_incognito/1`, re-derived there at the
  # far end of the grace. Routing on the subject KIND is the one fact this
  # frame holds without a query: `current_subject` is the bare-id tuple, so
  # reading `incognito` here would cost a DB read on the closing tab's last
  # breath AND fork the policy across two modules. A non-incognito visitor is
  # armed too, and abstains there.
  #
  # Lives down here rather than beside its caller because the `do_handle_in/3`
  # clauses must stay contiguous — splitting them is a compiler warning, and
  # `--warnings-as-errors` makes it a red.
  @spec arm_incognito_close(Grappa.Subject.t()) :: :ok
  defp arm_incognito_close({:visitor, visitor_id}), do: Reaper.client_closing(visitor_id)
  defp arm_incognito_close({:user, _}), do: :ok

  # Watchlist add helper — extracted to keep handle_in nesting ≤ 2 levels.
  # The read-modify-write is one `update_data/2` transaction inside
  # `UserSettings.add_highlight_pattern/2` (#2755): reading the list here and
  # writing it there let a concurrent add drop this one's pattern, and cost
  # two Repo calls in sequence.
  @spec watchlist_add(Grappa.Subject.t(), String.t(), Phoenix.Socket.t()) ::
          {:reply, {:ok, map()} | {:error, map()}, Phoenix.Socket.t()}
  defp watchlist_add(subject, pattern, socket) do
    case UserSettings.add_highlight_pattern(subject, pattern) do
      {:ok, patterns} -> {:reply, {:ok, %{patterns: patterns}}, socket}
      {:error, _} -> {:reply, {:error, %{error: "save_failed"}}, socket}
    end
  end

  # Watchlist del helper — same one-transaction shape as add (#2755).
  @spec watchlist_del(Grappa.Subject.t(), String.t(), Phoenix.Socket.t()) ::
          {:reply, {:ok, map()} | {:error, map()}, Phoenix.Socket.t()}
  defp watchlist_del(subject, pattern, socket) do
    case UserSettings.remove_highlight_pattern(subject, pattern) do
      {:ok, patterns} -> {:reply, {:ok, %{patterns: patterns}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{error: "not_found"}}, socket}
      {:error, _} -> {:reply, {:error, %{error: "save_failed"}}, socket}
    end
  end

  # Pushes the user-level snapshot: query_windows_list (per-user state
  # not covered by any channel-topic snapshot).
  #
  # Pre-CP22 also pushed `push_all_topics_and_modes/2` (topic + modes
  # for every joined channel) on the user socket. That was legacy
  # backfill from when cic polled REST for those fields. cic now joins
  # each per-channel topic and `push_channel_snapshot/2` (the
  # `:after_join` clause for `{:channel, ...}`) covers topic + modes +
  # members + window_state for that channel — the user-topic backfill
  # was producing duplicate events that cic dropped as malformed
  # (`[userTopic] dropped malformed payload {kind: 'topic_changed', …}`)
  # because `WireUserEvent` doesn't list per-channel kinds. Removed.
  @spec push_user_snapshot(String.t(), Phoenix.Socket.t()) :: :ok
  defp push_user_snapshot(user_name, socket) do
    push_bundle_hash(socket)
    push_server_settings(socket)

    case resolve_subject(user_name) do
      {:ok, subject} ->
        push_query_windows_list(subject, socket)
        push_session_snapshot(subject, socket)
        push_notify_list(subject, socket)
        push_presence_if_live(subject, socket)
        push_pairing_offer(subject, socket)

      :error ->
        :ok
    end
  end

  # Issue 2537 — the account's offered pairing, the same payload its live
  # push carried: that push went out once, at the open, and a device that
  # logs in meanwhile (the usual order: "add a device" on the phone, then the
  # login on the PC) would otherwise never hear of it.
  @spec push_pairing_offer(Session.subject(), Phoenix.Socket.t()) :: :ok
  defp push_pairing_offer(subject, socket) do
    case E2ePairing.offer(subject) do
      nil -> :ok
      r -> push(socket, "event", E2ePairingWire.offered_payload(r))
    end

    :ok
  end

  # #229/#249/#482: seed the per-session user-topic cold-WS-subscribe state in
  # ONE per-network round-trip — the umode set (`umode_changed`, #229), the
  # server-advertised supported umodes (`supported_umodes_changed`, #249), and
  # every `:invited` window (`window_invited`, #482). All three are per-session
  # and reachable with ZERO joined channels, so they ride the user topic — NOT
  # the per-channel snapshot (#216's isupport uses that; `to_wire/3` excludes
  # `:invited` on purpose — a user-topic payload on a per-channel topic is
  # dropped as malformed). Folded behind a SINGLE `Session.session_snapshot/2`
  # call so this login hot path makes ONE blocking GenServer.call per network
  # instead of three serial ones: #482's first cut added a third call here and
  # regressed user-topic broadcast latency under concurrent WS load (two
  # broadcast-timing e2e specs went red on the shared session's deepened
  # mailbox).
  #
  # Each push reuses the SAME Wire verb the live broadcast emits (221 / 004 /
  # `{:invited, _}`), so cic's dispatch never branches on snapshot-vs-event;
  # this just closes the always-on-session race where those fired long before
  # the client subscribed. `session_snapshot` only misses on
  # `{:error, :no_session}` (parked/failed) — cic keeps its empty defaults
  # until a session is live. Best-effort: one network's failure must not
  # disturb the others (each network resolved independently).
  @spec push_session_snapshot(Session.subject(), Phoenix.Socket.t()) :: :ok
  defp push_session_snapshot(subject, socket) do
    for %Network{} = network <- Networks.Credentials.list_networks_for_subject(subject) do
      case Session.session_snapshot(subject, network.id) do
        {:ok, snapshot} ->
          push(socket, "event", SessionWire.umode_changed(network.id, snapshot.umodes))

          push(
            socket,
            "event",
            SessionWire.supported_umodes_changed(network.id, snapshot.supported_umodes)
          )

          # #388 — the normalized services-identity verdict, reusing the same
          # Wire verb the live edge emits so cic's dispatch never branches on
          # snapshot-vs-event.
          push(
            socket,
            "event",
            SessionWire.session_identity_changed(
              network.id,
              snapshot.identified,
              snapshot.account
            )
          )

          Enum.each(snapshot.invited_windows, &push(socket, "event", &1))

          # issue 2323 — the `:kicked` / `:failed` windows, same gap: the
          # channel is gone from `GET /channels` unless autojoin lists it, so
          # a client that reloads never subscribes per-channel to it and the
          # per-channel snapshot that would carry the state never runs. The
          # greyed row comes back only if the user topic says so.
          Enum.each(snapshot.rejected_windows, &push(socket, "event", &1))

          # issue 2089 — the DCC consent banners, same treatment and same
          # reason as the invited windows above: the live `dcc_offer` is
          # broadcast once, PubSub does not replay, and a reload would
          # otherwise leave a file being held for the operator that nothing
          # on screen mentions.
          #
          # The payloads come from the SAME `Session.Wire.dcc_offer/6`
          # expression the live event used, so a banner drawn from this
          # snapshot cannot differ from the one the event drew. Pushed per
          # payload rather than as one list frame, because a client that
          # already handles the live kind needs no second code path —
          # `GET /networks/:network_id/dcc_offers` is the REST twin of this
          # fact for a client that is not on the socket yet.
          Enum.each(snapshot.held_dcc_offers, &push(socket, "event", &1))

          # #1255 — the per-network ISUPPORT capability set + frame budget.
          # Lives HERE, not on the per-channel snapshot where #216 first put
          # it: the payload is keyed by `network_id` and describes the
          # network, so a client in ten channels was receiving ten identical
          # copies of it.
          #
          # The stronger claim — that a client in NO channel received none —
          # was measured and is FALSE, so it is recorded here rather than
          # repeated: cic joins two channel-SHAPED topics with zero channels,
          # the own-nick DM listener and the `$server` pseudo-window, and
          # `$server` is wired to the ordinary channel handler, which seeds
          # the table. The per-channel replay therefore did reach such a
          # client — by way of an unrelated pseudo-window's topic join that
          # nobody had declared a contract, and that no test held still.
          # Making a per-network fact ride the per-network topic is what
          # turns that accident into something stated.
          push(
            socket,
            "event",
            SessionWire.isupport_changed(network.id, snapshot.isupport, snapshot.linelen)
          )

        {:error, _} ->
          :ok
      end
    end

    :ok
  end

  # CP23 S4 B4 — push the deployed cic bundle hash on user-topic join so
  # cic can compare against `bootBundleHash` (the hash baked into the
  # html the browser loaded) and surface a refresh banner on mismatch.
  # `nil` (no bundle on disk yet — dev without a cic build, prod before
  # the first cicchetto-build oneshot) is silently skipped: cic has
  # nothing to compare against.
  @spec push_bundle_hash(Phoenix.Socket.t()) :: :ok
  defp push_bundle_hash(socket) do
    case CicBundle.current_hash() do
      nil -> :ok
      hash -> push(socket, "event", CicWire.bundle_hash(hash, CicBundle.current_version()))
    end
  end

  # UX-6-B2 (2026-05-21) — push the current operator-visible server
  # settings on user-topic join so cic's reactive
  # `serverSettings()` signal is populated before the first
  # ComposeBox render reads `activeHost()`. Parity with
  # `push_bundle_hash/1`: same after-join slot, same wire-module-
  # owned payload shape, same fan-out target (per-user topic).
  # Cold-WS-subscribe parity with the put-time fan-out from
  # `Admin.SettingsController.update/2`.
  @spec push_server_settings(Phoenix.Socket.t()) :: :ok
  defp push_server_settings(socket) do
    payload = ServerSettingsWire.server_settings_changed(ServerSettings.public_view())
    push(socket, "event", payload)
    :ok
  end

  # Pushes cached topic_changed + channel_modes_changed for a single channel.
  # CP15 B3: also pushes cached members_seeded + window_state to close the
  # deploy-reconnect race — cic reconnects to a session whose original
  # broadcasts already fired before the WS subscribe, so without these
  # the members pane stays empty and the window stays in :pending.
  #
  # Visitor parity (2026-05-27): `user_name` carries `"visitor:" <> id`
  # for visitor sockets — delegate to `resolve_subject/1` so both
  # subject kinds replay the cold snapshot. Pre-fix only the user
  # branch ran (`safe_get_user/1` raised `Ecto.NoResultsError` on the
  # `"visitor:"` prefix and was rescued to `:error`), so visitors who
  # WS-subscribed after the upstream JOIN's NAMES landed never saw the
  # members list — the broadcast had already fired with no subscribers.
  @spec push_channel_snapshot(String.t(), Phoenix.Socket.t()) :: :ok
  defp push_channel_snapshot(channel, socket) do
    case socket.assigns.channel_context do
      {:ok, {subject, %Network{} = network}} ->
        push_topic_if_cached(subject, network, channel, socket)
        push_modes_if_cached(subject, network, channel, socket)
        push_members_if_seeded(subject, network, channel, socket)
        push_window_state_if_known(subject, network, channel, socket)

      :error ->
        :ok
    end
  end

  # Pushes query_windows_list for `subject`. Wire-rendering AND envelope-
  # construction delegated to `Grappa.QueryWindows.Wire` so the after_join
  # push and the per-mutation `broadcast_windows_list` (fired from
  # `QueryWindows.open/4` / `.close/4`) share one shape — and crucially
  # one Jason-encodable form. A struct-shaped payload crashes the channel
  # during fan-out (`%Window{}` doesn't derive Jason.Encoder), which in
  # turn loses any subsequent push on the same channel ref.
  @spec push_query_windows_list(Session.subject(), Phoenix.Socket.t()) :: :ok
  defp push_query_windows_list(subject, socket) do
    payload =
      subject
      |> QueryWindows.list_for_subject()
      |> QueryWindows.Wire.render_grouped()
      |> QueryWindows.Wire.windows_list_payload()

    push(socket, "event", payload)
  end

  # #247 — pushes the full notify watch list on user-topic join, same
  # full-list-snapshot contract as query_windows_list (cic setState,
  # no delta tracking). Envelope owned by `Grappa.Notify.Wire`, shared
  # with the per-mutation broadcast fired from the Notify context.
  @spec push_notify_list(Session.subject(), Phoenix.Socket.t()) :: :ok
  defp push_notify_list(subject, socket) do
    payload =
      subject
      |> Notify.list_for_subject()
      |> Notify.Wire.render_grouped()
      |> Notify.Wire.notify_list_payload()

    push(socket, "event", payload)
  end

  # #247 — snapshot-on-attach for /notify presence dots: one
  # `presence_snapshot` push per bound network with a live session.
  # Mirrors `push_session_snapshot/2` (same per-network fan-out, same
  # best-effort contract — a parked/failed network is skipped and cic
  # keeps unknown dots until the session comes up). Empty maps are
  # skipped: no watch list means nothing to paint.
  @spec push_presence_if_live(Session.subject(), Phoenix.Socket.t()) :: :ok
  defp push_presence_if_live(subject, socket) do
    for %Network{} = network <- Networks.Credentials.list_networks_for_subject(subject) do
      case Session.presence_snapshot(subject, network.id) do
        {:ok, map} when map_size(map) > 0 ->
          push(socket, "event", SessionWire.presence_snapshot(network.id, map))

        _ ->
          :ok
      end
    end

    :ok
  end

  @spec push_topic_if_cached(Session.subject(), Network.t(), String.t(), Phoenix.Socket.t()) :: :ok
  defp push_topic_if_cached(subject, %Network{} = network, channel, socket) do
    case Session.get_topic(subject, network.id, channel) do
      {:ok, entry} ->
        push(socket, "event", SessionWire.topic_changed(network.slug, channel, entry))

      {:error, _} ->
        :ok
    end
  end

  @spec push_modes_if_cached(Session.subject(), Network.t(), String.t(), Phoenix.Socket.t()) :: :ok
  defp push_modes_if_cached(subject, %Network{} = network, channel, socket) do
    case Session.get_channel_modes(subject, network.id, channel) do
      {:ok, entry} ->
        push(socket, "event", SessionWire.channel_modes_changed(network.slug, channel, entry))

      {:error, _} ->
        :ok
    end
  end

  # CP15 B3: pushes the cached members list for the channel as a
  # `members_seeded` event, mirroring the broadcast emitted by the 366
  # RPL_ENDOFNAMES apply_effects arm. Closes the deploy-reconnect race
  # where cic subscribes after the original broadcast fired.
  #
  # CP24 bucket E web/S8: skip the cold-snapshot push when the
  # server reports `:uninitialized` (joined but pre-NAMES, OR not
  # joined). cic's MembersPane spinner stays visible — the
  # canonical 366-driven `members_seeded` broadcast lands later.
  # An empty list (`{:ok, []}` post-S8) is a real "NAMES emitted
  # zero members" signal and IS pushed so cic flips from
  # "loading…" to "no members".
  @spec push_members_if_seeded(Session.subject(), Network.t(), String.t(), Phoenix.Socket.t()) ::
          :ok
  defp push_members_if_seeded(subject, %Network{} = network, channel, socket) do
    case Session.list_members(subject, network.id, channel) do
      {:ok, :uninitialized} ->
        :ok

      {:ok, members} when is_list(members) ->
        push(socket, "event", SessionWire.members_seeded(network.slug, channel, members))

      {:error, _} ->
        :ok
    end
  end

  # CP15 B3: pushes the snapshot-ready window-state payload assembled by
  # `Session.get_window_state/3`. Payload is byte-identical to the
  # event-time broadcast for the same kind so cic's renderer doesn't
  # branch on snapshot-vs-event origin. Closes the deploy-reconnect race
  # where cic stays in :pending after subscribing to a session whose
  # :joined / :failed / :kicked broadcast already fired.
  @spec push_window_state_if_known(
          Session.subject(),
          Network.t(),
          String.t(),
          Phoenix.Socket.t()
        ) :: :ok
  defp push_window_state_if_known(subject, %Network{} = network, channel, socket) do
    case Session.get_window_state(subject, network.id, channel) do
      {:ok, payload} ->
        push(socket, "event", payload)

      {:error, _} ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # CP24 bucket E web/S7: per-arg IRC-shape validator used by every
  # `handle_in/3` clause that accepts `channel`, `nick`, `nicks`, or
  # `mask` payload fields. Reject the FIRST malformed token with a
  # tagged tuple — `else` arms in `dispatch_*_verb/3` map by tag.
  #
  # Why a list-of-pairs and not separate predicates: every Channel
  # `handle_in/3` clause already carries a small fixed set of
  # IRC-shape args. A single validator gates the whole set with one
  # function call (`validate_args(channel: chan, nicks: nicks)`)
  # instead of a per-arg `with` chain. Order is the caller's order
  # — first failure wins. For `nicks: [...]` the FIRST malformed
  # nick wins.
  #
  # Tags chosen for stability over the cic surface:
  # `:invalid_channel` → bad channel name; `:invalid_nick` → bad
  # nickname; `:invalid_mask` → CRLF/NUL in a mask token (RFC 2812
  # `mask` syntax is permissive — the only inviolable property is
  # line-safety); `:invalid_line` → CRLF/NUL in a free-form text
  # token (kick reason, topic body).
  @typep validate_arg ::
           {:channel, String.t()}
           | {:nick, String.t()}
           | {:nicks, [String.t()]}
           | {:mask, String.t()}
           # #1251 — a type-A channel list-mode letter. The VALUE arrives
           # from a client frame, so the clause still guards `is_binary`:
           # this type is the caller contract, not a runtime guarantee.
           | {:list_mode, String.t()}
           | {:who_target, String.t()}
           | {:line, String.t()}
           | {:oper_token, String.t()}
           | {:server, String.t()}
           | {:params, [String.t()]}

  @spec validate_args([validate_arg()]) ::
          {:ok, :ok}
          | {:error, :invalid_channel | :invalid_nick | :invalid_mask | :invalid_line}
  # #374/#992 — the optional `<target>` of /motd and /admin. Absent (nil) →
  # the bare verb, no validation. Present → a single wire token (same
  # `{:server, _}` gate WHOIS/STATS use). A non-binary target (malformed
  # client) is rejected loudly, never silently downgraded to the bare verb.
  #
  # One validator, both verbs: upstream they are the SAME argument — bahamut
  # routes `m_motd` and `m_admin` through one `hunt_server` call each, with
  # the server name in the same slot.
  defp validate_server_target(nil), do: {:ok, :ok}
  defp validate_server_target(target) when is_binary(target), do: validate_args(server: target)
  defp validate_server_target(_), do: {:error, :invalid_line}

  # #238 — /links [<mask>]. nil = full mesh (bare LINKS); a binary mask is
  # gated as a single wire token (reuses the `:server` validator →
  # `safe_oper_token?/1`), mirroring /motd's optional target.
  defp validate_links_mask(nil), do: {:ok, :ok}
  defp validate_links_mask(mask) when is_binary(mask), do: validate_args(server: mask)
  defp validate_links_mask(_), do: {:error, :invalid_line}

  # #571 — /lusers [<mask> [<server>]] (RFC 2812 §3.4.2). Both optional; each
  # binary token is gated as a single wire token (reuses the `:server`
  # validator → `safe_oper_token?/1`), mirroring /motd's target + /links' mask.
  # `<server>` is positional AFTER `<mask>`, so a server with no mask cannot be
  # framed and is rejected rather than silently dropped.
  defp validate_lusers_args(nil, nil), do: {:ok, :ok}
  defp validate_lusers_args(mask, nil) when is_binary(mask), do: validate_args(server: mask)

  defp validate_lusers_args(mask, server) when is_binary(mask) and is_binary(server),
    do: validate_args(server: mask, server: server)

  defp validate_lusers_args(_, _), do: {:error, :invalid_line}

  # #606 — the WHOIS request origin the query rail tags its auto-fetch with.
  # Untrusted client token, so ONLY the exact "rail" string opts into rail
  # routing; absent / unknown / "user" all normalize to the :user default
  # (an old client that never sends the key keeps working unchanged).
  defp normalize_whois_origin(%{"source" => "rail"}), do: :rail
  defp normalize_whois_origin(_), do: :user

  defp validate_args([]), do: {:ok, :ok}

  defp validate_args([{:channel, value} | rest]) do
    if Identifier.valid_channel?(value),
      do: validate_args(rest),
      else: {:error, :invalid_channel}
  end

  # issue 2599 — every `:nick` / `:nicks` arg names SOMEBODY ELSE (a kick,
  # op or whois target, a query peer), so it takes the nick the upstream
  # allows, not the portable charset we register with.
  defp validate_args([{:nick, value} | rest]) do
    if Identifier.wire_nick?(value),
      do: validate_args(rest),
      else: {:error, :invalid_nick}
  end

  defp validate_args([{:nicks, []} | _]), do: {:error, :invalid_nick}

  defp validate_args([{:nicks, list} | rest]) when is_list(list) do
    if Enum.all?(list, &Identifier.wire_nick?/1),
      do: validate_args(rest),
      else: {:error, :invalid_nick}
  end

  # #1251 — a type-A channel list-mode letter off a client frame. SHAPE gate
  # only: exactly one ASCII letter, so a multi-token value can never forge
  # extra MODE arguments (and a non-binary from a hand-rolled client can
  # never reach the `is_binary` guards downstream). WHICH letters this
  # network supports is a 005 question, answered in `Session.Server` against
  # `ISupport.chanmodes.a` — `:invalid_line` is the shape refusal,
  # `:unsupported_list_mode` the semantic one.
  defp validate_args([{:list_mode, value} | rest]) do
    if is_binary(value) and value =~ ~r/\A[A-Za-z]\z/,
      do: validate_args(rest),
      else: {:error, :invalid_line}
  end

  defp validate_args([{:mask, value} | rest]) do
    if Identifier.safe_line_token?(value) and value != "",
      do: validate_args(rest),
      else: {:error, :invalid_mask}
  end

  # #221/#540 — /who args: a channel, a host/nick mask (RFC 2812 §3.6.1), OR
  # bahamut's extended-WHO flag args (`+s <server>`, `+A <away>`, `+c <chan>`,
  # `+H <maxhits>`). #540 widened the gate from `safe_oper_token?/1` (single
  # token, no spaces) to `safe_line_token?/1` + non-empty, mirroring
  # `Client.send_who/2`: a space is a legitimate WHO arg separator now, so
  # only CRLF (command injection) and NUL (framing) are rejected.
  # `:invalid_mask` stays the surfaced error class.
  defp validate_args([{:who_target, value} | rest]) do
    if Identifier.safe_line_token?(value) and value != "",
      do: validate_args(rest),
      else: {:error, :invalid_mask}
  end

  defp validate_args([{:line, value} | rest]) do
    if Identifier.safe_line_token?(value),
      do: validate_args(rest),
      else: {:error, :invalid_line}
  end

  defp validate_args([{:oper_token, value} | rest]) do
    if Identifier.safe_oper_token?(value),
      do: validate_args(rest),
      else: {:error, :invalid_line}
  end

  # #198 — WHOIS target-server: a single whitespace-delimited routing slot
  # (server name like `irc.azzurra.org` or a nick whose server answers).
  # Same single-token semantics as an OPER field, so it shares the
  # `safe_oper_token?/1` predicate (non-empty, no whitespace/CRLF/NUL) — a
  # multi-token or CRLF-bearing value would splice extra wire slots or
  # inject a follow-up command.
  defp validate_args([{:server, value} | rest]) do
    if Identifier.safe_oper_token?(value),
      do: validate_args(rest),
      else: {:error, :invalid_line}
  end

  defp validate_args([{:params, list} | rest]) when is_list(list) do
    if Enum.all?(list, &Identifier.safe_line_token?/1),
      do: validate_args(rest),
      else: {:error, :invalid_line}
  end

  @spec safe_get_user(String.t()) :: {:ok, Accounts.User.t()} | :error
  defp safe_get_user(user_name) do
    user = Accounts.get_user_by_name!(user_name)
    {:ok, user}
  rescue
    Ecto.NoResultsError -> :error
  end

  @spec authorize(Topic.parsed(), Phoenix.Socket.t()) :: :ok | {:error, :forbidden}
  defp authorize(parsed, socket) do
    if Topic.user_of(parsed) == socket.assigns.user_name do
      :ok
    else
      {:error, :forbidden}
    end
  end

  # HIGH-19 (no-silent-drops B6.9a 2026-05-14): inline body cap wrapper
  # for ops verbs that thread free-form text upstream (kick reason,
  # umode/mode modes string). Pre-checks `BodyLimit.check/1` before
  # `dispatch_subject_verb/3`; oversize input replies `body_too_large`
  # without ever entering the with chain. Dialyzer's success-typing
  # narrows the with-chain `else` arms based on actual reachable
  # validator outputs, so adding a `:body_too_large` arm to
  # `dispatch_subject_verb`'s `else` triggers `pattern_match never matches`
  # — the explicit pre-check side-steps that and keeps the with chain
  # focused on identifier-shape validation.
  @spec with_body_check(
          Phoenix.Socket.t(),
          binary(),
          (-> {:reply, term(), Phoenix.Socket.t()})
        ) :: {:reply, term(), Phoenix.Socket.t()}
  defp with_body_check(socket, body, dispatch_thunk) when is_binary(body) do
    case BodyLimit.check(body) do
      :ok -> dispatch_thunk.()
      {:error, :body_too_large} -> {:reply, {:error, %{error: "body_too_large"}}, socket}
    end
  end

  # Extracted from `handle_in("topic_set", ...)` to keep that clause
  # below Credo's nesting depth gate after the `with_body_check`
  # wrapper landed (HIGH-19).
  @spec topic_set_dispatch(
          Phoenix.Socket.t(),
          String.t(),
          integer(),
          String.t(),
          String.t()
        ) :: {:reply, term(), Phoenix.Socket.t()}
  defp topic_set_dispatch(socket, user_name, network_id, channel, text) do
    with {:ok, _} <- validate_args(channel: channel, line: text),
         {:ok, subject} <- resolve_subject(user_name),
         :ok <- Session.send_topic(subject, network_id, channel, text) do
      {:reply, :ok, socket}
    else
      {:error, :invalid_channel} -> {:reply, {:error, %{error: "invalid_channel"}}, socket}
      {:error, :invalid_line} -> {:reply, {:error, %{error: "invalid_line"}}, socket}
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      {:error, :no_session} -> {:reply, {:error, %{error: "no_session"}}, socket}
      {:error, :not_registered} -> {:reply, {:error, %{error: "not_registered"}}, socket}
      {:error, _} -> {:reply, {:error, %{error: "persist_failed"}}, socket}
    end
  end

  # #364 web/S2 — boundary validation for the OPTIONAL `origin_window`
  # payload field. `origin_window` is the cicchetto window that originated
  # the /away command, used to route the 305/306 reply numerics back. It
  # is a wire-untrusted field: a legit client omits it (→ `nil`, the
  # pre-C-bucket path) or sends a map; a hostile/buggy client sending a
  # string/number/list must be rejected here, not passed to
  # `dispatch_set_away/4`/`dispatch_unset_away/3` (whose only clauses are
  # `nil` and `is_map/1`) where a non-map raises FunctionClauseError and
  # kills the channel pid. Mirrors the sibling "visibility" handler's
  # reject-loudly posture.
  @spec validate_origin_window(map()) :: {:ok, map() | nil} | {:error, :invalid_payload}
  defp validate_origin_window(payload) do
    case Map.get(payload, "origin_window") do
      nil -> {:ok, nil}
      m when is_map(m) -> {:ok, m}
      _ -> {:error, :invalid_payload}
    end
  end

  # Extracted from `handle_in("away", action: "set", ...)` to keep
  # that clause below Credo's nesting depth gate after the
  # `with_body_check` wrapper landed (HIGH-19).
  @spec away_set_dispatch(
          Phoenix.Socket.t(),
          String.t(),
          String.t(),
          map() | nil
        ) :: {:reply, term(), Phoenix.Socket.t()}
  defp away_set_dispatch(socket, slug, reason, origin_window) do
    with {:ok, subject} <- resolve_subject(socket.assigns.user_name),
         {:ok, %Network{} = network} <- Networks.get_network_by_slug(slug),
         :ok <- dispatch_set_away(subject, network, reason, origin_window) do
      {:reply, :ok, socket}
    else
      :error -> {:reply, {:error, %{error: "user_not_found"}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{error: "network_not_found"}}, socket}
      {:error, :no_session} -> {:reply, {:error, %{error: "no_session"}}, socket}
      {:error, :invalid_line} -> {:reply, {:error, %{error: "invalid_reason"}}, socket}
    end
  end

  # The SOLE dispatch path for every `handle_in/3` verb — read queries
  # (whois/who/names/banlist/lusers/whowas), the state-mutating channel
  # ops (op/deop/voice/devoice/kick/ban/unban/umode/mode/topic_set/
  # topic_clear), `/invite`, `/oper`, and the `/raw` escape hatch. It
  # resolves the socket's identity into a `t:Grappa.Session.subject/0`
  # tagged tuple via `resolve_subject/1` — `{:user, id}` for an
  # authenticated user (loaded via `safe_get_user/1`), `{:visitor, id}`
  # for a visitor (id extracted from the `"visitor:<uuid>"` `user_name`
  # assigned by `UserSocket.connect/3`). The thunk receives the subject
  # and dispatches to a `Session.send_*` facade that already accepts
  # `subject()`. There is NO identity gate: visitors and users route
  # identically (#153) — the upstream IRC server (O:lines, channel-op
  # status, services) is the real authority. The only reject-on-identity
  # path is `:error` → `user_not_found` (a deleted-user-row race), and
  # `{:error, :no_session}` when no live `Session.Server` owns the
  # subject.
  #
  # CP24 bucket E web/S7: the arity-3 shape runs an inbound IRC-shape
  # validator BEFORE resolution + dispatch. Defense in depth at the
  # outer untrusted boundary — a hostile cic instance (or compromised
  # user) cannot inject malformed/CRLF/NUL IRC tokens into a channel
  # send via WS, even if the upstream `Identifier` gate ever loosens.
  # The tagged-tuple atoms (`:invalid_channel` / `:invalid_nick` /
  # `:invalid_mask` / `:invalid_line`) map in the `else` arms to a
  # stable cicchetto-facing reason string.
  @spec dispatch_subject_verb(
          Phoenix.Socket.t(),
          (-> {:ok, term()} | {:error, atom()}),
          (Session.subject() -> :ok | {:error, atom()})
        ) :: {:reply, :ok | {:error, map()}, Phoenix.Socket.t()}
  defp dispatch_subject_verb(socket, validate_thunk, thunk) do
    user_name = socket.assigns.user_name

    with {:ok, _} <- validate_thunk.(),
         {:ok, subject} <- resolve_subject(user_name),
         :ok <- thunk.(subject) do
      {:reply, :ok, socket}
    else
      {:error, :invalid_channel} ->
        {:reply, {:error, %{error: "invalid_channel"}}, socket}

      {:error, :invalid_nick} ->
        {:reply, {:error, %{error: "invalid_nick"}}, socket}

      {:error, :invalid_mask} ->
        {:reply, {:error, %{error: "invalid_mask"}}, socket}

      {:error, :invalid_line} ->
        {:reply, {:error, %{error: "invalid_line"}}, socket}

      :error ->
        {:reply, {:error, %{error: "user_not_found"}}, socket}

      {:error, :no_session} ->
        {:reply, {:error, %{error: "no_session"}}, socket}

      # #513b — a 2nd /links issued while a FRESH request is still in flight
      # is REFUSED, not clobbered (Session.Server gates re-priming of the
      # links_pending accumulator on a monotonic `requested_at`), so the 1st
      # bundle survives. Surface the typed `links_in_flight` token so cic
      # shows "network map already loading" — routing it through the catch-all
      # below would both lie (`upstream_unavailable`) and, per the
      # ErrorTokensDrift pin, leave `channel_error_token/0` declaring a token
      # nothing ever emits.
      {:error, :links_in_flight} ->
        {:reply, {:error, %{error: "links_in_flight"}}, socket}

      # #1251 — the list-mode query was refused BEFORE the wire: the letter
      # is not in this network's 005 type-A set (or grappa knows no numeric
      # pair for it). Typed for the same reason as `links_in_flight` above:
      # the catch-all's `upstream_unavailable` would lie about a request
      # that never left the building.
      {:error, :unsupported_list_mode} ->
        {:reply, {:error, %{error: "unsupported_list_mode"}}, socket}

      # #581 recover gating (Session.recover_identity/2). A missing live
      # pid is the same "no upstream to act against" as `no_session`; a
      # user subject reaching the visitor-only verb is `forbidden`. The
      # rest are truthful recover-specific tokens cic's
      # `friendlyChannelError` maps (and `/recover` reports
      # `nothing_to_recover` as its "nothing to do" outcome).
      {:error, :not_connected} ->
        {:reply, {:error, %{error: "no_session"}}, socket}

      # issue 2728 — refused before any write: the network has not
      # registered us yet. Not `upstream_unavailable` (the catch-all below):
      # nothing upstream failed, and the same verb succeeds after 001.
      {:error, :not_registered} ->
        {:reply, {:error, %{error: "not_registered"}}, socket}

      {:error, :not_visitor} ->
        {:reply, {:error, %{error: "forbidden"}}, socket}

      {:error, :nothing_to_recover} ->
        {:reply, {:error, %{error: "nothing_to_recover"}}, socket}

      {:error, :already_identified} ->
        {:reply, {:error, %{error: "already_identified"}}, socket}

      {:error, :in_progress} ->
        {:reply, {:error, %{error: "recovery_in_progress"}}, socket}

      # REV-F (H10, originally REV-E HIGH-1): `Session.send_*` post-U-
      # cluster CAN return `{:error, :no_socket | :closed |
      # :inet.posix()}` once a dead-socket SEND fires (the
      # `Session.send_transport_error/0` typedoc'd union). Without this
      # arm those would raise WithClauseError in the channel pid; the
      # catch-all maps any uncategorised upstream-write failure to a
      # single typed cic surface (the operator's /whois etc. gets a
      # structured reply instead of the channel dying).
      {:error, reason} ->
        Logger.warning("subject verb: upstream send failed",
          reason: inspect(reason)
        )

        {:reply, {:error, %{error: "upstream_unavailable"}}, socket}
    end
  end

  # `user_name` carries `"visitor:" <> visitor.id` for visitor sockets
  # (assigned by `UserSocket.connect/3`) and `user.name` for authenticated
  # user sockets. `Subject.from_topic_label/1` — the inverse of the
  # `topic_label/1` producer, sharing its `"visitor:"` prefix (bucket I
  # web/S7) — classifies the label; the user branch then delegates to
  # `safe_get_user/1` so a deleted-row race surfaces as `:error` →
  # `user_not_found` reply.
  @typedoc """
  #1759 — the `(subject, network)` pair a per-channel join needs, resolved
  ONCE in `join/3` and threaded to every leg that used to resolve it again.
  `:error` for an unresolvable pair (deleted user, missing network) AND for
  the user- / network-level topics, which have no channel context to resolve
  — each consumer maps it onto the fall-through it already had.
  """
  @type channel_context :: {:ok, {Session.subject(), Network.t()}} | :error

  # The ONE resolution per join. Only a per-channel topic has a pair to
  # resolve; the user- and network-level clauses of `join_reply/2` and
  # `assign_presence_suppression/4` ignore the value, so answering `:error`
  # for them costs nothing and keeps this total.
  @spec channel_context(Topic.parsed()) :: channel_context()
  defp channel_context({:channel, user_name, network_slug, _}) do
    with {:ok, subject} <- resolve_subject(user_name),
         {:ok, %Network{} = network} <- Networks.get_network_by_slug(network_slug) do
      {:ok, {subject, network}}
    else
      _ -> :error
    end
  end

  defp channel_context(_), do: :error

  @spec resolve_subject(String.t()) :: {:ok, Session.subject()} | :error
  defp resolve_subject(user_name) do
    case Subject.from_topic_label(user_name) do
      {:visitor, visitor_id} ->
        {:ok, {:visitor, visitor_id}}

      {:user, name} ->
        case safe_get_user(name) do
          {:ok, user} -> {:ok, {:user, user.id}}
          :error -> :error
        end
    end
  end

  # S4.3: dispatch set_away with or without origin_window. When origin_window
  # is nil (cicchetto didn't send it — pre-C-bucket clients), falls back to
  # the 3-arg variant that doesn't track last_command_window.
  #
  # Issue #62: `subject` is the resolved `{:user, id} | {:visitor, id}` tuple
  # from `resolve_subject/1` — the facade routes to whichever session owns it.
  @spec dispatch_set_away(Session.subject(), Network.t(), String.t(), map() | nil) ::
          :ok | {:error, :no_session | :invalid_line}
  defp dispatch_set_away(subject, %Network{} = network, reason, nil) when is_tuple(subject) do
    Session.set_explicit_away(subject, network.id, reason)
  end

  defp dispatch_set_away(subject, %Network{} = network, reason, origin_window)
       when is_tuple(subject) and is_map(origin_window) do
    Session.set_explicit_away(subject, network.id, reason, origin_window)
  end

  # S4.3: dispatch unset_away with or without origin_window.
  @spec dispatch_unset_away(Session.subject(), Network.t(), map() | nil) ::
          :ok | {:error, :no_session | :not_explicit}
  defp dispatch_unset_away(subject, %Network{} = network, nil) when is_tuple(subject) do
    Session.unset_explicit_away(subject, network.id)
  end

  defp dispatch_unset_away(subject, %Network{} = network, origin_window)
       when is_tuple(subject) and is_map(origin_window) do
    Session.unset_explicit_away(subject, network.id, origin_window)
  end
end
