defmodule Grappa.UserSettings do
  @moduledoc """
  Per-subject settings store — a JSON column per subject that
  accumulates preference keys without per-key migrations.

  ## Why this exists

  Subject-visible preferences (highlight watchlist, future UI
  toggles, notification thresholds) are small, numerous, and
  orthogonal. Storing each in its own column requires an ALTER TABLE
  per setting. A single `:map` JSON column (`data`) allows arbitrary
  new keys without schema changes; per-key shape rules live in typed
  accessor functions here.

  ## Subject-scoped (visitor-parity V1, 2026-05-15)

  The module name (`UserSettings`) is retained for stability — both
  registered users and visitors persist settings here, with storage
  using the XOR FK shape (`user_id` XOR `visitor_id`) proven by
  `Grappa.Scrollback.Message` and `Grappa.ReadCursor.Cursor`. Visitor
  reaping CASCADEs the rows on TTL expiry.

  Every public function takes a `Grappa.Subject.t()` tagged tuple
  rather than a raw `user_id`.

  ## Access model

  - **Writers** call a typed setter (`put_upload_ttl_seconds/2`) when the new
    value stands on its own, or a VERB (`add_highlight_pattern/2`,
    `remove_ignore/5`, `increment_command_count/2`) when it depends on the
    stored one. Both route through the ONE private write path,
    `update_data/2`.
  - **Readers** use typed accessors directly (`get_highlight_patterns/1`),
    which return safe defaults (`[]`, `nil`, etc.) when no row exists.
    Readers do NOT auto-create the row — side-effect-free reads are
    observable-stable and don't pollute the DB with empty rows.

  ## One write path, because a JSON blob loses concurrent writes (#1375)

  `data` is a single column. Every setter necessarily REPLACES it whole, so
  a read-modify-write pair that straddles another writer's commit drops that
  writer's key — two writers touching completely DIFFERENT keys, last one
  wins, no error anywhere. That is not hypothetical: `put_last_client_prefix64/2`
  fires from `Grappa.Vhosts.record_client_source/2` on every client connect,
  on its own pool connection, while the settings drawer PUTs from another.
  (Since #1618 the connect-side writer is a detached
  `Grappa.TaskSupervisor` task rather than the socket process itself — that
  moves WHICH process races, not WHETHER one does, so the argument below is
  untouched.)

  So there is exactly ONE writer here — `update_data/2` — and it holds the
  read and the write in a single `Repo.immediate_transaction/1`. A new
  setter MUST go through it; a second read-modify-write pair spelled by
  hand reintroduces the defect for its own key.

  Going through it is not enough when the new value depends on the old one
  (issue 2755). A list read with `get_*` and stored back whole has its read
  OUTSIDE the transaction, so a concurrent change to the SAME key is lost,
  one layer above the defect `update_data/2` cures. Such a change is a verb:
  it takes the one element (a pattern, an ignore entry, a command) and derives
  the new value inside the function `update_data/2` runs, from the `data` that
  function receives. The same holds for a part of a whole-value write that
  means "leave the stored one": see `resolve_unchanged/2`.

  ## String-key invariant

  Ecto encodes `:map` fields via Jason. After a DB round-trip, atom
  keys become string keys. ALL accessors in this module MUST read
  `data` with string keys (e.g. `data["highlight_patterns"]`, NOT
  `data.highlight_patterns`).

  ## Known settings keys

  | Key                    | Type                   | Accessor(s)                     |
  |------------------------|------------------------|---------------------------------|
  | `"highlight_patterns"` | `list(String.t())`     | `get_highlight_patterns/1`,     |
  |                        |                        | `add_highlight_pattern/2`,      |
  |                        |                        | `remove_highlight_pattern/2`    |
  |                        |                        | (issue 2755)                    |
  | `"notification_prefs"` | `notification_prefs()` | `get_notification_prefs/1`,     |
  |                        |                        | `put_notification_prefs/2`,     |
  |                        |                        | `default_notification_prefs/0`  |
  | `"upload_ttl_seconds"` | `pos_integer() \\| nil`| `get_upload_ttl_seconds/1`,     |
  |                        |                        | `put_upload_ttl_seconds/2`      |
  | `"upload_confirm_enabled"` | `boolean()`        | `get_upload_confirm_enabled/1`, |
  |                        |                        | `put_upload_confirm_enabled/2`  |
  |                        |                        | (#1883)                         |
  | `"ban_mask_form"`      | `ban_mask_form()`      | `get_ban_mask_form/1`,          |
  |                        | (absent = `:host`)     | `put_ban_mask_form/2`           |
  |                        |                        | (issue 2347)                    |
  | `"ignores"`            | `ignores()`            | `get_ignores/2`, `add_ignore/5`,|
  |                        |                        | `remove_ignore/5` (#162, 2294)  |
  | `"vhost_selection"`    | `list(String.t())`     | `get_vhost_selection/1`,        |
  |                        |                        | `put_vhost_selection/2`         |
  | `"active_theme_id"`    | `pos_integer() \\| nil`| `get_active_theme_id/1`,        |
  |                        |                        | `put_theme_pair/3` (#358)       |
  | `"dark_theme_id"`      | `pos_integer() \\| nil`| `get_dark_theme_id/1`,          |
  |                        |                        | `put_theme_pair/3` (#358)       |
  | `"aliases"`            | `%{String.t() =>       | `get_aliases/1`,                |
  |                        | String.t()}`           | `set_aliases/2` (#385)          |
  | `"display_prefs"`      | `display_prefs()`      | `get_display_prefs/1`,          |
  |                        |                        | `put_display_prefs/2`,          |
  |                        |                        | `display_prefs_persisted?/1`    |
  |                        |                        | (#449)                          |
  | `"last_client_prefix64"`| `String.t() \\| nil`  | `get_last_client_prefix64/1`,   |
  |                        | (opaque base16)        | `put_last_client_prefix64/2`    |
  |                        |                        | (#543)                          |
  | `"auto_away_debounce_seconds"` | `auto_away_debounce()` | `get_auto_away_debounce_seconds/1`, |
  |                        | (`0` on the JSON side  | `put_auto_away_debounce_seconds/2`  |
  |                        | = `:disabled`)         | (#348)                          |
  | `"quit_part_reason"`   | `leave_reason()`       | `get_quit_part_reason/1`,       |
  |                        | (`""` clears the key)  | `put_quit_part_reason/3`        |
  |                        |                        | (issue 2150)                    |
  | `"auto_away_reason"`   | `leave_reason()`       | `get_auto_away_reason/1`,       |
  |                        | (`""` clears the key)  | `put_auto_away_reason/3`        |
  |                        |                        | (issue 2150)                    |
  | `"away_nick_suffix"`   | `away_nick_suffix()`   | `get_away_nick_suffix/1`,       |
  |                        | (absent = OFF)         | `put_away_nick_suffix/3`        |
  |                        |                        | (#1894)                         |
  | `"command_counts"`     | `command_counts()`     | `get_command_counts/1`,         |
  |                        |                        | `increment_command_count/2`     |
  |                        |                        | (issue 2584)                    |

  ## Boundary

  `Grappa.UserSettings` is a standalone context. Its only deps are:
    * `Grappa.Repo` — persistence.
    * `Grappa.Subject` — XOR FK helper.
    * `Grappa.Accounts` (via `User` association — FK reference only).
    * `Grappa.Visitors` (via `Visitor` association — FK reference only).

  The `Settings` schema module is internal; callers receive
  `%Settings{}` structs by type but MUST NOT alias or import the
  schema module directly.
  """

  use Boundary,
    top_level?: true,
    # No `Grappa.Accounts` dep: `User` is reached only by `Settings`'
    # `belongs_to` and its typespec — metadata atoms, not a reference
    # Boundary can gate (#1399).
    deps: [
      Grappa.IRC,
      Grappa.PubSub,
      Grappa.Repo,
      Grappa.Subject,
      Grappa.UserSettings.Wire,
      Grappa.Visitors.Visitor
    ],
    exports: [Settings]

  import Ecto.Query

  alias Grappa.PubSub.Topic

  alias Grappa.{
    Accounts.User,
    IRC.Identifier,
    IRC.Ignore,
    Repo,
    Subject,
    UserSettings.Settings,
    Visitors.Visitor
  }

  alias Grappa.UserSettings.Wire

  @typedoc """
  Per-conversation notification mutes (#866) — the one DENY-list in
  `notification_prefs()`, where everything else is an allow-list.

  Keyed by the composite `ChannelKey` — `Identifier.channel_key/2`,
  `"<slug> <folded target>"` — where the target is the channel for a channel
  and the PEER's nick for a DM. NOT the row's `channel` field: an inbound DM
  is persisted with `channel = own_nick`, so that key would make a single
  entry silence every DM the subject receives. The channel pattern still
  holds within the composite: build at write, compare `==` at read.

  ## The network is IN the key, and that reverses #866 (#1038)

  #866 shipped a network-blind key and said so on purpose: `user_settings`
  is per-SUBJECT, like `channel_messages_only` beside it, so `#grappa` was
  ONE mute everywhere. vjt withdrew that on 2026-08-08 — muting `#linux` on
  Libera also silenced `#linux` on Azzurra, and the settings list could not
  name the network because there wasn't one. The per-subject storage is
  unchanged; only the key grew a network component.

  The composite is not a shape invented here: it is the same cross-stack
  `ChannelKey` cic builds with `channelKey(slug, name)` and the presence-pin
  resolver keys on. One builder, one decoder, in `Grappa.IRC.Identifier`.

  A key with NO separator is the pre-#1038 bare shape. It is dropped at the
  write boundary (`cast_muted_key/2`) and rewritten once, at migration time,
  by `20260811120000_prefix_muted_targets_with_network`.

  The value is the closed shape `%{"until" => unix_seconds | nil}`, string
  keys because that is what survives the `:map` JSON round-trip. `nil` is a
  permanent mute; an integer is a snooze. The field carries `until` from day
  one (vjt's Q1) even though no UI sets it yet, so adding a snooze picker
  later needs no second structure and no migration.

  Elapsed entries are dropped by the READER (`get_notification_prefs/1`),
  never by a sweeper and never by the predicate — see that function.
  """
  @type muted_targets :: %{String.t() => %{String.t() => pos_integer() | nil}}

  @typedoc """
  Per-subject notification preferences — push-notifications cluster B3.

  Five booleans + two string-list whitelists + one mute map (#866) + one
  closed-set sound key (#1480).
  Three of the booleans gate MESSAGE push; `presence_online` /
  `presence_offline` gate `/notify` presence push (#378) and are a
  SEPARATE trigger class — see `@prefs_trigger_keys` for why they are
  excluded from the at-least-one-trigger guard.

  `notification_sound` names the IN-APP beep preset cic plays on the live
  notify path (`cicchetto/src/lib/beep.ts`); it does NOT gate the OS push,
  which is decided here by `Push.Triggers` and has no audio of ours. It is
  a closed set (`@notification_sounds`) enforced at the write boundary, and
  the DEFAULT IS SILENCE — see `default_notification_prefs/0`.
  Whitelist semantics: IF `channel_messages_all` is true the
  `channel_messages_only` list is ignored at trigger-eval time (UI greys
  it out, server still stores the value so toggling `_all` off restores
  the prior list). Same for `private_messages_all` /
  `private_messages_only`.

  `muted_targets` is the only DENY side and it OUTRANKS all of the above,
  a mention included (vjt's Q2) — see `t:muted_targets/0`.

  Channel names + nicks in the two WHITELISTS are stored folded + trimmed
  (set via `put_notification_prefs/2`) through
  `Identifier.canonical_target/1`, and trigger eval folds the incoming
  message fields the same way, so the comparison is case-insensitive
  end-to-end under CASEMAPPING=ascii. `muted_targets` folds the same way but
  its key also carries the network — `Identifier.channel_key/2`, #1038.
  """
  @type notification_prefs :: %{
          channel_messages_all: boolean(),
          channel_messages_only: [String.t()],
          channel_mentions: boolean(),
          private_messages_all: boolean(),
          private_messages_only: [String.t()],
          presence_online: boolean(),
          presence_offline: boolean(),
          muted_targets: muted_targets(),
          notification_sound: String.t()
        }

  @typedoc """
  Per-subject display preferences (#449) — server-backed so a single account
  converges its UI across devices.

    * `time_format` — `"hms"` (with seconds, the default) or `"hm"`.
    * `colored_nicklist` — per-nick colours in the members pane (default false).
    * `presence_filter` — per-channel join/part/quit/nick_change/mode
      visibility pins (`:mode` joined the suppressed set in #1262),
      `%{channel_key => "show" | "hide"}`. TRI-STATE: an unpinned channel is
      ABSENT (cic follows the live member-count default). The server never
      stores a third value and never coerces unset into a boolean. Font size
      is deliberately excluded — it is per-DEVICE (vjt, #449) and stays
      client-local (`cicchetto/src/lib/fontSize.ts`).
    * `show_bottom_bar` — whether cic renders the mobile window bar (#1766).
      Default TRUE: this is an opt-OUT, carrying #174's standing constraint
      that the bar is never deleted, only made optional. SYNCED rather than
      per-device (the split above) because the complaint behind it — "7
      networks and the strip no longer picks" — is account-scoped: the bar is
      O(windows), and the window count is the same on the phone and the
      tablet. That is the whole distinction from #914's `hide_next_active`,
      which stayed client-local because its complaint was about a viewport.
    * `language` — the language of the client's texts (issue 362): `"auto"`
      (the browser decides) or a language code. An OPEN set, see
      `valid_display_language?/1`.
  """
  # `time_format` + the presence values are closed sets ("hms"|"hm",
  # "show"|"hide"), but they stay `String.t()` on PURPOSE: Elixir typespecs
  # have no string-literal type, and they must remain wire strings (JSON, the
  # `:map` round-trip, `String.to_atom/1` banned). Introducing atoms only here
  # would be half-migrated vs the sibling string-keyed wire types
  # (notification_prefs, aliases). The closed set is enforced at the boundary
  # by `@display_time_formats` / `@display_presence_values` + the changeset —
  # that IS the CLAUDE.md "reject unknown values at the boundary" contract.
  @type display_prefs :: %{
          time_format: String.t(),
          colored_nicklist: boolean(),
          presence_filter: %{String.t() => String.t()},
          show_bottom_bar: boolean(),
          strip_formatting: boolean(),
          show_event_badge: boolean(),
          bold_mentions: boolean(),
          date_format: String.t(),
          language: String.t()
        }

  @notification_prefs_key "notification_prefs"

  # #1480 — the in-app beep preset, a closed set inside `notification_prefs`.
  # Wire strings rather than atoms for the same reason `@display_time_formats`
  # is (see the `display_prefs` typedoc): they cross a JSON boundary and
  # `String.to_atom/1` on user input is banned. Two species share one list —
  # oscillator recipes cic synthesises (`tone`, `chime`, `blip`, `pop`) and
  # mp3 samples it decodes (`icq`, the four `xp_*`) — because the SERVER never
  # needs to tell them apart: it stores a name and validates membership. The
  # recipe/asset table is cic's (`cicchetto/src/lib/notificationSound.ts`), and
  # THAT is the pair to keep in step when a preset is added.
  #
  # `none` is the DEFAULT for everybody (vjt, 2026-09-11: «suono deve essere
  # opt-in», «mi sta bene che sia disattivato per tutti»), so an untouched
  # subject is silent and the sound only ever arrives after an explicit pick.
  @notification_sounds ~w(none tone chime blip pop icq xp_notify xp_ding xp_balloon xp_exclamation)
  @default_notification_sound "none"

  @upload_ttl_seconds_key "upload_ttl_seconds"
  @vhost_selection_key "vhost_selection"
  @active_theme_id_key "active_theme_id"
  # #358 — the day/night pair's night slot. The `active_theme_id` key is the
  # day (light) slot; `dark_theme_id` is the optional night (dark) slot. A
  # `nil`/absent dark means "same theme both modes" (the #75 single pick).
  @dark_theme_id_key "dark_theme_id"
  # #385 — user-defined command aliases. A string→string map: alias name
  # (lowercased verb) → raw expansion template (`whois $1 $1`). Expansion +
  # builtin-collision precedence are client-side (cic owns DISPATCH); the
  # server validates only structural shape at this boundary.
  @aliases_key "aliases"
  # Issue 2584 — how many times the subject sent each command verb, the order
  # of cic's `/` menu ("most used first"). The verb is the one TYPED (an alias
  # by its own name): an open set cic owns, exactly like `"aliases"`, so the
  # server holds its shape and a ceiling, never a list of verbs. Synced by
  # reading, not by broadcast (vjt's ruling on the issue): another device
  # picks the counts up at its next (re)join of the user topic.
  @command_counts_key "command_counts"

  # #449 — server-backed display preferences (timestamp format, colored
  # nicklist, per-channel presence filter). ONE JSON sub-object so a single
  # account converges its UI across devices. TRI-STATE presence pins
  # (show/hide/unset) MUST survive the round-trip: unset is the ABSENCE of a
  # channel key, never a third value, never a boolean. Font size is excluded
  # (per-DEVICE, vjt/#449) and stays client-local.
  @display_prefs_key "display_prefs"
  @display_time_formats ~w(hms hm)
  @display_presence_values ~w(show hide)
  # issue 2270 — the date NOTATION set, the SECOND closed-set string here and
  # a wire string for the same reason `@display_time_formats` is. `auto` is a
  # REAL key (the viewer's resolved locale decides), never the absence of one:
  # the client renders a selected option, and "never chose" is not a state the
  # wire can carry. Deliberately NOT a strftime pattern — the ask was one axis
  # (field order), and a pattern string is the untyped-string-for-a-closed-set
  # CLAUDE.md bans. A new notation lands as a key here plus one arm in cic's
  # `renderDate`, never as a parsed format.
  @display_date_formats ~w(auto dmy mdy ymd)
  @default_display_date_format "auto"
  # issue 362 — RFC 5646 recommends room for 35 characters in a language tag.
  @default_display_language "auto"
  @display_language_max_bytes 35

  # #543 — the subject's last-known client network prefix key, sampled at
  # client-connect and read at upstream-connect for the static_mapping
  # addressing mode. The value is an OPAQUE base16 string here (a raw
  # `client_key` binary is not JSON-safe); `Grappa.Vhosts` owns the
  # client_key/base16 domain logic — this module is a dumb string store,
  # mirroring the `vhost_selection` split.
  @last_client_prefix64_key "last_client_prefix64"

  # Structural bounds for aliases — a user-writable JSON blob needs a boundary
  # or it becomes an unbounded storage/DOS vector (same rationale as
  # @upload_ttl_seconds_max). Generous enough that no real config hits them.
  # `@verb_max_bytes` bounds every command verb this module stores: alias
  # names (#385) and the verbs counted for the `/` menu (issue 2584).
  @verb_max_bytes 32
  @alias_expansion_max_bytes 512
  @aliases_max_count 200
  # Issue 2584 — the same guard for the count map, which a client grows one
  # verb at a time. cic offers its builtins plus at most `@aliases_max_count`
  # aliases (72 + 200 today), so an honest client never meets it. The price,
  # accepted: a deleted alias keeps its count, and its slot.
  @command_counts_max_count 512

  # Structural bounds for the mention watchlist — the same treatment
  # @aliases_max_count gives the alias map one door over: a
  # subject-writable list carries a ceiling at the write boundary, so
  # every reader downstream can take the list as given. Sized against
  # real use: a watchlist is a handful of words, added one at a time
  # from the settings drawer.
  #
  # Bytes, not graphemes: the bodies these terms are matched against are
  # bytes on the wire, and `String.length/1` would admit up to four times
  # the material for the same number.
  @max_highlight_patterns 64
  @max_highlight_pattern_bytes 128

  # Structural bounds for the #449 presence-filter map — a user-writable blob
  # needs a boundary (same rationale as @aliases_max_count / @upload_ttl_seconds_max).
  @presence_filter_max_count 2_000
  @channel_key_max_bytes 256

  # #866 — same rationale as @presence_filter_max_count: `muted_targets` is a
  # user-writable JSON blob, so it needs a ceiling or it is a storage vector.
  # Generous against reality — the picker only offers conversations the
  # subject actually has, and nobody is in 2000 of them.
  @muted_targets_max_count 2_000

  # Upper bound for upload_ttl_seconds: one year. Image hosts (litterbox,
  # 0x0.st) cap at days; nobody legitimately wants a year-long TTL token
  # for a transient screenshot. A bound this loose accepts whatever ladder
  # cic surfaces today while making "100-year TTL DOS body" return 422.
  @upload_ttl_seconds_max 31_536_000

  # #348 — the grace period between "every device of this subject went
  # hidden" and the upstream `AWAY`. ONE key, THREE states, because the
  # delay and the off switch are ONE control: absent = the site default
  # (`Grappa.ServerSettings.auto_away_default_ms/0`, issue 2359), the `0`
  # sentinel = OFF (no timer is armed at all — never a very large one),
  # any other in-range integer = seconds.
  @auto_away_debounce_seconds_key "auto_away_debounce_seconds"

  # The accepted window, as ONE constant: which ladder cic offers and how
  # wide the API opens are still vjt's call on #348, so both bounds move
  # in a single line. 1s is a floor an e2e can drive without a
  # minute-long wait rather than a recommendation; 24h is a ceiling for
  # the same reason `@upload_ttl_seconds_max` has one — a user-writable
  # number needs a bound — and sits far past any real delay.
  @auto_away_debounce_seconds_range 1..86_400
  @auto_away_debounce_seconds_min @auto_away_debounce_seconds_range.first
  @auto_away_debounce_seconds_max @auto_away_debounce_seconds_range.last

  @typedoc """
  #348 — the stored auto-away debounce preference for one subject.

  Three states, deliberately one value:

    * `nil` — nothing stored; the session keeps the server-wide default.
    * `:disabled` — auto-away is OFF: no debounce timer is ever armed.
    * `pos_integer()` — seconds to wait after the last visible device hides.

  `:disabled` is an atom here and the integer `0` in `data` / on the wire
  (CLAUDE.md: atoms for closed sets, JSON scalars at the boundary). The
  distinction is not cosmetic — a zero-second debounce and "no debounce
  at all" share a wire number but mean opposite things.
  """
  @type auto_away_debounce ::
          unquote(@auto_away_debounce_seconds_min)..unquote(@auto_away_debounce_seconds_max)
          | :disabled
          | nil

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns the settings row for `subject`, creating an empty one if
  it does not yet exist.

  This is the write-path entry point: every setter needs the row to exist,
  and its transactional twin `get_or_init!/1` is the first statement of
  `update_data/2`'s transaction.

  **Race safety**: two concurrent `get_or_init/1` calls for the same
  subject race on the per-subject partial unique index. The loser
  gets `on_conflict: :nothing` (id=nil struct), triggering a
  re-select. At most two DB round-trips per contended init.

  Returns `{:error, changeset}` when the subject does not exist in
  its respective table. This is a pre-flight existence check
  (`Repo.exists?`) rather than relying on the DB FK constraint name
  — `ecto_sqlite3` returns FK constraint names as `nil`, so Ecto
  can't map them to changeset errors (same limitation as
  `Grappa.Accounts.create_session/4` + `Grappa.QueryWindows.open/4`).
  The pre-flight check is benign-racy: a concurrently deleted
  subject would still trip the DB FK as a backstop (raising
  `Ecto.ConstraintError`, acceptable for that edge case).
  """
  @spec get_or_init(Subject.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def get_or_init({_, _} = subject) do
    # #523 — ride out a transient SQLITE_BUSY on the row init; sustained
    # saturation degrades to `{:error, :db_unavailable}` → a clean 503 (#518)
    # at every PUT /me/settings setter (they all init through here first).
    do_get_or_init(subject, fn op -> Repo.BusyRetry.run(op) end)
  end

  # In-transaction twin of `get_or_init/1` (#1375): the row init as the first
  # statement of `update_data!/2`, which runs inside a transaction whichever
  # door it came through. NO retry of its own — the enclosing `BusyRetry.run/1`
  # retries the WHOLE transaction, and a nested retry would sleep holding the
  # open transaction's connection, extending the very contention it waits on.
  # The bang is that contract: a transient busy RAISES through to the enclosing
  # budget instead of becoming a return value.
  @spec get_or_init!(Subject.t()) :: {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  defp get_or_init!(subject), do: do_get_or_init(subject, fn op -> op.() end)

  @spec do_get_or_init(Subject.t(), ((-> term()) -> term())) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  defp do_get_or_init(subject, run) do
    with :ok <- validate_subject_exists(subject) do
      attrs = Subject.put_subject_id(%{data: %{}}, subject)
      cs = Settings.changeset(%Settings{}, attrs)

      insert_result =
        run.(fn ->
          Repo.insert(cs, on_conflict: :nothing, conflict_target: conflict_target(subject))
        end)

      case insert_result do
        {:ok, %Settings{id: nil}} ->
          fetch_existing(subject)

        {:ok, settings} ->
          {:ok, settings}

        {:error, :db_unavailable} = err ->
          err

        {:error, %Ecto.Changeset{} = failed_cs} ->
          {:error, failed_cs}
      end
    end
  end

  @doc """
  Returns the `highlight_patterns` list for `subject`.

  If no settings row exists, returns `[]` — does NOT create the row
  (readers must be side-effect-free). If the `"highlight_patterns"`
  key is missing from `data`, or is present but not a list, returns
  `[]` (defensive read — JSON round-trips could deliver unexpected
  shapes if a miscoded writer bypassed the typed accessor).

  Reads with string key `"highlight_patterns"` — required because
  Ecto's `:map` type decodes JSON with string keys after a DB
  round-trip.
  """
  @spec get_highlight_patterns(Subject.t()) :: [String.t()]
  def get_highlight_patterns({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil -> []
      %Settings{data: data} -> read_highlight_patterns(data)
    end
  end

  @doc """
  How many `highlight_patterns` entries a subject may hold.

  Public so callers and tests read the number the boundary enforces
  instead of re-declaring it.
  """
  @spec max_highlight_patterns() :: unquote(@max_highlight_patterns)
  def max_highlight_patterns, do: @max_highlight_patterns

  @doc """
  The byte ceiling on one `highlight_patterns` entry. Bytes, not
  graphemes — see the attribute's comment.
  """
  @spec max_highlight_pattern_bytes() :: unquote(@max_highlight_pattern_bytes)
  def max_highlight_pattern_bytes, do: @max_highlight_pattern_bytes

  @doc """
  Adds `pattern` to the front of the `highlight_patterns` list for `subject`
  and returns the resulting list. Idempotent: an already-present pattern is a
  no-op success, also when the list is full.

  The read, the cap check and the write are one `update_data/2` transaction
  (issue 2755): reading the list before the transaction let two concurrent
  adds each merge against the same old list, and the second write dropped the
  first's pattern.

  **Validation**: `pattern` must be non-empty and at most
  `max_highlight_pattern_bytes/0` bytes, checked before any query. A new
  pattern that would push the list past `max_highlight_patterns/0` is refused
  inside the transaction and writes nothing. The two ceilings are here, at the
  write boundary, so every reader of the list — including the ones on the
  inbound-message path — can stay simple and take the list as given.

  **Out of scope**: case-folding and regex validation of the pattern syntax
  belong to the matcher (C7.7 / S3.5).
  """
  @spec add_highlight_pattern(Subject.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def add_highlight_pattern({_, _} = subject, pattern) when is_binary(pattern) do
    with :ok <- validate_pattern(pattern, subject),
         {:ok, %Settings{data: data}} <-
           update_data(subject, &insert_highlight_pattern(&1, pattern, subject)) do
      {:ok, read_highlight_patterns(data)}
    end
  end

  @doc """
  Removes `pattern` from the `highlight_patterns` list for `subject` and
  returns the resulting list; `{:error, :not_found}` when the pattern is not
  in the list.

  Like `add_highlight_pattern/2`, the read and the write are one
  `update_data/2` transaction (issue 2755), so a concurrent add cannot be dropped
  by a delete built from a stale list. A miss rolls the transaction back, so
  it leaves no settings row behind either.
  """
  @spec remove_highlight_pattern(Subject.t(), String.t()) ::
          {:ok, [String.t()]}
          | {:error, :not_found | Ecto.Changeset.t() | :db_unavailable}
  def remove_highlight_pattern({_, _} = subject, pattern) when is_binary(pattern) do
    with {:ok, %Settings{data: data}} <- update_data(subject, &delete_highlight_pattern(&1, pattern)) do
      {:ok, read_highlight_patterns(data)}
    end
  end

  @doc """
  Test-support: deletes the `user_settings` row for `user_id` so
  subsequent reads return defaults. Intended for
  `Grappa.TestSupport.SubjectReset` only — production lifecycle uses
  per-field writers (`add_highlight_pattern/2`,
  `put_notification_prefs/2`, `put_upload_ttl_seconds/2`).
  """
  @spec reset_for_user(Ecto.UUID.t()) :: :ok
  def reset_for_user(user_id) when is_binary(user_id) do
    query = from(s in Settings, where: s.user_id == ^user_id)
    Repo.delete_all(query)
    :ok
  end

  # ---------------------------------------------------------------------------
  # notification_prefs accessors (push-notifications cluster B3)
  # ---------------------------------------------------------------------------

  @doc """
  Default notification preferences applied when a subject has no row
  OR the `"notification_prefs"` key is absent from `data`.

  Defaults: channel mentions ON, all private messages ON; everything
  else OFF. Empty whitelists. Mirrors the spec's "sensible defaults
  for IRC users" — opt out of all-channel-noise, opt in to mentions
  and DMs.

  Both `/notify` presence prefs default OFF (#378), in both directions.
  A stored map written by someone who deliberately configured push is
  byte-indistinguishable from a never-configured one at `read_bool/3`, so
  a default-ON key would override an explicitly-expressed preference on
  the deploy that introduced it. Default-off makes the two new checkboxes
  the opt-in and costs nothing: #247's Watched panel already tells users
  the feature exists.

  `notification_sound` defaults to `"none"` — SILENCE — and that is a
  deliberate behaviour change for existing subjects, not the usual
  "nobody's setting moves on upgrade" (#1480). vjt ruled it on
  2026-09-11: «suono deve essere opt-in», «mi sta bene che sia disattivato
  per tutti», the framing being that an audible beep a user never asked
  for is a privacy invasion. It is also the only implementable answer to
  the report that triggered the issue — a page cannot read macOS Focus /
  Do Not Disturb (no browser API exists), the OS suppresses the BANNER by
  itself, and our beep is a Web Audio node the OS never sees. So the cure
  is a preset the user can pick, not a DND gate we cannot build.

  The spec's return type is the wider `notification_prefs()` (not the
  Dialyzer-inferred singleton shape) so callers can pattern-match
  the result interchangeably with `get_notification_prefs/1` results.
  """
  @dialyzer {:nowarn_function, default_notification_prefs: 0}
  @spec default_notification_prefs() :: notification_prefs()
  def default_notification_prefs do
    %{
      channel_messages_all: false,
      channel_messages_only: [],
      channel_mentions: true,
      private_messages_all: true,
      private_messages_only: [],
      presence_online: false,
      presence_offline: false,
      muted_targets: %{},
      notification_sound: @default_notification_sound
    }
  end

  @doc """
  Returns the `notification_prefs` map for `subject`.

  Falls back to `default_notification_prefs/0` when:
    * no settings row exists for the subject;
    * the row exists but has no `"notification_prefs"` key;
    * the stored value is malformed (not a map).

  When the stored map is partially populated (legacy row from a
  previous shape revision), missing keys are filled from defaults
  so the returned shape is ALWAYS a complete `notification_prefs()`.
  Reader is side-effect-free.

  ## Snooze expiry happens HERE (#866, vjt's Q3)

  A `muted_targets` entry whose `until` has elapsed is dropped from the
  returned map. This is the ONLY place a mute expires — there is no
  sweeper, and `Push.Triggers.should_notify?/5` never looks at the clock,
  which is what keeps it a PURE predicate and keeps the shared cic/Elixir
  truth-table free of a `now` column.

  Expiry is a READ-side projection, not a write: the stored row keeps the
  elapsed entry. It disappears from storage on the next
  `put_notification_prefs/2`, because the client PUTs back the map it read
  from here. That costs nothing and keeps this reader side-effect-free —
  pruning here would make a GET issue a write, and `Push.BadgeCount` calls
  this per badge recount.
  """
  @spec get_notification_prefs(Subject.t()) :: notification_prefs()
  def get_notification_prefs({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil -> default_notification_prefs()
      %Settings{data: data} -> read_notification_prefs(data)
    end
  end

  @doc """
  Sets the `notification_prefs` map for `subject`, preserving any
  other keys already present in `data` (merge semantics, not
  replace — every setter here has that shape).

  ## Validation

    * At least one MESSAGE trigger flag (`@prefs_trigger_keys`) must be
      true. A prefs shape with every one of them off would silently mute
      the subject; surface that as `:no_triggers_enabled` rather than
      persist a "notifications never fire" config. The `/notify` presence
      flags do NOT count here — see `@prefs_trigger_keys`.
    * `channel_messages_only` and `private_messages_only` must be
      lists of non-empty strings. Channel names AND nicks are
      lowercased + trimmed before persistence (IRC nicks/channels
      are case-insensitive per RFC 2812; storing lowercased keeps
      trigger-eval comparison cheap).
    * Whitelists are stored even when the corresponding `_all` flag
      is true. The UI greys them out; the server uses them only as
      fallback at trigger-eval time. Storing means flipping `_all`
      off restores the subject's last list — better UX than
      discarding.
    * `muted_targets` (#866) is the ONE key whose ABSENCE means "leave it
      alone" rather than "set it to empty". Every other key is
      full-replace, and that is still the contract for the five the
      endpoint shipped with. The exception exists because cic deploys
      independently of the BEAM and an installed PWA can run a cached
      bundle for weeks: a client that has never heard of `muted_targets`
      is saying nothing about the subject's mutes, not asserting they have
      none, and reading its silence as "clear them" would delete an
      operator's mutes the first time they tick any other checkbox. Keys
      are folded (`Identifier.canonical_target/1`) and `until` must be
      `null` or a positive unix timestamp in seconds.
    * `notification_sound` (#1480) is the SECOND key with that absence
      rule, for the identical reason: a bundle that has never heard of the
      preset picker is not asserting the subject wants silence. An
      unrecognised VALUE, on the other hand, is rejected — absence and
      garbage are different claims, and only the first one is tolerable.

  Returns `{:ok, %Settings{}}` on persistence; `{:error, changeset}`
  with descriptive errors on either validation failure path.
  """
  @spec put_notification_prefs(Subject.t(), notification_prefs()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_notification_prefs({_, _} = subject, prefs) when is_map(prefs) do
    with {:ok, normalized} <- validate_and_normalize_prefs(prefs, subject) do
      update_data(subject, fn data ->
        Map.put(data, @notification_prefs_key, normalized |> resolve_unchanged(data) |> stringify_prefs())
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # upload_ttl_seconds accessors (UX-4 bucket M, 2026-05-19)
  # ---------------------------------------------------------------------------

  @doc """
  Returns the stored upload-TTL preference for `subject`, in seconds.

  Returns `nil` when no row exists, the row has no `"upload_ttl_seconds"`
  key, or the stored value is malformed (not a positive integer in
  range). `nil` is the "use system default" sentinel — the image-upload
  orchestrator falls back to the active host's `defaultTtl` when this
  is nil.

  Reads with string key `"upload_ttl_seconds"` — Ecto's `:map` decodes
  JSON with string keys after a DB round-trip.
  """
  @spec get_upload_ttl_seconds(Subject.t()) :: pos_integer() | nil
  def get_upload_ttl_seconds({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        case data[@upload_ttl_seconds_key] do
          n when is_integer(n) and n > 0 and n <= @upload_ttl_seconds_max -> n
          _ -> nil
        end
    end
  end

  @doc """
  Sets the upload-TTL preference for `subject`, in seconds. Pass `nil`
  to clear the preference (revert to system default).

  Validates that `seconds` is `nil` OR a positive integer
  `<= #{@upload_ttl_seconds_max}` (1 year — bounds an accidental DOS
  shape, see moduledoc note on `@upload_ttl_seconds_max`).

  Preserves other keys in `data` (merge semantics, mirror of
  `put_notification_prefs/2`).
  """
  @spec put_upload_ttl_seconds(Subject.t(), pos_integer() | nil) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_upload_ttl_seconds({_, _} = subject, seconds) do
    with :ok <- validate_upload_ttl_seconds(seconds, subject) do
      update_data(subject, &put_or_delete(&1, @upload_ttl_seconds_key, seconds))
    end
  end

  @doc """
  In-transaction variant of `put_upload_ttl_seconds/2` (#1374 P-S7).

  Same write, MINUS the frame. `Grappa.Visitors.create_anon/4` seeds the
  incognito TTL as the third statement of an already-open
  `Repo.BusyRetry.run(fn -> Repo.immediate_transaction(…) end)`, so it must
  bring neither half of its own: the retrying spelling ran TWO more retry
  loops inside that transaction, each sleeping on the connection it holds —
  extending the very contention it waits on — and each turning the busy into
  a return value where the transaction needed the raise. A nested
  `immediate_transaction/1` would collapse to a savepoint and buy nothing, so
  this brings no frame at all: the enclosing engine holds both halves and
  retries the WHOLE transaction.

  Keeps the `{:ok, _}` wrapper its twin has: the error arm here is REACHABLE
  without a rollback, because `validate_upload_ttl_seconds/2` rejects before
  the DB is touched at all.
  """
  @spec put_upload_ttl_seconds!(Subject.t(), pos_integer() | nil) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  def put_upload_ttl_seconds!({_, _} = subject, seconds) do
    with :ok <- validate_upload_ttl_seconds(seconds, subject) do
      {:ok, update_data!(subject, &put_or_delete(&1, @upload_ttl_seconds_key, seconds))}
    end
  end

  @spec validate_upload_ttl_seconds(term(), Subject.t()) ::
          :ok | {:error, Ecto.Changeset.t()}
  defp validate_upload_ttl_seconds(nil, _), do: :ok

  defp validate_upload_ttl_seconds(n, _)
       when is_integer(n) and n > 0 and n <= @upload_ttl_seconds_max,
       do: :ok

  defp validate_upload_ttl_seconds(_, subject) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    cs =
      %Settings{}
      |> Settings.changeset(attrs)
      |> Ecto.Changeset.add_error(
        :upload_ttl_seconds,
        "must be a positive integer up to #{@upload_ttl_seconds_max} seconds, or null"
      )

    {:error, cs}
  end

  # ---------------------------------------------------------------------------
  # show_peer_profiles accessor (M2 — peer CTCP USERINFO/gender-badge opt-in)
  # ---------------------------------------------------------------------------

  @show_peer_profiles_key "show_peer_profiles"

  @doc """
  Whether `subject` has opted in to grappa querying OTHER users' CTCP
  USERINFO profile (age/gender/location/languages/custom) — the source
  for the gender badge in the member list. Default `false`: unset,
  malformed, or any non-`true` stored value all read back as `false`, so
  a fresh subject's bouncer stays silent on the wire until they opt in.

  Read at session boot only (mirrors `get_upload_ttl_seconds/1` — no
  live-broadcast bridge like `auto_away_debounce_seconds` has): flipping
  this while a session is live takes effect on that session's next
  (re)spawn, not instantly. The debounce's live-retune exists because a
  timer already armed needs to change NOW; an opt-in gating a future
  outbound CTCP query has no equivalent already-in-flight state to
  correct, so the added live-bridge plumbing isn't earning its keep here.
  """
  @spec get_show_peer_profiles(Subject.t()) :: boolean()
  def get_show_peer_profiles({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil -> false
      %Settings{data: data} -> data[@show_peer_profiles_key] == true
    end
  end

  @doc """
  Sets the peer-profile opt-in preference for `subject`. `true` to opt
  in; `false` (or omitting the call — a fresh subject already reads
  `false`) to opt back out.

  Preserves other keys in `data` (merge semantics, mirror of
  `put_upload_ttl_seconds/2`).
  """
  @spec put_show_peer_profiles(Subject.t(), boolean()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_show_peer_profiles({_, _} = subject, value) when is_boolean(value) do
    # `false` DELETES the key rather than storing it: a fresh subject already
    # reads `false`, so an explicit `false` row would be a second spelling of
    # the default. `put_or_delete/3` deletes on `nil`, hence the mapping.
    update_data(subject, &put_or_delete(&1, @show_peer_profiles_key, value || nil))
  end

  # ---------------------------------------------------------------------------
  # upload_confirm_enabled accessor (#1883 — the pre-upload confirm opt-in)
  # ---------------------------------------------------------------------------

  @upload_confirm_enabled_key "upload_confirm_enabled"

  @doc """
  Whether `subject` has opted IN to being asked before an upload leaves
  the device — the confirm `uploadOrchestrator.triggerUploads` shows for
  every upload door (picker, drop, pasted file, paste-as-`.txt`, OS
  share).

  Default `false`: unset, malformed, or any non-`true` stored value all
  read back as `false`, so an operator who never opens settings is never
  asked. **That default is the product decision, and it is a reversal** —
  #1883's own note argued the confirm must not be switchable at all,
  because a gate every returning operator has already turned off is not a
  gate. What was measured since: the flag behind #1883 was `localStorage`,
  per-browser, invisible, not revocable from the UI; this is per-user,
  server-side, and visible beside the upload-retention control. Different
  object, so that objection is rhetorical rather than mechanical — but the
  cost is real and belongs here rather than hidden: with the confirm off by
  default, all five upload doors are unguarded until someone turns it on.

  Read by the CLIENT at upload time, not at session boot: the confirm is a
  cic-side dialog and the server only stores the preference. Nothing on the
  IRC wire depends on it, so there is no live-retune bridge and none is
  needed.
  """
  @spec get_upload_confirm_enabled(Subject.t()) :: boolean()
  def get_upload_confirm_enabled({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil -> false
      %Settings{data: data} -> data[@upload_confirm_enabled_key] == true
    end
  end

  @doc """
  Sets the pre-upload confirm opt-in for `subject`. `true` to be asked
  before every upload; `false` (the default) to send without asking.

  Preserves other keys in `data` (merge semantics, mirror of
  `put_show_peer_profiles/2`).
  """
  @spec put_upload_confirm_enabled(Subject.t(), boolean()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_upload_confirm_enabled({_, _} = subject, value) when is_boolean(value) do
    # `false` DELETES the key — a fresh subject already reads `false`, so an
    # explicit `false` row would be a second spelling of the default. Same
    # rule as `put_show_peer_profiles/2`.
    update_data(subject, &put_or_delete(&1, @upload_confirm_enabled_key, value || nil))
  end

  # ---------------------------------------------------------------------------
  # ban_mask_form accessor (issue 2347 — the default ban type for /kb, Kickban)
  # ---------------------------------------------------------------------------

  @ban_mask_form_key "ban_mask_form"

  @typedoc """
  The shape of the ban `/kb` and the Kickban menu entry send (issue 2347):
  `:nick` = `nick!*@*`, `:host` = `*!*@host`, `:user_host` = `*!user@host`.
  The same closed set as cic's `BanMaskForm` (`lib/banMask.ts`), which
  builds the mask — the server only stores which one the subject picked.
  """
  @type ban_mask_form :: :nick | :host | :user_host

  # Wire string -> atom, the one place the closed set is spelled. An explicit
  # map rather than `String.to_existing_atom/1`: the input is user-controlled,
  # and "an atom that happens to exist" is not the same set as this one.
  @ban_mask_forms %{"nick" => :nick, "host" => :host, "user_host" => :user_host}
  @ban_mask_form_default :host

  @doc "The closed set of ban mask forms, in no particular order."
  @spec ban_mask_forms() :: [ban_mask_form()]
  def ban_mask_forms, do: Map.values(@ban_mask_forms)

  @doc """
  The ban type `subject` wants `/kb` and the Kickban menu entry to use.

  Default `:host`, the `*!*@host` ban `/kb` always sent before this setting
  existed, so a subject who never opens settings sees no change. An absent
  key, a missing row and a stored value outside the closed set all read back
  as the default: an unknown value must never turn into a wider or narrower
  ban than the subject chose.

  Read by the CLIENT when it composes the ban; nothing on the server acts on
  it, so there is no live-retune bridge (the `upload_confirm_enabled`
  posture).
  """
  @spec get_ban_mask_form(Subject.t()) :: ban_mask_form()
  def get_ban_mask_form({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        @ban_mask_form_default

      %Settings{data: data} ->
        Map.get(@ban_mask_forms, data[@ban_mask_form_key], @ban_mask_form_default)
    end
  end

  @doc """
  Stores the ban type for `subject`, given as its wire string (`"nick"`,
  `"host"`, `"user_host"`).

  Anything else — another string, `nil`, a number, an atom — is a changeset
  error on `:ban_mask_form` and nothing is written. The default `"host"`
  DELETES the key rather than storing it, so the default has one spelling
  in storage (the `put_upload_confirm_enabled/2` rule).
  """
  @spec put_ban_mask_form(Subject.t(), term()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_ban_mask_form({_, _} = subject, value) do
    case Map.fetch(@ban_mask_forms, value) do
      {:ok, form} ->
        stored = if form == @ban_mask_form_default, do: nil, else: value
        update_data(subject, &put_or_delete(&1, @ban_mask_form_key, stored))

      :error ->
        settings_field_error(
          :ban_mask_form,
          subject,
          "must be one of #{inspect(Map.keys(@ban_mask_forms))}"
        )
    end
  end

  # ---------------------------------------------------------------------------
  # ignores accessors (#162 — the /ignore mask list, honoured server-side)
  # ---------------------------------------------------------------------------

  @ignores_key "ignores"

  # Cap per (subject, network). Same reasoning as @aliases_max_count — a
  # user-writable list needs a boundary, and no human ignores a hundred people.
  @ignores_max_per_network 100

  @typedoc """
  The `/ignore` list (#162, issue 2294): `network_slug => [entry]`, every
  entry a normalised `Grappa.IRC.Ignore` — a `nick!user@host` glob and an
  OPTIONAL glob over the message text.

  This is the DECODED shape. On disk each entry is the JSON map
  `Grappa.IRC.Ignore.encode/1` writes, and a value left by a node predating
  issue 2294 is a bare mask STRING, which `Ignore.decode/1` reads as an entry
  with no text pattern (see there for why that door exists and is not a
  second storage pattern).

  Its OWN key, deliberately NOT a field inside `notification_prefs` beside
  `muted_targets` — vjt's ruling on #162. The two look alike (both deny, both
  network-keyed, both fold the same way) but answer different questions: a
  mute is "this ROOM is noisy" and only suppresses attention; an ignore is
  "this PERSON is a problem" and drops the message before it exists. One
  shared shape would carry a field meaningless on half its rows.

  Keyed by the network SLUG rather than a composite `channel_key`: an ignore
  has no target — it applies everywhere the sender speaks on that network.
  The network is in the key for the #1038 reason (the same nick on two
  networks is two people).
  """
  @type ignores :: %{String.t() => [Ignore.t()]}

  @doc """
  The ignore entries for `subject` on `network_slug`. Never fails: an absent
  row, absent key, or malformed value reads as `[]` — an unreadable ignore
  list must fail OPEN (messages delivered), never closed (a user silently
  ignoring everyone).
  """
  @spec get_ignores(Subject.t(), String.t()) :: [Ignore.t()]
  def get_ignores({_, _} = subject, network_slug) when is_binary(network_slug) do
    case fetch_existing_or_nil(subject) do
      nil -> []
      %Settings{data: data} -> entries_for(data[@ignores_key], network_slug)
    end
  end

  # Lenient reader: a value that is not the map/list we wrote reads as
  # "nothing ignored" rather than raising on the inbound hot path. The
  # per-entry leniency (and the legacy bare-string encoding) lives in
  # `Ignore.decode_all/1`, so there is ONE decoder and not one per caller.
  defp entries_for(%{} = by_network, slug), do: by_network |> Map.get(slug) |> Ignore.decode_all()
  defp entries_for(_, _), do: []

  @doc """
  Adds one entry for `subject` on `network_slug`. Idempotent: an already
  present (normalised, so `Spambot` and `spambot!*@*` are the same) ENTRY is
  a no-op success. Rejects an unparseable mask with `{:error, :invalid_mask}`,
  an unusable text pattern with `{:error, :invalid_text_pattern}`, and a full
  list with `{:error, :list_full}`.

  Identity is the WHOLE entry (issue 2294), not the mask: the same relay mask
  carrying two different text patterns is two bridged authors and therefore
  two entries. `text_pattern` is `nil` for the #162 entry.

  Returns the resulting list so the caller can sync a live session. Newest
  first — the list is small, order is not a contract, and a prepend is the
  idiomatic write.
  """
  @typedoc """
  What a mutation did, next to the normalised mask it did it to and the list
  it left behind. The verb reports the outcome on the NORMALISED mask
  (`removed spambot!*@*`) because `/unignore spambot` acts on a mask the
  operator never typed, and an idempotent re-add is only honest if it says
  `already ignored`; the list is for the session re-sync, not the reply.
  """
  @type ignore_outcome :: :added | :already_ignored | :removed | :not_ignored

  @spec add_ignore(
          Subject.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          Identifier.casemapping()
        ) ::
          {:ok, :added | :already_ignored, Ignore.t(), [Ignore.t()]}
          | {:error, Ignore.error() | :list_full | Ecto.Changeset.t() | :db_unavailable}
  def add_ignore({_, _} = subject, network_slug, raw_mask, raw_text, casemapping)
      when is_binary(network_slug) and is_binary(raw_mask) and is_atom(casemapping) do
    with {:ok, entry} <- Ignore.normalize(raw_mask, raw_text, casemapping) do
      case update_data(subject, &insert_ignore(&1, network_slug, entry)) do
        {:ok, %Settings{data: data}} -> {:ok, :added, entry, entries_for(data[@ignores_key], network_slug)}
        {:error, {:unchanged, current}} -> {:ok, :already_ignored, entry, current}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Removes one entry (normalised before comparing, so `/unignore spambot`
  removes `spambot!*@*`). Idempotent: removing an absent entry is
  `{:ok, :not_ignored, entry, list}`.

  The `text_pattern` is part of what is matched (issue 2294), so an
  `/unignore` is the EXACT inverse of the `/ignore` that wrote the entry: a
  removal naming no pattern removes the pattern-LESS entry and leaves a
  targeted one standing. Anything looser would make one verb able to delete
  a rule the operator never named.
  """
  @spec remove_ignore(
          Subject.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          Identifier.casemapping()
        ) ::
          {:ok, :removed | :not_ignored, Ignore.t(), [Ignore.t()]}
          | {:error, Ignore.error() | Ecto.Changeset.t() | :db_unavailable}
  def remove_ignore({_, _} = subject, network_slug, raw_mask, raw_text, casemapping)
      when is_binary(network_slug) and is_binary(raw_mask) and is_atom(casemapping) do
    with {:ok, entry} <- Ignore.normalize(raw_mask, raw_text, casemapping) do
      case update_data(subject, &delete_ignore(&1, network_slug, entry)) do
        {:ok, %Settings{data: data}} -> {:ok, :removed, entry, entries_for(data[@ignores_key], network_slug)}
        {:error, {:unchanged, current}} -> {:ok, :not_ignored, entry, current}
        {:error, _} = error -> error
      end
    end
  end

  # Both run inside `update_data/2`'s transaction: `data` is the committed
  # blob, so the membership test, the cap and the new list all describe the
  # state this write replaces (issue 2755). A no-op rolls back with the list it
  # saw, so it writes nothing and leaves no settings row behind.
  @spec insert_ignore(map(), String.t(), Ignore.t()) :: map()
  defp insert_ignore(data, slug, entry) do
    current = entries_for(data[@ignores_key], slug)

    cond do
      entry in current -> Repo.rollback({:unchanged, current})
      length(current) >= @ignores_max_per_network -> Repo.rollback(:list_full)
      true -> store_ignores(data, slug, [entry | current])
    end
  end

  @spec delete_ignore(map(), String.t(), Ignore.t()) :: map()
  defp delete_ignore(data, slug, entry) do
    current = entries_for(data[@ignores_key], slug)
    if entry not in current, do: Repo.rollback({:unchanged, current})
    store_ignores(data, slug, List.delete(current, entry))
  end

  # An empty per-network list deletes that network's key, and an empty map
  # deletes the whole key — a fresh subject already reads `[]`, so an explicit
  # empty would be a second spelling of the default (the put_or_delete rule).
  @spec store_ignores(map(), String.t(), [Ignore.t()]) :: map()
  defp store_ignores(data, slug, entries) do
    by_network =
      case data[@ignores_key] do
        %{} = m -> m
        _ -> %{}
      end

    next =
      case entries do
        [] -> Map.delete(by_network, slug)
        _ -> Map.put(by_network, slug, Enum.map(entries, &Ignore.encode/1))
      end

    put_or_delete(data, @ignores_key, if(next == %{}, do: nil, else: next))
  end

  # ---------------------------------------------------------------------------
  # dcc_auto_accept accessors (issue 2143 — per-network DCC auto-accept opt-in)
  # ---------------------------------------------------------------------------

  @dcc_auto_accept_key "dcc_auto_accept"

  @typedoc """
  The per-network DCC auto-accept opt-in (issue 2143): `network_slug => true`.

  Only ENABLED networks appear. `false` is stored as absence — the
  `put_or_delete/3` rule `put_upload_confirm_enabled/2` and the ignore list
  already follow, so there is one spelling of "off" rather than two.

  Network-keyed for the #1038 reason the ignore list is: the same nick on two
  networks is two people, and trusting one of them says nothing about the
  other.
  """
  @type dcc_auto_accept :: %{String.t() => true}

  @doc """
  Whether `subject` has turned DCC auto-accept ON for `network_slug`.

  Default `false`, and EVERY failure reaches it: absent row, absent key, a
  value that is not the map we wrote, or a per-network value that is not the
  literal `true`.

  ⚠️ **The lenient read fails CLOSED here, the opposite of `get_ignores/2`
  twenty lines up, and the inversion is deliberate.** An unreadable ignore
  list must fail open (messages delivered) because failing closed would
  silently ignore everyone; an unreadable auto-accept must fail closed (the
  banner stays) because failing open hands a peer the spool with no human in
  the loop. The two are lenient in opposite directions because their failure
  modes are not comparable — one costs noise, the other costs consent.

  This is only HALF the gate, and on its own it is the unsafe half: the
  offer must ALSO come from a peer the subject already has an open query
  window with. `Grappa.Session.Server` composes both — see
  `auto_accept_dcc?/2` there.
  """
  @spec get_dcc_auto_accept(Subject.t(), String.t()) :: boolean()
  def get_dcc_auto_accept({_, _} = subject, network_slug) when is_binary(network_slug) do
    case fetch_existing_or_nil(subject) do
      nil -> false
      %Settings{data: data} -> auto_accept_for(data[@dcc_auto_accept_key], network_slug)
    end
  end

  # Two clauses, one shape each, mirroring `masks_for/2`: anything that is not
  # the map we wrote reads as "not enabled", and inside it only the literal
  # `true` counts — a stored `1` or `"yes"` is malformed, not truthy.
  defp auto_accept_for(%{} = by_network, slug), do: Map.get(by_network, slug) == true
  defp auto_accept_for(_, _), do: false

  @doc """
  Turns DCC auto-accept on or off for `subject` on `network_slug`.

  Preserves other keys in `data` (merge semantics). `false` DELETES the
  network's entry and an emptied map deletes the key, so the stored shape
  carries only the networks that are ON.
  """
  @spec put_dcc_auto_accept(Subject.t(), String.t(), boolean()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_dcc_auto_accept({_, _} = subject, network_slug, value)
      when is_binary(network_slug) and is_boolean(value) do
    update_data(subject, fn data ->
      by_network =
        case data[@dcc_auto_accept_key] do
          %{} = m -> m
          _ -> %{}
        end

      next =
        if value,
          do: Map.put(by_network, network_slug, true),
          else: Map.delete(by_network, network_slug)

      put_or_delete(data, @dcc_auto_accept_key, if(next == %{}, do: nil, else: next))
    end)
  end

  # ---------------------------------------------------------------------------
  # auto_away_debounce_seconds accessors (#348)
  # ---------------------------------------------------------------------------

  @doc """
  Smallest debounce, in seconds, this boundary accepts.

  Exposed so callers and tests read the bound from the one constant that
  defines it instead of restating the number.
  """
  @spec auto_away_debounce_seconds_min() :: unquote(@auto_away_debounce_seconds_min)
  def auto_away_debounce_seconds_min, do: @auto_away_debounce_seconds_min

  @doc """
  Largest debounce, in seconds, this boundary accepts. See
  `auto_away_debounce_seconds_min/0`.
  """
  @spec auto_away_debounce_seconds_max() :: unquote(@auto_away_debounce_seconds_max)
  def auto_away_debounce_seconds_max, do: @auto_away_debounce_seconds_max

  @doc """
  Returns the stored auto-away debounce preference for `subject`.

  `nil` means "no preference" — the caller keeps the server-wide default.
  A stored value that is malformed or out of the accepted range reads
  back as `nil` too: a corrupted row degrades to the default rather than
  to an arbitrary delay, mirroring `get_upload_ttl_seconds/1`.
  """
  @spec get_auto_away_debounce_seconds(Subject.t()) :: auto_away_debounce()
  def get_auto_away_debounce_seconds({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        decode_auto_away_debounce(data[@auto_away_debounce_seconds_key])
    end
  end

  @doc """
  Sets the auto-away debounce preference for `subject` and announces it.

  Accepts `nil` (clear — back to the server default), `:disabled` (OFF —
  stored as the `0` sentinel) or an integer in
  `#{@auto_away_debounce_seconds_min}..#{@auto_away_debounce_seconds_max}`
  seconds. Anything else, the integer `0` included, is a changeset error
  on `:auto_away_debounce_seconds`: `0` is the OFF *sentinel*, not a
  zero-second delay a caller may ask for.

  `subject_label` is the user-rooted PubSub topic root
  (`Grappa.Subject.label/1`), taken as an argument rather than looked up
  here for the same reason `Grappa.Notify.add/4` takes it: routing is
  the caller's knowledge, and a hidden second query to recover it would
  make every write pay for it.

  On success the change goes out on BOTH surfaces (see
  `broadcast_auto_away_debounce/2`) — a value nobody hears about would
  leave live sessions waiting on the old delay until they restart.
  Nothing is announced when the write is rejected or the DB is down.

  Preserves other keys in `data` (merge semantics, mirror of
  `put_upload_ttl_seconds/2`).
  """
  @spec put_auto_away_debounce_seconds(Subject.t(), auto_away_debounce(), String.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_auto_away_debounce_seconds({_, _} = subject, value, subject_label)
      when is_binary(subject_label) do
    with :ok <- validate_auto_away_debounce_seconds(value, subject),
         {:ok, saved} <- update_data(subject, &put_auto_away_debounce(&1, value)) do
      # AFTER the transaction returned, never inside it: a retried attempt
      # (`BusyRetry` wraps `update_data/2`'s transaction) would re-announce a
      # change that had been rolled back.
      :ok = broadcast_auto_away_debounce(value, subject_label)
      {:ok, saved}
    end
  end

  # Two audiences, two shapes, one write.
  #
  #   * the bridge topic — a raw term for the subject's live
  #     `Session.Server` processes, which need the atom to tell OFF from
  #     a delay and must not have to parse a wire map;
  #   * the user topic — the JSON-encodable wire event for the subject's
  #     other devices, so a knob turned on the phone shows up on the
  #     laptop.
  #
  # A wire map on the bridge would be a lie about the audience; a raw
  # term on the user topic would crash Phoenix's fastlane during fan-out
  # (the CLAUDE.md PubSub invariant).
  @spec broadcast_auto_away_debounce(auto_away_debounce(), String.t()) :: :ok
  defp broadcast_auto_away_debounce(value, subject_label) do
    :ok =
      Phoenix.PubSub.broadcast(
        Grappa.PubSub,
        Topic.user_settings(subject_label),
        {:auto_away_debounce_changed, value}
      )

    :ok =
      Grappa.PubSub.broadcast_event(
        Topic.user(subject_label),
        Wire.auto_away_debounce_changed(value)
      )
  end

  # Write-side twin of `decode_auto_away_debounce/1`: `:disabled` is the `0`
  # sentinel on the JSON side, `nil` clears the key back to the server default.
  @spec put_auto_away_debounce(map(), auto_away_debounce()) :: map()
  defp put_auto_away_debounce(data, :disabled),
    do: Map.put(data, @auto_away_debounce_seconds_key, 0)

  defp put_auto_away_debounce(data, value),
    do: put_or_delete(data, @auto_away_debounce_seconds_key, value)

  @spec decode_auto_away_debounce(term()) :: auto_away_debounce()
  defp decode_auto_away_debounce(0), do: :disabled

  defp decode_auto_away_debounce(n)
       when is_integer(n) and n >= @auto_away_debounce_seconds_min and
              n <= @auto_away_debounce_seconds_max,
       do: n

  defp decode_auto_away_debounce(_), do: nil

  @spec validate_auto_away_debounce_seconds(term(), Subject.t()) ::
          :ok | {:error, Ecto.Changeset.t()}
  defp validate_auto_away_debounce_seconds(nil, _), do: :ok
  defp validate_auto_away_debounce_seconds(:disabled, _), do: :ok

  defp validate_auto_away_debounce_seconds(n, _)
       when is_integer(n) and n >= @auto_away_debounce_seconds_min and
              n <= @auto_away_debounce_seconds_max,
       do: :ok

  defp validate_auto_away_debounce_seconds(_, subject) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    cs =
      %Settings{}
      |> Settings.changeset(attrs)
      |> Ecto.Changeset.add_error(
        :auto_away_debounce_seconds,
        "must be an integer between #{@auto_away_debounce_seconds_min} and " <>
          "#{@auto_away_debounce_seconds_max} seconds, 0 to disable, or null"
      )

    {:error, cs}
  end

  # ---------------------------------------------------------------------------
  # Leave-reason accessors (issue 2150)
  # ---------------------------------------------------------------------------

  # issue 2150 — the remembered QUIT/PART message, and the reason the
  # bouncer sends when IT marks the subject away. Two keys, ONE shape and
  # ONE validator: both are free text bound for a single IRC line, both
  # refuse CR/LF/NUL at SAVE time, and for both the empty string is the
  # same state as no key at all.
  @quit_part_reason_key "quit_part_reason"
  @auto_away_reason_key "auto_away_reason"

  # Structural bound on either leave reason — the same treatment
  # `@alias_expansion_max_bytes` gives its own user-writable string: a
  # subject-writable blob carries a ceiling at the write boundary or it is
  # a storage vector. 512 is RFC 1459's whole-line cap, which is the
  # largest number that can mean anything here.
  #
  # It is NOT a promise the reason arrives intact: the ircd prepends a
  # source prefix whose length we cannot know, so a reason near the cap is
  # truncated upstream. The bound exists to keep the STORE finite; the
  # wire's own limit is the wire's business.
  #
  # Bytes, not graphemes — `String.length/1` would admit up to four times
  # the material for the same number, and the framing layer counts bytes.
  @leave_reason_max_bytes 512

  @typedoc """
  issue 2150 — one remembered leave reason.

    * `nil` — nothing stored. The caller keeps whatever it does today: the
      `"user-disconnect"` fallback for QUIT, a bare PART, and
      `Grappa.Session.AwayState.auto_away_reason/0` for the timed away.
    * `String.t()` — the text to send instead.

  There is no third state. The empty string is NOT one: it is normalised
  to `nil` at the write boundary and the key is deleted, so "no default"
  has exactly one spelling in storage and every reader downstream can test
  for `nil` alone.
  """
  @type leave_reason :: String.t() | nil

  @doc """
  The byte ceiling on one leave reason. Public so callers and tests read
  the bound from the constant that enforces it instead of restating it.
  """
  @spec leave_reason_max_bytes() :: unquote(@leave_reason_max_bytes)
  def leave_reason_max_bytes, do: @leave_reason_max_bytes

  @doc """
  The subject's remembered QUIT/PART message, or `nil` when they have
  none.

  `nil` is also what a malformed stored value reads back as — a corrupted
  row degrades to "no default" rather than to a value no writer of ours
  could have produced, mirroring `get_upload_ttl_seconds/1`.
  """
  @spec get_quit_part_reason(Subject.t()) :: leave_reason()
  def get_quit_part_reason({_, _} = subject),
    do: read_leave_reason(subject, @quit_part_reason_key)

  @doc """
  Stores the subject's QUIT/PART default and announces it to their other
  devices.

  Pass `nil` or `""` to clear it — both delete the key (see
  `t:leave_reason/0`). Anything carrying CR/LF/NUL, exceeding
  `leave_reason_max_bytes/0`, or that is not a binary at all is a
  changeset error on `:quit_part_reason`.

  ## Why the guard runs HERE and not at `/quit` time

  A reason refused only when it is USED would leave the subject with a
  setting that looks saved and never applies — the failure is invisible
  at exactly the moment they cannot see it, since a QUIT is the last
  thing their client does. Refusing at save time makes the 422 land in
  the drawer, next to the field that caused it.

  `subject_label` is the user-rooted PubSub topic root
  (`Grappa.Subject.label/1`), taken as an argument for the same reason
  `put_auto_away_debounce_seconds/3` takes it: routing is the caller's
  knowledge.

  ## One surface, not two

  Unlike the auto-away pair, this announces ONLY on the user topic. The
  value is resolved per-REQUEST at the web edge, so no live
  `Session.Server` holds a copy that could go stale, and a bridge
  broadcast would be a message with no reader. Nothing is announced when
  the write is rejected.
  """
  @spec put_quit_part_reason(Subject.t(), term(), String.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_quit_part_reason({_, _} = subject, value, subject_label)
      when is_binary(subject_label) do
    with {:ok, stored} <- validate_leave_reason(value, :quit_part_reason, subject),
         {:ok, saved} <- write_leave_reason(subject, @quit_part_reason_key, stored) do
      :ok =
        Grappa.PubSub.broadcast_event(
          Topic.user(subject_label),
          Wire.quit_part_reason_changed(stored)
        )

      {:ok, saved}
    end
  end

  @doc """
  The subject's remembered auto-away reason, or `nil` when they have none.

  `nil` means the caller keeps `Grappa.Session.AwayState.auto_away_reason/0`
  — so a subject who never touched this is byte-identical on the wire to
  one from before the setting existed.
  """
  @spec get_auto_away_reason(Subject.t()) :: leave_reason()
  def get_auto_away_reason({_, _} = subject),
    do: read_leave_reason(subject, @auto_away_reason_key)

  @doc """
  Stores the subject's auto-away reason and announces it on BOTH surfaces.

  Same validation and same empty-string-clears rule as
  `put_quit_part_reason/3`; errors land on `:auto_away_reason`.

  The extra surface is the point: this value is carried on live session
  state (read when the session starts, like `auto_away_debounce_ms`), so a
  write that only reached the other devices would leave every running
  session sending the old text until it restarts. The bridge term is what
  makes "a knob turned now applies now" true here — the same contract
  `put_auto_away_debounce_seconds/3` keeps for the delay.
  """
  @spec put_auto_away_reason(Subject.t(), term(), String.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_auto_away_reason({_, _} = subject, value, subject_label)
      when is_binary(subject_label) do
    with {:ok, stored} <- validate_leave_reason(value, :auto_away_reason, subject),
         {:ok, saved} <- write_leave_reason(subject, @auto_away_reason_key, stored) do
      # AFTER the transaction returned, never inside it — a retried attempt
      # would re-announce a change that had been rolled back (the
      # `put_auto_away_debounce_seconds/3` rule).
      :ok =
        Phoenix.PubSub.broadcast(
          Grappa.PubSub,
          Topic.user_settings(subject_label),
          {:auto_away_reason_changed, stored}
        )

      :ok =
        Grappa.PubSub.broadcast_event(
          Topic.user(subject_label),
          Wire.auto_away_reason_changed(stored)
        )

      {:ok, saved}
    end
  end

  # Lenient reader, one shape: anything that is not the non-empty binary a
  # writer of ours could have produced reads as "no default". A stored `""`
  # cannot arise through `validate_leave_reason/3`, but a hand-edited row
  # can carry one and it must mean the same thing as absence.
  @spec read_leave_reason(Subject.t(), String.t()) :: leave_reason()
  defp read_leave_reason(subject, key) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        case data[key] do
          "" -> nil
          reason when is_binary(reason) -> reason
          _ -> nil
        end
    end
  end

  @spec write_leave_reason(Subject.t(), String.t(), leave_reason()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  defp write_leave_reason(subject, key, stored),
    do: update_data(subject, &put_or_delete(&1, key, stored))

  # Returns the value to STORE, so the `""` → `nil` normalisation happens
  # once, here, rather than at each of the two call sites. Both setters
  # then hand `put_or_delete/3` a value it already knows how to delete on.
  @spec validate_leave_reason(term(), atom(), Subject.t()) ::
          {:ok, leave_reason()} | {:error, Ecto.Changeset.t()}
  defp validate_leave_reason(nil, _, _), do: {:ok, nil}
  defp validate_leave_reason("", _, _), do: {:ok, nil}

  defp validate_leave_reason(value, field, subject) when is_binary(value) do
    cond do
      byte_size(value) > @leave_reason_max_bytes ->
        settings_field_error(
          field,
          subject,
          "must be at most #{@leave_reason_max_bytes} bytes"
        )

      not Identifier.safe_line_token?(value) ->
        settings_field_error(
          field,
          subject,
          "must not contain CR, LF or NUL"
        )

      true ->
        {:ok, value}
    end
  end

  defp validate_leave_reason(_, field, subject),
    do: settings_field_error(field, subject, "must be a string, or null to clear it")

  # Builds the `{:error, changeset}` a rejected scalar setting returns, with
  # the message attached to `field`. Named for the shape it produces rather
  # than for its first caller: #1894's suffix validator needs exactly this
  # and a second copy would be the duplication this file's own accessors
  # keep avoiding.
  @spec settings_field_error(atom(), Subject.t(), String.t()) :: {:error, Ecto.Changeset.t()}
  defp settings_field_error(field, subject, message) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    cs =
      %Settings{}
      |> Settings.changeset(attrs)
      |> Ecto.Changeset.add_error(field, message)

    {:error, cs}
  end

  # ---------------------------------------------------------------------------
  # away_nick_suffix accessor (#1894)
  # ---------------------------------------------------------------------------

  # #1894 — the suffix appended to the subject's nick while the bouncer has
  # marked them auto-away, the `away_nick` behaviour of irssi/mIRC/ircII.
  #
  # ONE key, and it is the suffix itself rather than a boolean beside it.
  # Two keys can disagree — `enabled: true` next to no suffix has no
  # meaning, and nothing in a JSON blob stops a client from writing it —
  # whereas a nullable suffix has exactly the two states the feature has.
  #
  # `nil` is the OFF state here, where #348 needed a `0` sentinel for it
  # (`auto_away_debounce_seconds`): there `nil` was already spoken for by
  # "no preference, keep the server-wide default", and a delay has such a
  # default. A suffix does not — the feature ships OFF (see the issue's
  # traffic argument: a NICK is broadcast to every shared channel, twice
  # per idle cycle) — so `nil` is free to mean what it reads as.
  @away_nick_suffix_key "away_nick_suffix"

  @typedoc """
  #1894 — the subject's auto-away nick suffix.

    * `nil` — OFF. The nick is left alone on auto-away, which is what
      every subject got before this setting existed.
    * `String.t()` — appended to the nick when the bouncer marks the
      subject auto-away, and removed again when they come back.

  There is no third state, and the empty string is not one: it normalises
  to `nil` at the write boundary and the key is deleted, so OFF has one
  spelling in storage (the `t:leave_reason/0` rule).
  """
  @type away_nick_suffix :: String.t() | nil

  @doc """
  The subject's auto-away nick suffix, or `nil` when the feature is off
  for them.

  `nil` is also what an unusable stored value reads back as. The reader
  re-runs the same `Grappa.IRC.Identifier.valid_nick_suffix?/1` the writer
  enforced, because this value is CONCATENATED onto an outbound `NICK`
  line: a hand-edited row carrying a space or a CRLF would otherwise reach
  the wire, and "degrade to off" is the only safe reading of a suffix we
  cannot prove legal.
  """
  @spec get_away_nick_suffix(Subject.t()) :: away_nick_suffix()
  def get_away_nick_suffix({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        suffix = data[@away_nick_suffix_key]
        if Identifier.valid_nick_suffix?(suffix), do: suffix, else: nil
    end
  end

  @doc """
  Stores the subject's auto-away nick suffix and announces it on BOTH
  surfaces.

  Pass `nil` or `""` to switch the feature off — both delete the key (see
  `t:away_nick_suffix/0`). Anything that is not a legal nick tail is a
  changeset error on `:away_nick_suffix`.

  ## Why the charset guard runs HERE

  The same argument `put_quit_part_reason/3` makes: a suffix refused only
  when it is USED would leave the subject with a setting that looks saved
  and silently never applies, and the moment it would apply is the moment
  they are not watching — they are idle, which is the whole premise of
  auto-away. Refusing at save time puts the 422 next to the field.

  It is a SYNTAX guard and not a fit check. Whether `nick <> suffix`
  clears the network's `NICKLEN` is per-network, needs a live 005, and
  cannot be decided here; the session answers it at rename time.

  ## Two surfaces, like the auto-away reason

  The value is carried on live session state (read when the session
  starts, next to `auto_away_debounce_ms` and `auto_away_reason`), so a
  write that only reached the subject's other devices would leave every
  running session using the old suffix until it restarts. The bridge
  broadcast is what makes "a knob turned now applies now" true.
  """
  @spec put_away_nick_suffix(Subject.t(), term(), String.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_away_nick_suffix({_, _} = subject, value, subject_label)
      when is_binary(subject_label) do
    with {:ok, stored} <- validate_away_nick_suffix(value, subject),
         {:ok, saved} <-
           update_data(subject, &put_or_delete(&1, @away_nick_suffix_key, stored)) do
      # AFTER the transaction returned, never inside it — a retried attempt
      # would re-announce a change that had been rolled back (the
      # `put_auto_away_debounce_seconds/3` rule).
      :ok =
        Phoenix.PubSub.broadcast(
          Grappa.PubSub,
          Topic.user_settings(subject_label),
          {:away_nick_suffix_changed, stored}
        )

      :ok =
        Grappa.PubSub.broadcast_event(
          Topic.user(subject_label),
          Wire.away_nick_suffix_changed(stored)
        )

      {:ok, saved}
    end
  end

  # Returns the value to STORE, so the `""` -> `nil` normalisation happens
  # once, here, and `put_or_delete/3` is handed something it can delete on.
  @spec validate_away_nick_suffix(term(), Subject.t()) ::
          {:ok, away_nick_suffix()} | {:error, Ecto.Changeset.t()}
  defp validate_away_nick_suffix(nil, _), do: {:ok, nil}
  defp validate_away_nick_suffix("", _), do: {:ok, nil}

  defp validate_away_nick_suffix(value, subject) when is_binary(value) do
    if Identifier.valid_nick_suffix?(value) do
      {:ok, value}
    else
      settings_field_error(
        :away_nick_suffix,
        subject,
        "must be appendable to a nick: nick-tail characters only, " <>
          "at most #{Identifier.max_nick_length() - 1} of them"
      )
    end
  end

  defp validate_away_nick_suffix(_, subject),
    do:
      settings_field_error(
        :away_nick_suffix,
        subject,
        "must be a string, or null to switch the rename off"
      )

  # ---------------------------------------------------------------------------
  # vhost_selection accessors (#228)
  # ---------------------------------------------------------------------------

  @doc """
  Returns the subject's raw vhost self-selection — a list of source-bind
  address strings. Returns `[]` when no row exists, the key is absent, or
  the stored value is malformed.

  This is the RAW persisted list; authorization (each address ∈ the
  subject's allowed set) is enforced by `Grappa.Vhosts` at write, and the
  allowed-set intersection re-clamp happens on read there. This accessor
  stores/returns exactly what `Grappa.Vhosts` persists, mirroring the
  `highlight_patterns` string-list contract.
  """
  @spec get_vhost_selection(Subject.t()) :: [String.t()]
  def get_vhost_selection({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        []

      %Settings{data: data} ->
        case data[@vhost_selection_key] do
          list when is_list(list) -> Enum.filter(list, &is_binary/1)
          _ -> []
        end
    end
  end

  @doc """
  Persists the subject's vhost self-selection (list of address strings),
  preserving other keys in `data` (merge semantics). Validates every
  element is a non-empty binary; authorization is the caller's
  (`Grappa.Vhosts`) responsibility.
  """
  @spec put_vhost_selection(Subject.t(), [String.t()]) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_vhost_selection({_, _} = subject, addresses) when is_list(addresses) do
    with :ok <- validate_vhost_selection(addresses, subject) do
      update_data(subject, &Map.put(&1, @vhost_selection_key, addresses))
    end
  end

  @spec validate_vhost_selection([term()], Subject.t()) :: :ok | {:error, Ecto.Changeset.t()}
  defp validate_vhost_selection(addresses, subject) do
    if Enum.all?(addresses, &(is_binary(&1) and byte_size(&1) > 0)) do
      :ok
    else
      attrs = Subject.put_subject_id(%{data: %{}}, subject)

      cs =
        %Settings{}
        |> Settings.changeset(attrs)
        |> Ecto.Changeset.add_error(:data, "vhost_selection elements must be non-empty strings")

      {:error, cs}
    end
  end

  # ---------------------------------------------------------------------------
  # last_client_prefix64 accessor (#543 — dumb base16 string store)
  # ---------------------------------------------------------------------------

  @doc """
  Returns the subject's last-known client prefix key as the RAW opaque
  base16 string, or `nil` when no row exists, the key is absent, or the
  stored value is malformed (not a non-empty binary).

  This is a dumb string store — decoding the base16 back to the raw
  `client_key` binary is `Grappa.Vhosts.last_client_prefix64/1`'s job.
  Side-effect-free; reads the string key (`:map` JSON round-trip).
  """
  @spec get_last_client_prefix64(Subject.t()) :: String.t() | nil
  def get_last_client_prefix64({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        case data[@last_client_prefix64_key] do
          s when is_binary(s) and byte_size(s) > 0 -> s
          _ -> nil
        end
    end
  end

  @doc """
  Persists the subject's last-known client prefix key (an opaque base16
  string), preserving other keys in `data` (merge semantics). Validates
  the value is a non-empty base16 string; the client_key → base16
  encoding is `Grappa.Vhosts.record_client_source/2`'s responsibility.
  Last-write-wins (a roam replaces the stored key).
  """
  @spec put_last_client_prefix64(Subject.t(), String.t()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_last_client_prefix64({_, _} = subject, hex) when is_binary(hex) do
    with :ok <- validate_base16(hex, subject) do
      update_data(subject, &Map.put(&1, @last_client_prefix64_key, hex))
    end
  end

  @spec validate_base16(String.t(), Subject.t()) :: :ok | {:error, Ecto.Changeset.t()}
  defp validate_base16(hex, subject) do
    if byte_size(hex) > 0 and match?({:ok, _}, Base.decode16(hex)) do
      :ok
    else
      attrs = Subject.put_subject_id(%{data: %{}}, subject)

      cs =
        %Settings{}
        |> Settings.changeset(attrs)
        |> Ecto.Changeset.add_error(
          :last_client_prefix64,
          "must be a non-empty base16 string"
        )

      {:error, cs}
    end
  end

  # ---------------------------------------------------------------------------
  # active_theme_id accessor (#75 themes)
  # ---------------------------------------------------------------------------

  @doc """
  Returns the subject's active (day/light) theme id, or `nil` when no row
  exists, the key is absent, or the stored value is malformed.

  `nil` means "no theme chosen" — the caller
  (`Grappa.Themes.get_active_theme_pair/1`) falls back to the client/default
  look. Reads with the string key (`:map` JSON round-trip).
  """
  @spec get_active_theme_id(Subject.t()) :: pos_integer() | nil
  def get_active_theme_id({_, _} = subject),
    do: get_theme_pointer(subject, @active_theme_id_key)

  @doc """
  Returns the subject's night (dark) theme id (#358), or `nil` when it is
  unset/malformed. `nil` means the day slot applies in both modes (the #75
  single-pick behaviour).
  """
  @spec get_dark_theme_id(Subject.t()) :: pos_integer() | nil
  def get_dark_theme_id({_, _} = subject),
    do: get_theme_pointer(subject, @dark_theme_id_key)

  # Shared reader for either theme-pointer JSON key — a positive integer or nil.
  @spec get_theme_pointer(Subject.t(), String.t()) :: pos_integer() | nil
  defp get_theme_pointer(subject, key) do
    case fetch_existing_or_nil(subject) do
      nil ->
        nil

      %Settings{data: data} ->
        case data[key] do
          n when is_integer(n) and n > 0 -> n
          _ -> nil
        end
    end
  end

  @doc """
  Atomically sets the day/night theme pair (#358) in ONE `data` update: the
  `active_theme_id` (light) key always to `light_id`, and the `dark_theme_id`
  key to `dark_id` (or deletes it when `nil`). A single write so a bad dark
  never leaves a half-applied pair. Validates both ids are `nil`/positive;
  confirming they reference readable themes is the caller's job
  (`Grappa.Themes.set_active_theme_pair/3`).
  """
  @spec put_theme_pair(Subject.t(), pos_integer(), pos_integer() | nil) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_theme_pair({_, _} = subject, light_id, dark_id) do
    with :ok <- validate_theme_pointer(light_id, subject, :active_theme_id),
         :ok <- validate_theme_pointer(dark_id, subject, :dark_theme_id) do
      update_data(subject, fn data ->
        data
        |> put_or_delete(@active_theme_id_key, light_id)
        |> put_or_delete(@dark_theme_id_key, dark_id)
      end)
    end
  end

  @spec validate_theme_pointer(term(), Subject.t(), atom()) :: :ok | {:error, Ecto.Changeset.t()}
  defp validate_theme_pointer(nil, _, _), do: :ok
  defp validate_theme_pointer(n, _, _) when is_integer(n) and n > 0, do: :ok

  defp validate_theme_pointer(_, subject, field) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    cs =
      %Settings{}
      |> Settings.changeset(attrs)
      |> Ecto.Changeset.add_error(field, "must be a positive integer or null")

    {:error, cs}
  end

  @doc """
  How many subjects (users AND visitors) currently have theme `theme_id` set as
  their active theme (#299 item 9 — the real "in use" metric, distinct from the
  copy-popularity `apply_count`). `active_theme_id` is a JSON key in `data`, so
  the count is a `json_extract` predicate over `user_settings`.
  """
  @spec count_active_theme_users(pos_integer()) :: non_neg_integer()
  def count_active_theme_users(theme_id) when is_integer(theme_id) do
    Settings
    |> where([s], fragment("json_extract(?, '$.active_theme_id')", s.data) == ^theme_id)
    |> Repo.aggregate(:count, :id)
  end

  @doc """
  Active-theme usage counts for EVERY theme in one pass: `%{theme_id => count}`
  (#299 item 9). The batched sibling of `count_active_theme_users/1` — the
  gallery/owned listings use it to populate each theme's `in_use` without an
  N+1. Rows with no active theme (`json_extract` → NULL) are excluded.
  """
  @spec active_theme_counts() :: %{pos_integer() => non_neg_integer()}
  def active_theme_counts do
    Settings
    |> group_by([s], fragment("json_extract(?, '$.active_theme_id')", s.data))
    |> select([s], {fragment("json_extract(?, '$.active_theme_id')", s.data), count(s.id)})
    |> Repo.all()
    |> Enum.reject(fn {theme_id, _} -> is_nil(theme_id) end)
    |> Map.new()
  end

  # ---------------------------------------------------------------------------
  # aliases accessors (#385 user-defined command aliases)
  # ---------------------------------------------------------------------------

  @doc """
  Returns the subject's user-defined command aliases as a
  `%{name => expansion}` map (both strings).

  Returns `%{}` when no row exists, the `"aliases"` key is absent, or the
  stored value is malformed (not a map). Non-`string => string` entries are
  filtered out defensively (a miscoded writer could leave a stray shape after
  a JSON round-trip). Side-effect-free — does NOT create the row.

  Reads with the string key `"aliases"` (Ecto `:map` decodes JSON with string
  keys after a DB round-trip).
  """
  @spec get_aliases(Subject.t()) :: %{String.t() => String.t()}
  def get_aliases({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        %{}

      %Settings{data: data} ->
        case data[@aliases_key] do
          %{} = stored -> sanitize_aliases_read(stored)
          _ -> %{}
        end
    end
  end

  @doc """
  Replaces the subject's alias map, preserving other keys in `data` (merge
  semantics, like `put_notification_prefs/2`). An empty map clears all aliases.

  ## Validation (structural — the boundary the server owns)

    * Every key AND value must be a string. Each name is trimmed +
      lowercased; each expansion trimmed.
    * A name must be non-empty, contain no whitespace (it is a command verb),
      and be at most #{@verb_max_bytes} bytes — the verb rule
      `increment_command_count/2` applies too.
    * An expansion must be non-empty and at most #{@alias_expansion_max_bytes}
      bytes.
    * At most #{@aliases_max_count} aliases total.

  Expansion grammar (`$1..$9` / `$*` / implicit append), builtin-collision
  precedence, and recursion depth are enforced client-side (cic owns the
  DISPATCH table) — NOT here. Errors are added on the synthetic `:aliases`
  changeset field so they surface as `field_errors.aliases` in the 422
  envelope.
  """
  @spec set_aliases(Subject.t(), %{optional(String.t()) => term()}) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def set_aliases({_, _} = subject, aliases) when is_map(aliases) do
    with {:ok, normalized} <- validate_and_normalize_aliases(aliases, subject) do
      update_data(subject, &Map.put(&1, @aliases_key, normalized))
    end
  end

  # ---------------------------------------------------------------------------
  # command_counts accessors (issue 2584 — the `/` menu's "most used first")
  # ---------------------------------------------------------------------------

  @typedoc """
  Issue 2584 — verb => how many times the subject sent it. The verb is the
  normalised one (the alias-name rule), the count at least 1: a verb never
  sent is absent, never `0`.
  """
  @type command_counts :: %{String.t() => pos_integer()}

  @doc """
  Returns how many times the subject sent each command verb.

  `%{}` when no row exists, the key is absent, or the stored value is not a
  map; an entry that is not `string => pos_integer` is dropped. Side-effect
  free — does NOT create the row.
  """
  @spec get_command_counts(Subject.t()) :: command_counts()
  def get_command_counts({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil -> %{}
      %Settings{data: data} -> read_command_counts(data)
    end
  end

  @doc """
  Counts one use of `verb` and answers the subject's WHOLE count map, so the
  device that sent the command catches up with the others as it counts.

  The verb follows the alias-name rule — trimmed, lowercased, non-empty, no
  whitespace, at most #{@verb_max_bytes} bytes — because it is cic's to name
  (a DISPATCH builtin or one of the subject's aliases, by the name typed) and
  the server holds only the shape. Once the map holds
  #{@command_counts_max_count} distinct verbs a NEW one is refused and nothing
  is written; a verb already there always counts. Errors land on the
  synthetic `:command_counts` field (`field_errors.command_counts` in the 422
  envelope).

  The increment, ceiling included, runs inside `update_data/2`'s one
  transaction: two devices sending at once both count, which a count read
  outside it would not (#1375).
  """
  @spec increment_command_count(Subject.t(), String.t()) ::
          {:ok, command_counts()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def increment_command_count({_, _} = subject, verb) when is_binary(verb) do
    with {:ok, verb} <- normalize_command_verb(verb, subject),
         {:ok, %Settings{data: data}} <- update_data(subject, &bump_command_count(&1, verb)) do
      counts = read_command_counts(data)

      if Map.has_key?(counts, verb),
        do: {:ok, counts},
        else:
          settings_field_error(
            :command_counts,
            subject,
            "too many distinct command verbs (max #{@command_counts_max_count})"
          )
    end
  end

  # ---------------------------------------------------------------------------
  # display_prefs accessors (#449 server-backed display preferences)
  # ---------------------------------------------------------------------------

  @doc """
  Default display preferences applied when a subject has no row OR the
  `"display_prefs"` key is absent: `"hms"` timestamps, monochrome nicklist,
  an empty presence-filter map (every channel follows the size default),
  the mobile window bar SHOWN (#1766 is an opt-out, never a default change),
  mIRC formatting RENDERED (#2029 is an opt-in: colours keep working as
  they do today until a reader asks for them to stop), mention rows BOLD
  (issue 2167 is an opt-out, like #1766: the bold exists today, so leaving it
  on is the no-change default), dates in `"auto"` notation (issue 2270 —
  the viewer's resolved locale decides, which is what the five buggy call
  sites were already TRYING to do, so this default changes nothing on screen),
  and texts in the `"auto"` language (issue 362 — the browser's).
  """
  @dialyzer {:nowarn_function, default_display_prefs: 0}
  @spec default_display_prefs() :: display_prefs()
  def default_display_prefs do
    %{
      time_format: "hms",
      colored_nicklist: false,
      presence_filter: %{},
      show_bottom_bar: true,
      strip_formatting: false,
      show_event_badge: false,
      bold_mentions: true,
      date_format: @default_display_date_format,
      language: @default_display_language
    }
  end

  @doc """
  Returns the `display_prefs` map for `subject`, filling any missing key
  from `default_display_prefs/0` so the shape is always complete.

  Falls back to defaults when no row exists, the `"display_prefs"` key is
  absent, or the stored value is malformed. Side-effect-free; reads string
  keys (Ecto `:map` JSON round-trip). Defensively drops presence entries
  whose value is not `"show"`/`"hide"` — the tri-state never surfaces a
  third value to callers.
  """
  @spec get_display_prefs(Subject.t()) :: display_prefs()
  def get_display_prefs({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      nil ->
        default_display_prefs()

      %Settings{data: data} ->
        case data[@display_prefs_key] do
          %{} = stored -> merge_display_with_defaults(stored)
          _ -> default_display_prefs()
        end
    end
  end

  @doc """
  Whether `subject` has ever persisted a well-formed `display_prefs` blob.

  `get_display_prefs/1` always returns a complete shape from defaults, so the
  GET payload alone cannot tell "never written" from "written == defaults".
  The client's seed-up-once (#449 Fork B) needs that distinction: absent ⇒
  push the local values up (never clobber another device's config); present ⇒
  the server wins. This predicate is the explicit, additive signal the
  controller surfaces as `persisted` in the wire envelope.

  Mirrors `get_display_prefs/1`'s own map guard: a malformed (non-map) stored
  value counts as NOT persisted, so the client seeds up and the row self-heals.
  """
  @spec display_prefs_persisted?(Subject.t()) :: boolean()
  def display_prefs_persisted?({_, _} = subject) do
    case fetch_existing_or_nil(subject) do
      %Settings{data: data} -> is_map(data[@display_prefs_key])
      nil -> false
    end
  end

  @doc """
  Sets the `display_prefs` map for `subject`, preserving other `data` keys
  (merge semantics). Full-map replace of the `display_prefs` sub-object — no
  PATCH/diff (mirrors `put_notification_prefs/2`).

  ## Validation (errors on the synthetic `:display_prefs` field → 422)

    * `time_format` ∈ #{inspect(@display_time_formats)}.
    * `colored_nicklist` is a boolean.
    * `show_event_badge` (#2037 B) is a boolean, default FALSE — the ONE
      display pref whose default takes something away. vjt's #2037 ruling
      puts `!messaggi` behind an opt-in, so the sidebar's faint events pill
      stops rendering unless asked for. Note what "events" spans: every kind
      outside `@content_kinds`, which includes `topic`, `kick` and
      `server_event` — the three deliberately OUTSIDE
      `Message.suppressed_presence_kinds/0` (#458). A kick therefore stops
      contributing to a badge by default; if one must stay loud it belongs in
      the mention/severity channel (#267), not back in the message bucket.
    * `show_bottom_bar` (#1766), `strip_formatting` (#2029) and
      `bold_mentions` (issue 2167) are booleans IF PRESENT; an absent key
      takes the default. Every key added since the shape first shipped
      tolerates absence, and that asymmetry is deliberate — see
      `fetch_optional_display_bool/3`.
    * `bold_mentions` (issue 2167) is the first of them whose default is
      TRUE, i.e. the first OPT-OUT of something currently on screen. vjt's
      ruling put cosmetic knobs behind first-class validated preferences
      rather than the free-form custom CSS block that was asked for
      ("così sono accessibili a tutti"), and this is the first one. The
      constraint that rides with it is a CLIENT-side stylesheet invariant,
      not a server one: the bold is what tells a mention row from a
      watchlist-highlight row, so the opt-out must not collapse the two.
    * `date_format` (issue 2270) ∈ #{inspect(@display_date_formats)} IF
      PRESENT; an absent key takes `"auto"`. The second closed-set STRING
      here, and the asymmetry with the optional booleans is deliberate:
      absent ⇒ default (an older bundle must keep persisting its other
      prefs), present-but-outside-the-set ⇒ 422 rather than a silent coerce
      to `"auto"`, which would report a successful save of a preference the
      subject never chose.
    * `language` (issue 362) is `"auto"` or anything shaped like a language
      code, at most #{@display_language_max_bytes} bytes. The set is open
      because the client that has the texts may be newer than this server, and
      a refused code would refuse the whole map. The client reads a code that
      it does not have as `"auto"`.
      An ABSENT key KEEPS the stored value, unlike every other key: a client
      that predates it, open on another device, would otherwise reset the
      language of the account with each preference it saves.
    * `presence_filter` is a `%{channel_key => "show" | "hide"}` map. Any
      other value (a boolean, a third state) is REJECTED — the tri-state's
      unset is the ABSENCE of a key, never a stored value, so the server
      must never accept nor emit a flattened form.
    * Bounds: at most #{@presence_filter_max_count} pins, each key at most
      #{@channel_key_max_bytes} bytes (DOS guard, like `@aliases_max_count`).

  Accepts string- OR atom-keyed input (the wire is string-keyed); stores
  string keys so reads are stable across the JSON round-trip.
  """
  @spec put_display_prefs(Subject.t(), map()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t() | :db_unavailable}
  def put_display_prefs({_, _} = subject, prefs) when is_map(prefs) do
    with {:ok, normalized} <- validate_and_normalize_display_prefs(prefs, subject) do
      update_data(subject, fn data ->
        Map.put(data, @display_prefs_key, keep_stored_language(normalized, data))
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # #1375 — the single write path for every `data` key. `fun` receives the
  # CURRENT `data` map and returns the next one; it must be pure, because a
  # `BusyRetry` retry replays the whole transaction and therefore replays it.
  #
  # Read and write are ONE `BEGIN IMMEDIATE` transaction (see the moduledoc):
  # SQLite serialises writers at the file level, so a concurrent writer waits
  # for this commit and then reads the merged blob, instead of overwriting it
  # from a snapshot taken before it.
  #
  # `fun` refuses by `Repo.rollback/1` with an `abort_reason()`: nothing is
  # written, and a row `get_or_init!/1` inserted for it is undone too.
  @typep abort_reason :: :not_found | :list_full | {:unchanged, [Ignore.t()]} | Ecto.Changeset.t()
  @spec update_data(Subject.t(), (map() -> map())) ::
          {:ok, Settings.t()} | {:error, abort_reason() | :db_unavailable}
  defp update_data(subject, fun), do: write_transaction(fn -> update_data!(subject, fun) end)

  # The write path MINUS the frame, for a caller already inside one (#1374
  # P-S7: `Grappa.Visitors.create_anon/4`). Splitting it here rather than
  # giving the `!` seam its own body is what keeps the two doors honest — a
  # future key added to `update_data/2` cannot be missing from the seam,
  # because there is only the one body to add it to.
  @spec update_data!(Subject.t(), (map() -> map())) :: Settings.t()
  defp update_data!(subject, fun) do
    case get_or_init!(subject) do
      {:ok, settings} -> write_data!(settings, fun.(settings.data))
      {:error, cs} -> Repo.rollback(cs)
    end
  end

  # The retry goes OUTSIDE the transaction and the transaction INSIDE it — the
  # `Grappa.Visitors.create_anon/4` nesting. A retry loop opened inside an
  # already-open transaction would sleep while holding that transaction's
  # connection, extending the very contention it waits on. #523's degrade
  # contract is unchanged: sustained saturation still surfaces as
  # `{:error, :db_unavailable}` → a clean 503 (#518) at PUT /me/settings.
  @spec write_transaction((-> Settings.t())) ::
          {:ok, Settings.t()} | {:error, abort_reason() | :db_unavailable}
  defp write_transaction(fun), do: Repo.BusyRetry.run(fn -> Repo.immediate_transaction(fun) end)

  # The module's only `Repo.update`. In-transaction by construction, so a
  # changeset error ROLLS BACK rather than returning into a half-applied
  # transaction; `write_transaction/1` surfaces it as `{:error, changeset}`.
  @spec write_data!(Settings.t(), map()) :: Settings.t()
  defp write_data!(settings, data) do
    case Repo.update(Settings.changeset(settings, %{data: data})) do
      {:ok, saved} -> saved
      {:error, cs} -> Repo.rollback(cs)
    end
  end

  # Merge helper: a value is stored, a nil clears the key.
  @spec put_or_delete(map(), String.t(), term()) :: map()
  defp put_or_delete(data, key, nil), do: Map.delete(data, key)
  defp put_or_delete(data, key, value), do: Map.put(data, key, value)

  # Mirror of `Grappa.QueryWindows.conflict_target/1` — partial
  # indexes carry the predicate so the upsert must repeat it.
  defp conflict_target({:user, _}),
    do: {:unsafe_fragment, "(user_id) WHERE user_id IS NOT NULL"}

  defp conflict_target({:visitor, _}),
    do: {:unsafe_fragment, "(visitor_id) WHERE visitor_id IS NOT NULL"}

  @spec fetch_existing(Subject.t()) :: {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  defp fetch_existing(subject) do
    case fetch_existing_or_nil(subject) do
      %Settings{} = settings ->
        {:ok, settings}

      nil ->
        # Should not happen: on_conflict: :nothing means a row existed at
        # insert time; it couldn't have been deleted in the tiny window
        # between conflict detection and the re-select. This path is
        # effectively unreachable in production.
        attrs = Subject.put_subject_id(%{data: %{}}, subject)
        {:error, Settings.changeset(%Settings{}, attrs)}
    end
  end

  @spec fetch_existing_or_nil(Subject.t()) :: Settings.t() | nil
  defp fetch_existing_or_nil(subject) do
    Settings
    |> Subject.subject_where(subject)
    |> Repo.one()
  end

  # Pre-flight existence check for the subject's FK target.
  # ecto_sqlite3 returns FK constraint names as nil so Ecto can't map
  # DB FK violations to changeset errors (same issue as
  # Accounts.create_session/4; see S29 H4). We check with
  # `Repo.exists?` before insert so the {:error, changeset} return
  # contract is honoured.
  @spec validate_subject_exists(Subject.t()) :: :ok | {:error, Ecto.Changeset.t()}
  defp validate_subject_exists({:user, user_id}),
    do: do_validate_subject_exists(user_id, User, :user, {:user, user_id})

  defp validate_subject_exists({:visitor, visitor_id}),
    do: do_validate_subject_exists(visitor_id, Visitor, :visitor, {:visitor, visitor_id})

  defp do_validate_subject_exists(id, schema, error_field, subject) do
    query = from(row in schema, where: row.id == ^id)

    if Repo.exists?(query) do
      :ok
    else
      attrs = Subject.put_subject_id(%{data: %{}}, subject)

      cs =
        %Settings{}
        |> Settings.changeset(attrs)
        |> Ecto.Changeset.add_error(error_field, "does not exist")

      {:error, cs}
    end
  end

  @spec read_highlight_patterns(map()) :: [String.t()]
  defp read_highlight_patterns(data) do
    case data["highlight_patterns"] do
      list when is_list(list) -> list
      _ -> []
    end
  end

  # Both run inside `update_data/2`'s transaction: `data` is the committed blob.
  @spec insert_highlight_pattern(map(), String.t(), Subject.t()) :: map()
  defp insert_highlight_pattern(data, pattern, subject) do
    existing = read_highlight_patterns(data)

    cond do
      pattern in existing ->
        data

      length(existing) >= @max_highlight_patterns ->
        {:error, cs} =
          settings_field_error(
            :highlight_patterns,
            subject,
            "must hold at most #{@max_highlight_patterns} entries"
          )

        Repo.rollback(cs)

      true ->
        Map.put(data, "highlight_patterns", [pattern | existing])
    end
  end

  @spec delete_highlight_pattern(map(), String.t()) :: map()
  defp delete_highlight_pattern(data, pattern) do
    existing = read_highlight_patterns(data)
    if pattern not in existing, do: Repo.rollback(:not_found)
    Map.put(data, "highlight_patterns", List.delete(existing, pattern))
  end

  # What `pattern` is on its own, so it needs no stored state and no query. The
  # entry cap does, and lives in `insert_highlight_pattern/3`.
  @spec validate_pattern(String.t(), Subject.t()) :: :ok | {:error, Ecto.Changeset.t()}
  defp validate_pattern("", subject),
    do: settings_field_error(:highlight_patterns, subject, "a pattern must not be empty")

  defp validate_pattern(pattern, subject) when byte_size(pattern) > @max_highlight_pattern_bytes do
    settings_field_error(
      :highlight_patterns,
      subject,
      "a pattern must be at most #{@max_highlight_pattern_bytes} bytes"
    )
  end

  defp validate_pattern(_, _), do: :ok

  # ---------------------------------------------------------------------------
  # notification_prefs helpers
  # ---------------------------------------------------------------------------

  # 🔴 These two lists are NO LONGER the same list, since #378 — do not
  # "tidy up" the duplication.
  #
  # `@prefs_bool_keys` is every boolean in the map: it drives the read
  # (`merge_with_defaults/1`), the validate/write (`cast_bools/2`) and hence
  # `stringify_prefs`. `@prefs_trigger_keys` is the subset that
  # `ensure_at_least_one_trigger/2` counts, and its whole job is to reject a
  # prefs map that would silently mute all MESSAGE push.
  #
  # The `/notify` presence booleans are an orthogonal trigger class, so they
  # belong to the first list and NOT the second: were they counted, a user
  # unchecking every message trigger would pass validation on the strength of
  # `presence_online` alone — silently muting messages, which is precisely
  # what the guard exists to prevent. Accepted consequence: a
  # presence-only-push configuration is unrepresentable (≥1 message trigger
  # must stay on). The invariant that must hold is
  # `@prefs_trigger_keys ⊆ @prefs_bool_keys` — a trigger key outside the bool
  # list would blow up `Map.fetch!/2` in the validator.
  @prefs_bool_keys ~w(channel_messages_all channel_mentions private_messages_all presence_online presence_offline)a
  @prefs_list_keys ~w(channel_messages_only private_messages_only)a
  @prefs_trigger_keys ~w(channel_messages_all channel_mentions private_messages_all)a

  @spec read_notification_prefs(map()) :: notification_prefs()
  defp read_notification_prefs(data) do
    case data[@notification_prefs_key] do
      %{} = stored -> stored |> merge_with_defaults() |> drop_elapsed_mutes()
      _ -> default_notification_prefs()
    end
  end

  # Reads atom + string keys from `stored` (post-DB-roundtrip is string),
  # fills missing keys from defaults so the returned shape is always
  # the full notification_prefs() type.
  @spec merge_with_defaults(map()) :: notification_prefs()
  defp merge_with_defaults(stored) do
    defaults = default_notification_prefs()

    bools =
      Map.new(@prefs_bool_keys, fn key ->
        {key, read_bool(stored, key, Map.fetch!(defaults, key))}
      end)

    lists =
      Map.new(@prefs_list_keys, fn key ->
        {key, read_list(stored, key, Map.fetch!(defaults, key))}
      end)

    bools
    |> Map.merge(lists)
    |> Map.put(:muted_targets, read_muted_targets(stored))
    |> Map.put(:notification_sound, read_notification_sound(stored))
  end

  # #1480 — closed-set read, the twin of `read_display_time_format/1`: an
  # absent or unrecognised value reads as the default. That covers the row
  # written before this key existed AND the row written by a bundle newer
  # than this BEAM which picked a preset this BEAM cannot name — both behave
  # like a subject who never chose, which is silence, never a crash and
  # never a guess.
  @spec read_notification_sound(map()) :: String.t()
  defp read_notification_sound(stored) do
    case Map.get(stored, :notification_sound, Map.get(stored, "notification_sound")) do
      v when v in @notification_sounds -> v
      _ -> @default_notification_sound
    end
  end

  # #866 — defensive read of the mute map, the twin of `sanitize_aliases_read/1`.
  # A row written by a future (or miscoded) writer must not reach the predicate
  # half-shaped: an entry survives only with a non-empty binary key and a value
  # that yields a usable `until`, and it is rebuilt into EXACTLY
  # `%{"until" => v}` so no stray sibling key rides along. Keys are NOT re-folded
  # — they were folded at write, which is the channel pattern.
  @spec read_muted_targets(map()) :: muted_targets()
  defp read_muted_targets(stored) do
    case Map.get(stored, :muted_targets, Map.get(stored, "muted_targets")) do
      map when is_map(map) -> sanitize_muted_read(map)
      _ -> %{}
    end
  end

  defp sanitize_muted_read(map) do
    map
    |> Enum.flat_map(fn {key, value} ->
      case {is_binary(key) and key != "", read_until(value)} do
        {true, {:ok, until}} -> [{key, %{"until" => until}}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  # `nil`/absent is a PERMANENT mute, not a malformed one. Anything else that
  # is not a positive integer is malformed and drops the whole entry —
  # failing OPEN (the conversation notifies) rather than silencing forever on
  # a value nobody can interpret.
  defp read_until(value) when is_map(value) do
    case Map.get(value, "until", Map.get(value, :until)) do
      nil -> {:ok, nil}
      n when is_integer(n) and n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp read_until(_), do: :error

  # #866 Q3 — the ONE place a snooze expires. Read-side only: see
  # `get_notification_prefs/1`'s doc for why this is not a write and not a
  # sweeper.
  @spec drop_elapsed_mutes(notification_prefs()) :: notification_prefs()
  defp drop_elapsed_mutes(prefs) do
    now = System.os_time(:second)

    Map.update!(prefs, :muted_targets, fn muted ->
      # Every value is `%{"until" => nil | pos_integer}` by construction —
      # `sanitize_muted_read/1` dropped anything else — so this match is total.
      Map.filter(muted, fn {_, %{"until" => until}} -> is_nil(until) or until > now end)
    end)
  end

  defp read_bool(stored, key, default) do
    case Map.get(stored, key, Map.get(stored, Atom.to_string(key))) do
      v when is_boolean(v) -> v
      _ -> default
    end
  end

  defp read_list(stored, key, default) do
    case Map.get(stored, key, Map.get(stored, Atom.to_string(key))) do
      list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and byte_size(&1) > 0))
      _ -> default
    end
  end

  # Validates trigger-enabled invariant + normalizes whitelist members.
  # Whitelists are normalized regardless of corresponding `_all` flag —
  # storing the subject's list lets the UI restore it when `_all` is
  # toggled off later.
  #
  # The result is not yet a `notification_prefs()`: `muted_targets` and
  # `notification_sound` may still be `:unchanged`, which only the stored blob
  # can settle. `resolve_unchanged/2` does that inside the write transaction.
  @spec validate_and_normalize_prefs(map(), Subject.t()) ::
          {:ok, map()} | {:error, Ecto.Changeset.t()}
  defp validate_and_normalize_prefs(prefs, subject) do
    with {:ok, bools} <- cast_bools(prefs, subject),
         {:ok, lists} <- cast_lists(prefs, subject),
         {:ok, muted} <- cast_muted_targets(prefs, subject),
         {:ok, sound} <- cast_notification_sound(prefs, subject),
         :ok <- ensure_at_least_one_trigger(bools, subject) do
      {:ok, bools |> Map.merge(lists) |> Map.merge(%{muted_targets: muted, notification_sound: sound})}
    end
  end

  defp cast_bools(prefs, subject), do: cast_bools(@prefs_bool_keys, prefs, subject, %{})
  defp cast_bools([], _, _, acc), do: {:ok, acc}

  defp cast_bools([key | rest], prefs, subject, acc) do
    case fetch_bool(prefs, key) do
      {:ok, v} ->
        cast_bools(rest, prefs, subject, Map.put(acc, key, v))

      :error ->
        {:error, prefs_changeset_error("#{key} must be a boolean", subject)}
    end
  end

  defp cast_lists(prefs, subject), do: cast_lists(@prefs_list_keys, prefs, subject, %{})
  defp cast_lists([], _, _, acc), do: {:ok, acc}

  defp cast_lists([key | rest], prefs, subject, acc) do
    case fetch_list(prefs, key) do
      {:ok, v} ->
        cast_lists(rest, prefs, subject, Map.put(acc, key, normalize_list(v, key)))

      {:error, reason} ->
        {:error, prefs_changeset_error("#{key} #{reason}", subject)}
    end
  end

  defp fetch_bool(prefs, key) do
    case Map.get(prefs, key, Map.get(prefs, Atom.to_string(key))) do
      v when is_boolean(v) -> {:ok, v}
      _ -> :error
    end
  end

  defp fetch_list(prefs, key) do
    case Map.get(prefs, key, Map.get(prefs, Atom.to_string(key))) do
      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, "elements must be strings"}

      _ ->
        {:error, "must be a list of strings"}
    end
  end

  # trim + case-fold + drop empties + dedup. Preserves order on first
  # occurrence. Both list types fold through `list_fold/1` → the one
  # `canonical_target/1` (ASCII, #121/#525/#537): a nick list
  # (`private_messages_only`) and a channel list
  # (`channel_messages_only`) fold `A-Z` IDENTICALLY, brackets
  # `[ ] \ ~` left UNTOUCHED so foo[bar]/foo{bar} stay DISTINCT — see
  # `list_fold/1` below for why the sigil gate is gone. A bare String.downcase is wrong not
  # for the brackets but because it Unicode-over-folds non-ASCII (e.g.
  # #CAFÉ/#café), diverging from the ASCII fold the stored list + the
  # folded sender in Triggers.sender_in_whitelist?/2 use.
  defp normalize_list(list, key) do
    fold = list_fold(key)

    list
    |> Enum.map(&(&1 |> String.trim() |> fold.()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  # #537 — both lists fold via `canonical_target/1` (the fold at every
  # identifier boundary). `channel_messages_only` was sigil-gated
  # (`canonical_channel/1`), so a nick-shaped entry stayed raw and its
  # membership test (`Triggers.channel_in_whitelist?/2`) stopped applying
  # after a case-different re-open. `canonical_target` folds channels and
  # nicks identically (sigils sit outside A-Z), so this is byte-identical
  # for real channels and corrective for a nick-shaped key.
  defp list_fold(:private_messages_only), do: &Identifier.canonical_target/1
  defp list_fold(:channel_messages_only), do: &Identifier.canonical_target/1

  # #866 — the one key whose ABSENCE means "unchanged" rather than "empty".
  # See `put_notification_prefs/2`'s doc: a cic bundle older than this BEAM is
  # not asserting the subject has no mutes, and clearing them on its first
  # checkbox save would be silent data loss during any rollout window. An
  # explicit `null` reads the same as absent — a client that means "clear
  # them" sends `{}`, which is a map and takes the normalize path.
  defp cast_muted_targets(prefs, subject) do
    case Map.get(prefs, :muted_targets, Map.get(prefs, "muted_targets")) do
      nil -> {:ok, :unchanged}
      map when is_map(map) -> normalize_muted_targets(map, subject)
      _ -> {:error, prefs_changeset_error("muted_targets must be a map", subject)}
    end
  end

  # #1480 — closed-set write, and the axis this shares with the twin above is
  # ABSENCE, not the value: `nil`/absent is `:unchanged` (the rollout-window
  # argument in `cast_muted_targets/2`, verbatim — an old bundle omitting the
  # key is not asking for silence), while an unrecognised value is REJECTED.
  # That is the `fetch_display_time_format/1` half: the closed set is enforced
  # at the boundary, so a stored row can only ever hold a name this BEAM knows.
  @spec cast_notification_sound(map(), Subject.t()) ::
          {:ok, String.t() | :unchanged} | {:error, Ecto.Changeset.t()}
  defp cast_notification_sound(prefs, subject) do
    case Map.get(prefs, :notification_sound, Map.get(prefs, "notification_sound")) do
      nil ->
        {:ok, :unchanged}

      v when v in @notification_sounds ->
        {:ok, v}

      _ ->
        {:error,
         prefs_changeset_error(
           "notification_sound must be one of #{inspect(@notification_sounds)}",
           subject
         )}
    end
  end

  # Fills whichever of the two `:unchanged`-capable keys the client omitted,
  # from the `data` `update_data/2` hands its function: the value committed when
  # this save writes. A read taken before the transaction put back the mutes of
  # a moment earlier and dropped one saved in between (issue 2755).
  #
  # It goes through `read_notification_prefs/1` rather than off the raw key
  # because that reader is also where snoozes expire — an old client's save
  # prunes elapsed entries as a side effect instead of writing them back.
  @spec resolve_unchanged(map(), map()) :: notification_prefs()
  defp resolve_unchanged(normalized, data) do
    stored = read_notification_prefs(data)

    Map.new(normalized, fn
      {key, :unchanged} -> {key, Map.fetch!(stored, key)}
      entry -> entry
    end)
  end

  defp normalize_muted_targets(map, subject) when map_size(map) > @muted_targets_max_count do
    {:error,
     prefs_changeset_error(
       "muted_targets must have at most #{@muted_targets_max_count} entries",
       subject
     )}
  end

  defp normalize_muted_targets(map, subject), do: collect_muted(Map.to_list(map), %{}, subject)

  # Collect-or-bail traversal per CLAUDE.md: success extends the accumulator,
  # the first error returns immediately. Two raw keys that fold to the same
  # composite collapse onto one entry, last one wins — the same collision the
  # picker prevents client-side by deduping before it offers the option.
  #
  # `:drop` is a THIRD outcome, and only the KEY SHAPE produces it: the entry
  # is skipped and the traversal continues. See `cast_muted_key/2`.
  defp collect_muted([], acc, _), do: {:ok, acc}

  defp collect_muted([{key, value} | rest], acc, subject) do
    case cast_muted_key(key, subject) do
      {:ok, composite} ->
        with {:ok, target} <- cast_muted_value(value, subject) do
          collect_muted(rest, Map.put(acc, composite, target), subject)
        end

      :drop ->
        # The value is deliberately NOT validated on this arm — a dropped key
        # carries no entry, so there is nothing for a malformed `until` to
        # corrupt, and validating it would fail the whole PUT for a mute that
        # is being discarded anyway.
        collect_muted(rest, acc, subject)

      {:error, _} = err ->
        err
    end
  end

  # #1038 — the key is the composite `ChannelKey` (`"<slug> <folded target>"`),
  # built by the cross-stack SSOT `Identifier.channel_key/2`. Decomposing and
  # REBUILDING through that function (rather than folding the string in place)
  # is what guarantees the stored key is byte-identical to the one
  # `Triggers.muted?/4` composes from an incoming row and the one cic's
  # `channelKey` emits.
  #
  # A key with no separator is the BARE pre-#1038 shape — a mute written by a
  # cic bundle older than this BEAM. It is DROPPED, and the rest of the PUT
  # proceeds. The three postures were weighed:
  #
  #   * failing the request would break the tolerant contract this module
  #     already keeps for an ABSENT `muted_targets` (see
  #     `cast_muted_targets/2`) and would stop an old bundle from saving ANY
  #     notification setting — the noise landing on the wrong person;
  #   * storing it verbatim would recreate the exact defect #1038 removes: a
  #     settings row that reads as muted and silences nothing, because no
  #     lookup ever builds that string;
  #   * expanding it to a network here would be the LAZY migration vjt
  #     explicitly ruled against (the rewrite runs ONCE, in the migration).
  #
  # Dropping is also the posture that already existed for this exact shape:
  # `PresenceFilter.Resolver.parse_pins/1` has ignored separator-less pins
  # since presence pins shipped ("not a ChannelKey ... dropped rather than
  # guessed at"). Same key, same rule, one implementation
  # (`Identifier.decode_channel_key/1`).
  #
  # An over-long key still ERRORS: that guard bounds a user-writable blob, and
  # silently discarding an abusive key would make the bound unobservable.
  @spec cast_muted_key(term(), Subject.t()) ::
          {:ok, String.t()} | :drop | {:error, Ecto.Changeset.t()}
  defp cast_muted_key(key, subject) when is_binary(key) do
    with {:ok, {slug, target}} <- Identifier.decode_channel_key(String.trim(key)),
         composite = Identifier.channel_key(slug, target),
         false <- byte_size(composite) > @channel_key_max_bytes do
      {:ok, composite}
    else
      :error ->
        :drop

      true ->
        {:error,
         prefs_changeset_error(
           "muted_targets keys must be at most #{@channel_key_max_bytes} bytes",
           subject
         )}
    end
  end

  defp cast_muted_key(_, subject),
    do: {:error, prefs_changeset_error("muted_targets keys must be strings", subject)}

  # Rebuilt into EXACTLY `%{"until" => v}` — a sibling key the writer invented
  # is dropped here rather than persisted into a shape the readers don't model.
  defp cast_muted_value(value, subject) when is_map(value) do
    case Map.get(value, "until", Map.get(value, :until)) do
      nil ->
        {:ok, %{"until" => nil}}

      n when is_integer(n) and n > 0 ->
        {:ok, %{"until" => n}}

      _ ->
        {:error,
         prefs_changeset_error(
           "muted_targets until must be null or a positive unix timestamp in seconds",
           subject
         )}
    end
  end

  defp cast_muted_value(_, subject),
    do: {:error, prefs_changeset_error("muted_targets values must be maps", subject)}

  defp ensure_at_least_one_trigger(prefs, subject) do
    if Enum.any?(@prefs_trigger_keys, &Map.fetch!(prefs, &1)) do
      :ok
    else
      {:error, prefs_changeset_error("at least one trigger must be enabled", subject)}
    end
  end

  defp prefs_changeset_error(message, subject) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    %Settings{}
    |> Settings.changeset(attrs)
    |> Ecto.Changeset.add_error(:notification_prefs, message)
  end

  # Convert atom-keyed prefs to string-keyed before persisting so the
  # in-memory shape matches the post-DB-roundtrip shape — readers always
  # see string keys, no atom-vs-string drift.
  @spec stringify_prefs(notification_prefs()) :: %{String.t() => term()}
  defp stringify_prefs(prefs) do
    Map.new(prefs, fn {k, v} -> {Atom.to_string(k), v} end)
  end

  # ---------------------------------------------------------------------------
  # aliases helpers (#385)
  # ---------------------------------------------------------------------------

  # Defensive read: keep only string => string entries. A JSON round-trip
  # gives string keys; a stray non-string value (miscoded writer) is dropped
  # rather than surfaced to callers.
  @spec sanitize_aliases_read(map()) :: %{String.t() => String.t()}
  defp sanitize_aliases_read(stored) do
    stored
    |> Enum.filter(fn {k, v} -> is_binary(k) and is_binary(v) end)
    |> Map.new()
  end

  @spec validate_and_normalize_aliases(map(), Subject.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, Ecto.Changeset.t()}
  defp validate_and_normalize_aliases(aliases, subject) do
    entries = Map.to_list(aliases)

    if length(entries) > @aliases_max_count do
      {:error, aliases_changeset_error("too many aliases (max #{@aliases_max_count})", subject)}
    else
      normalize_alias_entries(entries, subject)
    end
  end

  @spec normalize_alias_entries([{term(), term()}], Subject.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, Ecto.Changeset.t()}
  defp normalize_alias_entries(entries, subject),
    do: normalize_alias_entries(entries, %{}, subject)

  defp normalize_alias_entries([], acc, _), do: {:ok, acc}

  defp normalize_alias_entries([{name, expansion} | rest], acc, subject) do
    case normalize_alias_entry(name, expansion) do
      {:ok, {n, e}} -> normalize_alias_entries(rest, Map.put(acc, n, e), subject)
      {:error, reason} -> {:error, aliases_changeset_error(reason, subject)}
    end
  end

  @spec normalize_alias_entry(term(), term()) ::
          {:ok, {String.t(), String.t()}} | {:error, String.t()}
  defp normalize_alias_entry(name, expansion) when is_binary(name) and is_binary(expansion) do
    e = String.trim(expansion)

    case normalize_verb(name) do
      {:error, reason} ->
        {:error, verb_error("alias name", reason)}

      {:ok, _} when e == "" ->
        {:error, "alias expansion must not be empty"}

      {:ok, _} when byte_size(e) > @alias_expansion_max_bytes ->
        {:error, "alias expansion too long (max #{@alias_expansion_max_bytes} bytes)"}

      {:ok, n} ->
        {:ok, {n, e}}
    end
  end

  defp normalize_alias_entry(_, _), do: {:error, "alias name and expansion must be strings"}

  # The one rule for "what a command verb looks like", shared by alias names
  # (#385) and the counted verbs (issue 2584), so a verb cic can alias is a
  # verb it can count. `String.downcase/1` and not `canonical_target/1`: a
  # verb is no IRC identifier, and this is the fold aliases already had.
  @spec normalize_verb(String.t()) :: {:ok, String.t()} | {:error, :empty | :whitespace | :too_long}
  defp normalize_verb(raw) do
    verb = raw |> String.trim() |> String.downcase()

    cond do
      verb == "" -> {:error, :empty}
      String.match?(verb, ~r/\s/u) -> {:error, :whitespace}
      byte_size(verb) > @verb_max_bytes -> {:error, :too_long}
      true -> {:ok, verb}
    end
  end

  @spec verb_error(String.t(), :empty | :whitespace | :too_long) :: String.t()
  defp verb_error(noun, :empty), do: "#{noun} must not be empty"
  defp verb_error(noun, :whitespace), do: "#{noun} must not contain whitespace"
  defp verb_error(noun, :too_long), do: "#{noun} too long (max #{@verb_max_bytes} bytes)"

  @spec normalize_command_verb(String.t(), Subject.t()) ::
          {:ok, String.t()} | {:error, Ecto.Changeset.t()}
  defp normalize_command_verb(raw, subject) do
    case normalize_verb(raw) do
      {:ok, _} = ok -> ok
      {:error, reason} -> settings_field_error(:command_counts, subject, verb_error("command verb", reason))
    end
  end

  # Pure, as `update_data/2` demands of its function. A verb the map cannot
  # take leaves `data` as it was (a changeset without changes, which Ecto
  # does not send as an UPDATE); `increment_command_count/2` reads the refusal
  # off the verb's absence. Rewriting the map from `read_command_counts/1` also drops
  # any malformed entry a stray writer left.
  @spec bump_command_count(map(), String.t()) :: map()
  defp bump_command_count(data, verb) do
    counts = read_command_counts(data)

    if Map.has_key?(counts, verb) or map_size(counts) < @command_counts_max_count,
      do: Map.put(data, @command_counts_key, Map.update(counts, verb, 1, &(&1 + 1))),
      else: data
  end

  @spec read_command_counts(map()) :: command_counts()
  defp read_command_counts(data) do
    case data[@command_counts_key] do
      %{} = stored -> for {verb, n} <- stored, is_binary(verb) and is_integer(n) and n > 0, into: %{}, do: {verb, n}
      _ -> %{}
    end
  end

  defp aliases_changeset_error(message, subject) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    %Settings{}
    |> Settings.changeset(attrs)
    |> Ecto.Changeset.add_error(:aliases, message)
  end

  # ---------------------------------------------------------------------------
  # display_prefs helpers (#449)
  # ---------------------------------------------------------------------------

  # Read an atom-or-string key. Post-DB round-trip is string-keyed; a fresh
  # atom-keyed in-memory map is possible from a test writer or an atom-keyed
  # caller — mirror of the notification helpers' dual read.
  defp display_fetch(prefs, key) when is_atom(key) do
    Map.get(prefs, key, Map.get(prefs, Atom.to_string(key)))
  end

  # Fill each key from defaults; drop malformed presence entries so a caller
  # never sees a third tri-state value (unset stays absent).
  @spec merge_display_with_defaults(map()) :: display_prefs()
  defp merge_display_with_defaults(stored) do
    %{
      time_format: read_display_time_format(stored),
      colored_nicklist: read_display_bool(stored, :colored_nicklist, false),
      presence_filter: read_presence_filter(stored),
      show_bottom_bar: read_display_bool(stored, :show_bottom_bar, true),
      strip_formatting: read_display_bool(stored, :strip_formatting, false),
      show_event_badge: read_display_bool(stored, :show_event_badge, false),
      # issue 2167 — default TRUE. `read_display_bool/3` guards on
      # `is_boolean/1`, so a stored `false` is a VALUE and survives; only a
      # missing or malformed entry falls back. That distinction is load-bearing
      # for this key alone: with a `true` default, a merge that treated `false`
      # as absent would restore the bold on every read and the preference would
      # be visibly set in the drawer yet gone after a reload.
      bold_mentions: read_display_bool(stored, :bold_mentions, true),
      # issue 2270 — the defensive read for the closed-set string. A value
      # outside the set (an older hand-edited blob, a row from a future key
      # rolled back) must never surface to a caller: cic switches on it.
      date_format: read_display_date_format(stored),
      language: read_display_language(stored)
    }
  end

  defp read_display_time_format(stored) do
    case display_fetch(stored, :time_format) do
      v when v in @display_time_formats -> v
      _ -> "hms"
    end
  end

  defp read_display_date_format(stored) do
    case display_fetch(stored, :date_format) do
      v when v in @display_date_formats -> v
      _ -> @default_display_date_format
    end
  end

  defp read_display_language(stored) do
    language = display_fetch(stored, :language)
    if valid_display_language?(language), do: language, else: @default_display_language
  end

  # A primary subtag of two or three letters, then subtags of up to eight:
  # `it`, `pt-BR`, `zh-Hant-TW`. The shape alone, never a list of languages.
  defp valid_display_language?(@default_display_language), do: true

  defp valid_display_language?(code) when is_binary(code) and byte_size(code) <= @display_language_max_bytes do
    String.match?(code, ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{1,8})*\z/)
  end

  defp valid_display_language?(_), do: false

  # Runs inside the write transaction, on the blob it is about to replace.
  defp keep_stored_language(%{"language" => _} = normalized, _), do: normalized

  defp keep_stored_language(normalized, data) do
    stored =
      case data[@display_prefs_key] do
        %{} = prefs -> prefs
        _ -> %{}
      end

    Map.put(normalized, "language", read_display_language(stored))
  end

  defp read_display_bool(stored, key, default) do
    case display_fetch(stored, key) do
      v when is_boolean(v) -> v
      _ -> default
    end
  end

  defp read_presence_filter(stored) do
    case display_fetch(stored, :presence_filter) do
      %{} = pf ->
        pf
        |> Enum.filter(fn {k, v} -> is_binary(k) and v in @display_presence_values end)
        |> Map.new()

      _ ->
        %{}
    end
  end

  @spec validate_and_normalize_display_prefs(map(), Subject.t()) ::
          {:ok, %{String.t() => term()}} | {:error, Ecto.Changeset.t()}
  defp validate_and_normalize_display_prefs(prefs, subject) do
    with {:ok, tf} <- fetch_display_time_format(prefs),
         {:ok, cn} <- fetch_display_bool(prefs, :colored_nicklist),
         {:ok, pf} <- fetch_presence_filter(prefs),
         {:ok, sbb} <- fetch_optional_display_bool(prefs, :show_bottom_bar, true),
         {:ok, sf} <- fetch_optional_display_bool(prefs, :strip_formatting, false),
         {:ok, seb} <- fetch_optional_display_bool(prefs, :show_event_badge, false),
         {:ok, bm} <- fetch_optional_display_bool(prefs, :bold_mentions, true),
         {:ok, df} <- fetch_optional_display_date_format(prefs),
         {:ok, language} <- fetch_display_language(prefs) do
      {:ok,
       Map.merge(language, %{
         "time_format" => tf,
         "colored_nicklist" => cn,
         "presence_filter" => pf,
         "show_bottom_bar" => sbb,
         "strip_formatting" => sf,
         "show_event_badge" => seb,
         "bold_mentions" => bm,
         "date_format" => df
       })}
    else
      {:error, message} -> {:error, display_prefs_changeset_error(message, subject)}
    end
  end

  defp fetch_display_time_format(prefs) do
    case display_fetch(prefs, :time_format) do
      v when v in @display_time_formats -> {:ok, v}
      _ -> {:error, "time_format must be one of #{inspect(@display_time_formats)}"}
    end
  end

  defp fetch_display_bool(prefs, key) when is_atom(key) do
    case display_fetch(prefs, key) do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, "#{key} must be a boolean"}
    end
  end

  # #1766 — the same boolean check, except that an ABSENT key takes `default`
  # instead of 422ing. Every key added before this one is mandatory, and that
  # was free while the shape never grew: the ONLY writer is cic's
  # `buildWireMap()`, which always sends every key it knows. The moment the
  # shape grows a key, "every key it knows" stops meaning "every key" for any
  # bundle already loaded in a tab — and the server and the bundle deploy
  # separately (`deploy-m42.sh` vs `--cic`). A mandatory fourth key would then
  # 422 that tab's every display write, so the time-format and nicklist toggles
  # would quietly stop persisting until it reloaded. The wire contract already
  # rules this direction: an unknown-or-missing field is never fatal.
  #
  # ACCEPTED CONSEQUENCE, not an oversight: the PUT is a full-map replace, so
  # such a tab's write also resets this key to `default`. It is a clobber, and
  # the alternative — reading the stored value for the missing key — turns the
  # documented full-replace path into a per-key read-modify-write that the
  # NEXT added key would have to remember too. The window is one bundle
  # reload wide and it self-heals; the drift would not.
  #
  # #2029 IS that next key, and its arrival is what turns the paragraph above
  # from a prediction into a rule: every key added after the shape shipped
  # enters through here, and a new one that reaches for `fetch_display_bool/2`
  # instead would 422 every PUT from every bundle that predates it.
  defp fetch_optional_display_bool(prefs, key, default) when is_atom(key) do
    if display_has_key?(prefs, key) do
      fetch_display_bool(prefs, key)
    else
      {:ok, default}
    end
  end

  # issue 2270 — the absent-tolerant CLOSED-SET reader. It is
  # `fetch_optional_display_bool/3`'s sibling rather than a generalisation of
  # it: one takes a default and checks `is_boolean`, this one checks membership
  # in a fixed list, and a shared higher-order version would be a validator
  # parameter threaded through both call sites to save four lines.
  #
  # ABSENT-TOLERANT for #1766's reason, which applies to every key added after
  # the shape shipped: cic and the server deploy separately (`deploy-m42.sh`
  # vs `--cic`), so a bundle already loaded in a tab sends the seven keys it
  # knows. Reaching for the MANDATORY spelling here would 422 that tab's every
  # display write — its time-format and nicklist toggles would quietly stop
  # persisting until it reloaded.
  #
  # PRESENT-AND-WRONG is a different answer, and the asymmetry is the point: a
  # value outside the set is REJECTED rather than coerced, because a coerced
  # write reads back as `auto` and the drawer would show a preference the user
  # never chose while claiming the save succeeded.
  defp fetch_optional_display_date_format(prefs) do
    if display_has_key?(prefs, :date_format) do
      case display_fetch(prefs, :date_format) do
        v when v in @display_date_formats ->
          {:ok, v}

        _ ->
          {:error, "date_format must be one of #{inspect(@display_date_formats)}"}
      end
    else
      {:ok, @default_display_date_format}
    end
  end

  # issue 362 — the one key without a default for its absence: the map comes
  # back without it, and `keep_stored_language/2` fills it from the row.
  defp fetch_display_language(prefs) do
    language = display_fetch(prefs, :language)

    cond do
      not display_has_key?(prefs, :language) -> {:ok, %{}}
      valid_display_language?(language) -> {:ok, %{"language" => language}}
      true -> {:error, "language must be \"auto\" or a language code of at most #{@display_language_max_bytes} bytes"}
    end
  end

  # Absence has to be told apart from a present `nil`, which `display_fetch/2`
  # flattens into one. Dual atom/string read, mirroring it.
  defp display_has_key?(prefs, key) when is_atom(key) do
    Map.has_key?(prefs, key) or Map.has_key?(prefs, Atom.to_string(key))
  end

  defp fetch_presence_filter(prefs) do
    case display_fetch(prefs, :presence_filter) do
      %{} = pf -> normalize_presence_filter(pf)
      _ -> {:error, "presence_filter must be a map"}
    end
  end

  defp normalize_presence_filter(pf) do
    entries = Map.to_list(pf)

    if length(entries) > @presence_filter_max_count do
      {:error, "too many presence pins (max #{@presence_filter_max_count})"}
    else
      validate_presence_entries(entries, %{})
    end
  end

  # Collect-or-bail recursion (CLAUDE.md prefers this over reduce_while).
  defp validate_presence_entries([], acc), do: {:ok, acc}

  defp validate_presence_entries([{key, value} | rest], acc) do
    cond do
      not (is_binary(key) and byte_size(key) > 0) ->
        {:error, "presence_filter keys must be non-empty strings"}

      byte_size(key) > @channel_key_max_bytes ->
        {:error, "presence_filter key too long (max #{@channel_key_max_bytes} bytes)"}

      value not in @display_presence_values ->
        {:error, ~s(presence_filter values must be "show" or "hide")}

      true ->
        validate_presence_entries(rest, Map.put(acc, key, value))
    end
  end

  defp display_prefs_changeset_error(message, subject) do
    attrs = Subject.put_subject_id(%{data: %{}}, subject)

    %Settings{}
    |> Settings.changeset(attrs)
    |> Ecto.Changeset.add_error(:display_prefs, message)
  end
end
