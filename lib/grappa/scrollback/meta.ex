defmodule Grappa.Scrollback.Meta do
  @moduledoc """
  Custom `Ecto.Type` for the `Grappa.Scrollback.Message.meta` column.

  ## Why a custom type rather than `:map`

  The column stores event-type-specific structured fields that don't
  fit `Message.body` (KICK target nick, NICK_CHANGE new-nick, MODE arg
  list, etc.). The natural shape in Elixir is an atom-keyed map:
  `%{target: "alice"}`, not `%{"target" => "alice"}`.

  Plain `field :meta, :map` would force string keys throughout because
  Jason serializes atom keys to strings AND the round-trip via the
  sqlite TEXT column comes back string-keyed. Producers writing
  atom-keyed input would get atom-keyed maps via `Repo.insert/2`
  (in-memory struct, no round-trip) but string-keyed maps via
  `Repo.all/1` (DB round-trip). Two shapes via two paths — a footgun.

  This type closes the footgun by **always returning atom-keyed maps**
  to Elixir code, regardless of the access path:

    - `dump/1` (Elixir → DB): converts atom keys to strings for JSON
      storage. Producers can use atom keys naturally.
    - `load/1` (DB → Elixir): decodes Jason JSON to a string-keyed
      map, then re-atomizes any allowlisted key via an `Enum.find`
      lookup against `@known_keys` (see `normalize_key/1`).
    - `cast/1` (changeset cast): same atom-key normalization as
      `load/1` so the in-memory struct returned by `Repo.insert/2`
      matches the shape of subsequent fetches.

  ## Allowlist (`@known_keys`)

  The lookup is `Enum.find(@known_keys, &(Atom.to_string(&1) == k))`,
  not `String.to_existing_atom/1` — even safer. `to_existing_atom/1`
  depends on whether the atom has been seen before (a load-order
  dependency); the `Enum.find` shape is bounded by the allowlist size
  and never touches the global atom table at all. Either way, the goal
  is the same: attacker-controlled JSON can't inflate the atom table.
  Atoms are not garbage-collected and unbounded `String.to_atom` from
  external input is a known DoS vector.

  Per CLAUDE.md "atoms or @type t :: literal | literal — never
  untyped strings for closed sets," the allowlist enumerates every
  atom key any IRC event meta payload may carry. Adding a new kind
  with a new meta field requires extending this list — explicit
  central registry, not implicit drift.

  ## Strict in / lenient out (cross-infra M1)

  `cast/1` and `dump/1` REJECT non-allowlisted keys (`{:error,
  message:, invalid_keys:}` for `cast`, plain `:error` for `dump` per
  Ecto.Type's narrower contract). Producers must use only allowlisted
  keys; the changeset surfaces `[message, invalid_keys]` so the
  offending key shows up in the test failure rather than getting
  silently coerced and stored. Half-typed maps were the original bug
  class — closed-set discipline lost at the boundary.

  `load/1` stays LENIENT: unknown string keys round-trip as strings
  rather than crashing the fetch. The DB→Elixir path is a read of
  data that may have been written before this fix landed (historical
  drift, schema rollback, restored backup). Strict rejection here
  would crash every scrollback fetch touching such a row, taking down
  reads for an offense that no longer reaches the DB. Defense in
  depth: the `Message.changeset` filters first, `Type.dump/1` is the
  last gate; no fresh non-allowlisted key can reach the DB after
  this fix.

  ## Per-kind expected shapes

      :privmsg | :action | :topic   →  %{} OR %{sender_prefix: <membership sigil>}
                                                                 (#25: content rows on a channel
                                                                  snapshot the sender's grade glyph
                                                                  at SEND time so a later MODE change
                                                                  can't retroactively re-prefix them;
                                                                  absent for plain senders / DMs /
                                                                  $server. :topic carries %{}.)
      :notice                       →  %{} OR %{sender_prefix: <membership sigil>}
                                    OR %{numeric: 1..999, severity: :ok | :error,
                                         raw_params: [String.t()]}
                                                                 (server numerics route to :notice
                                                                  via NumericRouter; since #424 the
                                                                  generic persist path also keeps the
                                                                  FULL param list in raw_params — body
                                                                  is only the trailing param, so
                                                                  middle-param numerics (STATS) would
                                                                  otherwise lose their payload; bare
                                                                  NOTICE has %{})
                                    OR %{raw_verb: String.t(), raw_sender: String.t() | nil,
                                         raw_params: [String.t()]}
                                                                 (no-silent-drops B6.1 — flat
                                                                  atom-keyed shape for
                                                                  EventRouter catch-all rows;
                                                                  flat keys keep the closed-set
                                                                  Meta allowlist + Logger
                                                                  metadata sync intact, no
                                                                  nested string-keyed map.)
      :join    | :part              →  %{} OR %{sender_user: String.t(), sender_host: String.t()}
                                                                 (sender's user@host from the IRC
                                                                  prefix when present — render hint
                                                                  for the irssi-style "nick [u@h]
                                                                  has joined/left" line; both keys
                                                                  present or neither — never half)
      :quit                         →  %{} OR %{sender_user: String.t(), sender_host: String.t()}
                                                                 (body carries optional reason;
                                                                  user@host as for join/part)
      :nick_change                  →  %{new_nick: String.t()}
      :mode                         →  %{modes: String.t(), args: [String.t()]}
                                    OR + %{structural: true}
                                                                 (issue 2176: the row changed the
                                                                  CHANNEL — a ban, a key, a limit, a
                                                                  flag — rather than a member's status
                                                                  prefix, so the denoise filter (#1262)
                                                                  must NOT fold it. Classified at WRITE
                                                                  time from the network's own ISUPPORT
                                                                  `PREFIX` letters
                                                                  (`ISupport.structural_mode_token?/2`)
                                                                  so both sides filter on the tag and
                                                                  neither re-parses mode letters.
                                                                  ABSENT on a status-prefix (`+o`/`+v`)
                                                                  row and on every row written before
                                                                  the tag existed — there is no `false`
                                                                  form, presence IS the test, and
                                                                  absence means "fold", which is exactly
                                                                  today's behaviour for old rows.)
                                    OR + %{member_modes: %{String.t() => [String.t()]}}
                                                                 (issue 2692: nick → the ABSOLUTE mode
                                                                  list of every member the line changed,
                                                                  as the server's walker derived it from
                                                                  the network's PREFIX and CHANMODES
                                                                  (`EventRouter.channel_mode_meta/4`).
                                                                  cic applies it to its roster instead of
                                                                  re-walking the mode letters. Absolute,
                                                                  never a toggle, so applying a row twice
                                                                  converges. Keyed by the members map's
                                                                  own spelling of the nick; the inner keys
                                                                  stay STRINGS on load (nicks are peer
                                                                  input, never atoms). ABSENT when the
                                                                  line changed nobody — a channel-only
                                                                  mode, a re-grant, a non-member target,
                                                                  a token #878 rejected — and on every row
                                                                  written before the key existed.)
      :kick                        →  %{target: String.t()}     (body carries reason)
      :server_event (link failure)  →  %{link_failure: %{reason: String.t(), code: String.t() | nil}}
                                                                 (#1675: an upstream connect attempt that
                                                                  never reached registration — refused,
                                                                  timed out, TLS unable to verify, egress
                                                                  family mismatch. Written by
                                                                  Session.Server on `$server`, sender is
                                                                  the anonymous sentinel: nobody said it
                                                                  and it did not come off the wire. The
                                                                  body carries the same reason spelled
                                                                  for a human, so an old client renders
                                                                  it with no change; the structured copy
                                                                  is what a future client would style.)
      :server_event (keepnick stop) →  %{keep_nick: %{outcome: "stopped",
                                                      target: String.t(),
                                                      numeric: pos_integer()}}
                                                                 (issue 2656: keepnick gave up on the
                                                                  configured nick because the ircd refused
                                                                  a try for a reason waiting cannot change
                                                                  — a ban or `+m` in a channel, an
                                                                  erroneous or restricted nick. Written by
                                                                  Session.Server on `$server` right after
                                                                  the refusal's own numeric row; anonymous
                                                                  sender, body spelled for a human.)
      :server_event (DCC outcome)   →  %{event: %{code: String.t(), nick: String.t(), ...}}
                                                                 (issue 362: what a DCC row says, without
                                                                  the words, so that a client can write it
                                                                  in its own language. The codes and their
                                                                  values are `t:Grappa.Dcc.Report.event/0`;
                                                                  the body carries the English. ABSENT on
                                                                  rows written before the key existed.)
      :server_event (e2e undeliverable) →  %{e2e_undeliverable: pos_integer(), e2e_device: String.t()}
                                                                 (issue 2430: this many end-to-end
                                                                  encrypted messages from `sender` were
                                                                  never read by the device `e2e_device`
                                                                  names (its did; multi-device, wire
                                                                  v2) — they waited past that device's
                                                                  offline queue's TTL, or its queue
                                                                  refused them. Written by
                                                                  Session.Server's sweep in the peer's
                                                                  query window (`channel` = the peer,
                                                                  `dm_with` nil), one row per sender and
                                                                  device, told to the recipient only. No
                                                                  body: the client words it, and knows
                                                                  its own did.)
      :notice  | :privmsg           →  %{ctcp_verb: String.t(), ctcp_args: String.t()}
                                                                 (#591: a CTCP frame classified by
                                                                  Grappa.IRC.CTCP.verb_args/1 — a peer's
                                                                  CTCP reply arriving as :notice (e.g.
                                                                  the PING reply answering our /ping), OR
                                                                  the operator's OWN outbound /ctcp /ping
                                                                  self-echo as :privmsg. FLAT keys — cic
                                                                  reads them typed, never \x01. Both keys
                                                                  present or neither. args is "" for a
                                                                  verb with no argument. ACTION is NOT
                                                                  tagged here — it rides its own :action
                                                                  kind.)
      :privmsg (CTCP query echo)    →  + %{ctcp_target: String.t()}
                                                                 (#640: the operator's OWN outbound CTCP
                                                                  QUERY self-echo (/ctcp, /ping) is keyed
                                                                  to the SOURCE window it was typed in, NOT
                                                                  the wire recipient — a control-surface
                                                                  probe never opens a query window. The
                                                                  wire recipient rides here so the render
                                                                  shows "→ CTCP VERB args to <ctcp_target>"
                                                                  off the message, not off the routing key
                                                                  (`channel`). Present alongside
                                                                  ctcp_verb/ctcp_args on such echoes.)
      :notice (own outbound echo)   →  + %{notice_target: String.t()}
                                                                 (#1225: the operator's OWN outbound
                                                                  /notice self-echo is keyed to the SOURCE
                                                                  window it was typed in — a NOTICE opens
                                                                  no window by convention. The wire
                                                                  recipient (nick OR channel) rides here so
                                                                  the render shows "→ notice to <target>"
                                                                  off the message, not off the routing key.
                                                                  Its ABSENCE on a :notice row is what
                                                                  marks the row INBOUND.)
      :notice  | :privmsg           →  + %{statusmsg: String.t()}
                                                                 (#1247: the STATUSMSG membership level
                                                                  the message was DELIVERED at —
                                                                  `@#chan` reaches channel ops only,
                                                                  `+#chan` voiced members. #218 peels the
                                                                  sigils to route the row to the channel
                                                                  window; this is what was peeled, kept
                                                                  rather than dropped, so a consumer can
                                                                  tell an ops-only broadcast from one the
                                                                  whole channel saw. Verbatim from the
                                                                  wire, so the value set is whatever the
                                                                  network's ISUPPORT STATUSMSG=
                                                                  advertises (bahamut `@+`, others
                                                                  `@%+`) — NOT a closed set this end can
                                                                  enumerate. ABSENT on an ordinary
                                                                  channel message; there is no nil form,
                                                                  presence IS the test.
                                                                  #1303: the WHOLE peeled run, not one
                                                                  character — `@+#chan` records `"@+"`.
                                                                  A STATUSMSG target reaches the UNION of
                                                                  the named levels, so recording only the
                                                                  outermost would badge as ops-only a line
                                                                  voiced members also read. Consumers MUST
                                                                  NOT assume length 1.
                                                                  issue 2179: also written on the
                                                                  operator's OWN outbound ops-only send
                                                                  (`/msg @#chan`) — the level the line was
                                                                  SENT at, same key and same whole-run
                                                                  value, so ONE badge renders both halves
                                                                  of the exchange. Unlike notice_target /
                                                                  ctcp_target, its presence does NOT mark
                                                                  the row outbound: on this key the two
                                                                  directions look alike because they ARE
                                                                  alike.)

  Phase 1 only writes `:privmsg` rows where `meta = %{}` so Phase 1
  exercises only the empty-map path. The allowlist + atomization is
  ready for Phase 5+ presence-event producers.
  """
  use Ecto.Type

  @typedoc """
  The atom-keyed allowlist shape. The whole point of this custom Ecto
  type is the closed-set keying: schemas declaring `meta:
  Grappa.Scrollback.Meta.t()` get a Dialyzer-visible contract that says
  "these are the only atom keys producers may write." `term()` values
  because the per-kind shapes (string, [string], etc.) live in the
  moduledoc per-kind table, not in the type — encoding all six per-kind
  shapes in the type would require a discriminated union keyed on
  `Message.kind`, which is the schema's job, not this map's.
  """
  @type t :: %{
          optional(
            :target
            | :new_nick
            | :modes
            | :args
            | :numeric
            | :severity
            | :who
            | :who_target
            | :names
            | :names_target
            | :raw_verb
            | :raw_sender
            | :raw_params
            | :sender_user
            | :sender_host
            | :sender_prefix
            | :sender_kind
            | :ctcp_verb
            | :ctcp_args
            | :ctcp_target
            | :notice_target
            | :statusmsg
            | :nick_fallback
            | :link_failure
            | :e2e_undeliverable
            | :e2e_device
            | :structural
            | :keep_nick
            | :member_modes
            | :event
          ) => term()
        }

  @known_keys ~w[target new_nick modes args numeric severity who who_target names names_target raw_verb raw_sender raw_params sender_user sender_host sender_prefix sender_kind ctcp_verb ctcp_args ctcp_target notice_target statusmsg nick_fallback link_failure e2e_undeliverable e2e_device structural keep_nick member_modes event]a

  @doc """
  The atom-key allowlist. Exposed so the test suite can assert that
  every key here is also present in the Logger `:metadata` allowlist
  (`config/config.exs`) — those two lists must stay in sync per
  architecture review A18, and a unit test catches drift at test time
  without runtime mutation of Logger config.
  """
  @spec known_keys() :: [
          :target
          | :new_nick
          | :modes
          | :args
          | :numeric
          | :severity
          | :who
          | :who_target
          | :names
          | :names_target
          | :raw_verb
          | :raw_sender
          | :raw_params
          | :sender_user
          | :sender_host
          | :sender_prefix
          | :sender_kind
          | :ctcp_verb
          | :ctcp_args
          | :ctcp_target
          | :notice_target
          | :statusmsg
          | :nick_fallback
          | :link_failure
          | :e2e_undeliverable
          | :e2e_device
          | :structural
          | :keep_nick
          | :member_modes
          | :event,
          ...
        ]
  def known_keys, do: @known_keys

  @impl Ecto.Type
  def type, do: :map

  @impl Ecto.Type
  def cast(map) when is_map(map) do
    case unknown_keys(map) do
      [] -> {:ok, atomize_known(map)}
      bad -> {:error, message: "key(s) not in @known_keys", invalid_keys: bad}
    end
  end

  def cast(_), do: :error

  @impl Ecto.Type
  def load(map) when is_map(map), do: {:ok, atomize_known(map)}
  def load(_), do: :error

  @impl Ecto.Type
  def dump(map) when is_map(map) do
    case unknown_keys(map) do
      [] -> {:ok, stringify(map)}
      _ -> :error
    end
  end

  def dump(_), do: :error

  # Returns the keys (in their original atom-or-string form) that are
  # NOT in @known_keys. An empty list means the map is fully allowlisted.
  @spec unknown_keys(map()) :: [atom() | String.t()]
  defp unknown_keys(map) do
    Enum.reduce(map, [], fn {k, _}, acc ->
      if known_key?(k), do: acc, else: [k | acc]
    end)
  end

  @spec known_key?(atom() | String.t()) :: boolean()
  defp known_key?(k) when is_atom(k), do: k in @known_keys

  defp known_key?(k) when is_binary(k) do
    Enum.any?(@known_keys, &(Atom.to_string(&1) == k))
  end

  defp known_key?(_), do: false

  # Used by `load/1` only (lenient): unknown keys survive as strings to
  # avoid crashing fetches on historical drift. `cast/1` and `dump/1`
  # call `unknown_keys/1` first and short-circuit on rejection.
  @spec atomize_known(map()) :: map()
  defp atomize_known(map) do
    Map.new(map, fn {k, v} -> {normalize_key(k), v} end)
  end

  @spec normalize_key(atom() | String.t()) :: atom() | String.t()
  defp normalize_key(k) when is_atom(k) do
    if k in @known_keys, do: k, else: Atom.to_string(k)
  end

  defp normalize_key(k) when is_binary(k) do
    case Enum.find(@known_keys, &(Atom.to_string(&1) == k)) do
      nil -> k
      atom -> atom
    end
  end

  @spec stringify(map()) :: %{optional(String.t()) => term()}
  defp stringify(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end
end
