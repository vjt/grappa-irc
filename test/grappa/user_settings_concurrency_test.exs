defmodule Grappa.UserSettingsConcurrencyTest do
  @moduledoc """
  #1375 — two writers, two DIFFERENT `data` keys, neither write lost.

  `user_settings.data` is one JSON column, so every setter writes it WHOLE.
  A setter that reads the blob, merges its key and writes it back drops any
  key another writer committed in between — silently, with `{:ok, _}` on both
  sides. The pair driven here is the pair the issue names as reachable in
  production: `put_last_client_prefix64/2` fires from
  `Grappa.Vhosts.record_client_source/2` on every client connect — since
  #1618 from a detached `Grappa.TaskSupervisor` task rather than the socket
  process itself — while a settings-drawer PUT runs in another. The detach
  moves which process races, not whether one does, so the pair below is the
  same pair.

  ## How the interleave is forced

  Ecto's per-query telemetry (`[:grappa, :repo, :query]`, the event
  `Grappa.DbLatency` already folds) runs its handlers SYNCHRONOUSLY in the
  process that issued the query. Attaching a handler that blocks on the
  writer's `user_settings` SELECT therefore suspends it exactly between its
  read and its write — no production code has a test seam in it, and there is
  no sleep-and-hope: the second writer is signalled from inside that window.

  ## What the harness substitutes, and what it therefore cannot buy

  In production the two writers hold two of the pool's ten connections and
  the serialisation comes from SQLite's file-level write lock: the second
  `BEGIN IMMEDIATE` waits out `busy_timeout` and its read then sees the first
  writer's commit. The Sandbox has ONE connection (`config/test.exs`,
  `pool_size: 1`), so here the second writer blocks on the checkout the open
  transaction holds. Same serialisation, different lock — which is why these
  tests prove that the read and the write are ONE transaction, and do NOT
  prove the `:immediate` spelling of it. That distinction is invisible at
  runtime under the Sandbox (nested, every mode is a `SAVEPOINT`) and both
  tests stay green with `Repo.transaction/1` — measured, not assumed.
  """
  use Grappa.DataCase, async: false

  import Grappa.AuthFixtures

  alias Grappa.UserSettings
  alias Grappa.UserSettings.Settings

  @handler_id {__MODULE__, :pause_between_read_and_write}

  # How long the paused writer waits for the other one. Reached only when the
  # other writer is BLOCKED (the fixed shape), so it is a per-test cost, not a
  # timing guess: generous on purpose, because a window too short to let an
  # UNGUARDED writer commit would turn the defect green.
  @peer_grace_ms 1_000

  # Spawns the second writer, then arms the pause. `peer_write` runs only once
  # the paused writer has read, and the pause ends as soon as it reports back.
  defp interleave(subject, peer_write) do
    parent = self()

    peer =
      spawn(fn ->
        receive do
          :go -> send(parent, {:peer_done, peer_write.(subject)})
        end
      end)

    Ecto.Adapters.SQL.Sandbox.allow(Grappa.Repo, parent, peer)

    :telemetry.attach(
      @handler_id,
      [:grappa, :repo, :query],
      # `:telemetry` handler args: event, measurements, metadata, config.
      fn _, _, meta, _ ->
        if self() == parent and meta[:source] == "user_settings" and
             String.starts_with?(meta[:query] || "", "SELECT") and
             Process.get(@handler_id) == nil do
          Process.put(@handler_id, :fired)
          send(peer, :go)

          receive do
            {:peer_done, _} = landed -> send(parent, landed)
          after
            @peer_grace_ms -> :ok
          end
        end
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(@handler_id) end)
  end

  defp write_prefix(subject), do: UserSettings.put_last_client_prefix64(subject, "AABB")

  test "a setter does not drop a key another writer commits between its read and its write" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, _} = UserSettings.get_or_init(subject)

    interleave(subject, &write_prefix/1)

    assert {:ok, %Settings{}} = UserSettings.set_highlight_patterns(subject, ["ciao"])
    assert_receive {:peer_done, {:ok, %Settings{}}}, 2_000

    assert UserSettings.get_highlight_patterns(subject) == ["ciao"]
    assert UserSettings.get_last_client_prefix64(subject) == "AABB"
  end

  # Issue 2584 — the SAME key from two writers, the shape a counter takes when
  # two devices of one account send a command at once. A count read outside
  # the write's transaction would land 1 here, both writers answering `{:ok, _}`.
  test "two increments of one command verb, interleaved, count two" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, _} = UserSettings.get_or_init(subject)

    interleave(subject, &UserSettings.increment_command_count(&1, "whois"))

    assert {:ok, _} = UserSettings.increment_command_count(subject, "whois")
    assert_receive {:peer_done, {:ok, _}}, 2_000

    assert UserSettings.get_command_counts(subject) == %{"whois" => 2}
  end

  # Issue 2755 — watchlist add/del read the pattern list OUTSIDE the write
  # transaction, so two concurrent adds could each merge against the same old
  # list and the second write dropped the first's pattern. With the read
  # inside `update_data/2`, the paused writer's SELECT holds the transaction
  # and the peer's add waits for its commit instead of landing in the gap.
  test "two interleaved watchlist adds both land" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, _} = UserSettings.get_or_init(subject)

    interleave(subject, &UserSettings.add_highlight_pattern(&1, "second"))

    assert {:ok, ["first"]} = UserSettings.add_highlight_pattern(subject, "first")
    assert_receive {:peer_done, {:ok, ["second", "first"]}}, 2_000

    assert UserSettings.get_highlight_patterns(subject) == ["second", "first"]
  end

  test "an interleaved watchlist del does not drop the add that lands in its gap" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, _} = UserSettings.set_highlight_patterns(subject, ["old"])

    interleave(subject, &UserSettings.add_highlight_pattern(&1, "new"))

    assert {:ok, []} = UserSettings.remove_highlight_pattern(subject, "old")
    assert_receive {:peer_done, {:ok, ["new"]}}, 2_000

    assert UserSettings.get_highlight_patterns(subject) == ["new"]
  end

  test "two interleaved ignore adds both land" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, _} = UserSettings.get_or_init(subject)

    interleave(subject, &UserSettings.add_ignore(&1, "azzurra", "second", nil, :ascii))

    assert {:ok, :added, _, _} = UserSettings.add_ignore(subject, "azzurra", "first", nil, :ascii)
    assert_receive {:peer_done, {:ok, :added, _, _}}, 2_000

    assert ["second!*@*", "first!*@*"] = Enum.map(UserSettings.get_ignores(subject, "azzurra"), & &1.mask)
  end

  test "an interleaved ignore removal does not drop the add that lands in its gap" do
    user = user_fixture()
    subject = {:user, user.id}
    {:ok, :added, _, _} = UserSettings.add_ignore(subject, "azzurra", "old", nil, :ascii)

    interleave(subject, &UserSettings.add_ignore(&1, "azzurra", "new", nil, :ascii))

    assert {:ok, :removed, _, []} = UserSettings.remove_ignore(subject, "azzurra", "old", nil, :ascii)
    assert_receive {:peer_done, {:ok, :added, _, _}}, 2_000

    assert ["new!*@*"] = Enum.map(UserSettings.get_ignores(subject, "azzurra"), & &1.mask)
  end

  # A cached cic bundle that predates `muted_targets` and `notification_sound`
  # omits both, and an omitted key means "leave it alone". What it leaves alone
  # has to be the value committed when this save writes, not one read before it.
  test "a prefs save that omits the mutes and the sound keeps the ones saved in its gap" do
    user = user_fixture()
    subject = {:user, user.id}
    prefs = UserSettings.default_notification_prefs()
    {:ok, _} = UserSettings.put_notification_prefs(subject, prefs)

    muted = %{"azzurra #grappa" => %{"until" => nil}}
    newer = %{prefs | muted_targets: muted, notification_sound: "chime"}
    interleave(subject, &UserSettings.put_notification_prefs(&1, newer))

    old_bundle = Map.drop(prefs, [:muted_targets, :notification_sound])
    assert {:ok, %Settings{}} = UserSettings.put_notification_prefs(subject, old_bundle)
    assert_receive {:peer_done, {:ok, %Settings{}}}, 2_000

    stored = UserSettings.get_notification_prefs(subject)
    assert stored.muted_targets == muted
    assert stored.notification_sound == "chime"
  end
end
