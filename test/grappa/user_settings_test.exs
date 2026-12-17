defmodule Grappa.UserSettingsTest do
  @moduledoc """
  Context tests for `Grappa.UserSettings` — per-user JSON settings store,
  first consumer: `highlight_patterns` (cross-network mention watchlist).

  Property tests cover the core invariants:

    1. Idempotent `get_or_init/1`: repeated calls return the same row id.
    2. Round-trip: any `[String.t()]` written via `set_highlight_patterns/2`
       reads back identical via `get_highlight_patterns/1`.
    3. Key isolation: `set_highlight_patterns/2` preserves other `data` keys
       already in the row (merge semantics, not replace).
    4. Defensive reader: `get_highlight_patterns/1` returns `[]` when the
       row is missing or the key is absent/malformed — never crashes.
    5. String-key invariant: even if atom-keyed data were written (e.g. via
       a test-only backdoor), the reader copes gracefully.
  """
  use Grappa.DataCase, async: true
  use ExUnitProperties

  import Grappa.AuthFixtures

  alias Grappa.IRC.Ignore
  alias Grappa.PubSub.Topic
  alias Grappa.{Repo, UserSettings}
  alias Grappa.UserSettings.Settings

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  # The PubSub topic root a settings write broadcasts on, built by the
  # same production function the web edge uses — never spelled out here.
  defp label(%Grappa.Accounts.User{name: name}), do: Grappa.Subject.label({:user, name})

  defp label(%Grappa.Visitors.Visitor{id: id}), do: Grappa.Subject.label({:visitor, id})

  # ---------------------------------------------------------------------------
  # get_or_init/1
  # ---------------------------------------------------------------------------

  describe "get_or_init/1" do
    test "creates a new settings row and returns {:ok, %Settings{}}" do
      user = user_fixture()

      assert {:ok, %Settings{} = settings} = UserSettings.get_or_init({:user, user.id})

      assert settings.user_id == user.id
      assert settings.data == %{}
      assert is_binary(settings.id) or is_integer(settings.id)
    end

    test "returns the existing row on a second call — idempotent" do
      user = user_fixture()

      assert {:ok, %Settings{id: id1}} = UserSettings.get_or_init({:user, user.id})
      assert {:ok, %Settings{id: id2}} = UserSettings.get_or_init({:user, user.id})
      assert id1 == id2
    end

    test "returns {:error, changeset} for a nonexistent user_id (FK violation)" do
      fake_id = Ecto.UUID.generate()
      assert {:error, %Ecto.Changeset{}} = UserSettings.get_or_init({:user, fake_id})
    end

    test "get_or_init for two different users creates two separate rows" do
      u1 = user_fixture()
      u2 = user_fixture()

      assert {:ok, %Settings{id: id1}} = UserSettings.get_or_init({:user, u1.id})
      assert {:ok, %Settings{id: id2}} = UserSettings.get_or_init({:user, u2.id})
      refute id1 == id2
    end
  end

  # ---------------------------------------------------------------------------
  # get_highlight_patterns/1
  # ---------------------------------------------------------------------------

  describe "get_highlight_patterns/1" do
    test "returns [] when no settings row exists for the user" do
      fake_id = Ecto.UUID.generate()
      assert UserSettings.get_highlight_patterns({:user, fake_id}) == []
    end

    test "returns [] when a settings row exists but has no highlight_patterns key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_highlight_patterns({:user, user.id}) == []
    end

    test "returns the list of patterns after set_highlight_patterns/2" do
      user = user_fixture()
      patterns = ["foo", "bar", "baz"]

      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)
      assert UserSettings.get_highlight_patterns({:user, user.id}) == patterns
    end

    test "returns [] when data has a non-list value under 'highlight_patterns'" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      # Test-only backdoor: write an unexpected shape directly.
      Repo.update!(Settings.changeset(settings, %{data: %{"highlight_patterns" => "not-a-list"}}))

      assert UserSettings.get_highlight_patterns({:user, user.id}) == []
    end

    test "string-key invariant: atom-keyed data doesn't crash the reader" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      # Test-only backdoor: write atom-keyed data (simulates miscoded writer).
      # JSON round-trip will turn atom keys into string keys so the reader
      # must use string keys — this test verifies the reader is robust.
      Repo.update!(Settings.changeset(settings, %{data: %{highlight_patterns: ["foo"]}}))

      # After JSON round-trip the key is "highlight_patterns" (string), so
      # the reader SHOULD find it — both string-key and atom-key writes
      # round-trip identically through Jason.
      result = UserSettings.get_highlight_patterns({:user, user.id})
      assert is_list(result)
    end
  end

  # ---------------------------------------------------------------------------
  # set_highlight_patterns/2
  # ---------------------------------------------------------------------------

  describe "set_highlight_patterns/2" do
    test "creates a settings row if none exists and stores the patterns" do
      user = user_fixture()

      assert {:ok, %Settings{} = settings} =
               UserSettings.set_highlight_patterns({:user, user.id}, ["one", "two"])

      assert settings.data["highlight_patterns"] == ["one", "two"]
    end

    test "updates the patterns on an existing row" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["alpha"])
      {:ok, settings} = UserSettings.set_highlight_patterns({:user, user.id}, ["beta", "gamma"])

      assert settings.data["highlight_patterns"] == ["beta", "gamma"]
    end

    test "preserves other keys in data when setting highlight_patterns" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      # Write a synthetic non-watchlist key via test-only backdoor.
      Repo.update!(Settings.changeset(settings, %{data: %{"other_key" => "keep-me"}}))

      {:ok, updated} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo"])

      assert updated.data["highlight_patterns"] == ["foo"]
      assert updated.data["other_key"] == "keep-me"
    end

    test "accepts an empty list — valid 'explicitly empty' state" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["something"])
      assert {:ok, settings} = UserSettings.set_highlight_patterns({:user, user.id}, [])
      assert settings.data["highlight_patterns"] == []
    end

    test "accepts a list exactly at the entry cap (#1353)" do
      # The boundary belongs to the accepted side: a cap that refuses at
      # its own number is a different cap from the one documented, and
      # only an at-cap arm can tell the two apart.
      user = user_fixture()
      patterns = for i <- 1..UserSettings.max_highlight_patterns(), do: "pattern#{i}"

      assert {:ok, settings} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)
      assert length(settings.data["highlight_patterns"]) == UserSettings.max_highlight_patterns()
    end

    test "refuses a list past the entry cap (#1353)" do
      # The ceiling is stated here, at the write boundary, which is what
      # lets every reader on the other side of it take the list as given.
      user = user_fixture()
      patterns = for i <- 0..UserSettings.max_highlight_patterns(), do: "pattern#{i}"

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, patterns)
    end

    test "accepts a pattern exactly at the byte cap (#1353)" do
      user = user_fixture()
      pattern = String.duplicate("a", UserSettings.max_highlight_pattern_bytes())

      assert {:ok, settings} = UserSettings.set_highlight_patterns({:user, user.id}, [pattern])
      assert settings.data["highlight_patterns"] == [pattern]
    end

    test "refuses a pattern past the byte cap (#1353)" do
      user = user_fixture()
      pattern = String.duplicate("a", UserSettings.max_highlight_pattern_bytes() + 1)

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, [pattern])
    end

    test "the byte cap counts BYTES, not graphemes (#1353)" do
      # A watchlist term is matched against message bodies, which are
      # bytes on the wire; a multi-byte term must therefore be measured
      # the same way the body it scans is. `String.length/1` here would
      # admit four times the material `byte_size/1` admits.
      user = user_fixture()
      over = String.duplicate("é", UserSettings.max_highlight_pattern_bytes())

      assert byte_size(over) > UserSettings.max_highlight_pattern_bytes()
      assert String.length(over) == UserSettings.max_highlight_pattern_bytes()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, [over])
    end

    test "rejects a list containing an empty string" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_highlight_patterns({:user, user.id}, [""])
    end

    test "rejects a list containing an integer element" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, [42])
    end

    test "rejects a list containing an atom element" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, [:foo])
    end

    test "rejects mixed valid + invalid list" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_highlight_patterns({:user, user.id}, ["valid", ""])
    end
  end

  # ---------------------------------------------------------------------------
  # add_highlight_pattern/2 and remove_highlight_pattern/2 (#2755)
  # ---------------------------------------------------------------------------

  describe "add_highlight_pattern/2" do
    test "adds a new pattern to the front and returns the resulting list" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["old"])

      assert {:ok, ["new", "old"]} = UserSettings.add_highlight_pattern({:user, user.id}, "new")
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["new", "old"]
    end

    test "is idempotent — an already-present pattern is a no-op success" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo"])

      assert {:ok, ["foo"]} = UserSettings.add_highlight_pattern({:user, user.id}, "foo")
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo"]
    end

    test "refuses a new pattern past the entry cap and writes nothing" do
      user = user_fixture()
      patterns = for i <- 1..UserSettings.max_highlight_patterns(), do: "pattern#{i}"
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.add_highlight_pattern({:user, user.id}, "overflow")

      assert UserSettings.get_highlight_patterns({:user, user.id}) == patterns
    end

    test "still accepts a duplicate when the list is at the cap" do
      user = user_fixture()
      patterns = for i <- 1..UserSettings.max_highlight_patterns(), do: "pattern#{i}"
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)

      assert {:ok, ^patterns} = UserSettings.add_highlight_pattern({:user, user.id}, "pattern1")
    end

    test "rejects an empty pattern before touching the DB" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} = UserSettings.add_highlight_pattern({:user, user.id}, "")
      assert UserSettings.get_highlight_patterns({:user, user.id}) == []
    end
  end

  describe "remove_highlight_pattern/2" do
    test "removes a pattern and returns the remaining list" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["a", "b"])

      assert {:ok, ["b"]} = UserSettings.remove_highlight_pattern({:user, user.id}, "a")
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["b"]
    end

    test "answers :not_found for an absent pattern and leaves the list unchanged" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["a"])

      assert {:error, :not_found} = UserSettings.remove_highlight_pattern({:user, user.id}, "missing")
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["a"]
    end

    test "answers :not_found without creating a settings row" do
      user = user_fixture()

      assert {:error, :not_found} = UserSettings.remove_highlight_pattern({:user, user.id}, "missing")
      assert Repo.all(Settings) == []
    end
  end

  # ---------------------------------------------------------------------------
  # StreamData property tests
  # ---------------------------------------------------------------------------

  describe "property: idempotent get_or_init (same row id on repeated calls)" do
    property "get_or_init N times returns the same id each time" do
      check all(n <- StreamData.integer(2..5)) do
        user = user_fixture()

        ids =
          Enum.map(1..n, fn _ ->
            {:ok, settings} = UserSettings.get_or_init({:user, user.id})
            settings.id
          end)

        assert length(Enum.uniq(ids)) == 1,
               "Expected all #{n} get_or_init calls to return the same id; got #{inspect(ids)}"
      end
    end
  end

  describe "property: set/get round-trip for highlight_patterns" do
    property "patterns written via set_highlight_patterns read back identical" do
      check all(
              patterns <-
                StreamData.list_of(
                  StreamData.string(:alphanumeric, min_length: 1, max_length: 30),
                  max_length: 10
                )
            ) do
        user = user_fixture()

        assert {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)
        assert UserSettings.get_highlight_patterns({:user, user.id}) == patterns
      end
    end
  end

  describe "property: set_highlight_patterns preserves other data keys" do
    property "synthetic data keys survive a set_highlight_patterns call" do
      check all(
              other_val <- StreamData.string(:alphanumeric, min_length: 1, max_length: 20),
              patterns <-
                StreamData.list_of(
                  StreamData.string(:alphanumeric, min_length: 1, max_length: 20),
                  max_length: 5
                )
            ) do
        user = user_fixture()
        {:ok, settings} = UserSettings.get_or_init({:user, user.id})

        # Test-only backdoor: plant a foreign key in data.
        Repo.update!(Settings.changeset(settings, %{data: %{"synthetic_key" => other_val}}))

        {:ok, updated} = UserSettings.set_highlight_patterns({:user, user.id}, patterns)

        assert updated.data["synthetic_key"] == other_val,
               "synthetic_key was dropped after set_highlight_patterns"
      end
    end
  end

  describe "property: concurrent get_or_init does not crash" do
    property "two sequential get_or_init calls for the same user are idempotent" do
      # We simulate concurrency via sequential calls — the on_conflict: :nothing
      # upsert path is exercised by calling get_or_init twice from the same
      # test process. True parallel test-process concurrency would fight the
      # sandbox ownership; sequential simulation is enough to exercise the
      # re-select branch.
      check all(_ <- StreamData.constant(:ok)) do
        user = user_fixture()

        assert {:ok, %Settings{id: id1}} = UserSettings.get_or_init({:user, user.id})
        assert {:ok, %Settings{id: id2}} = UserSettings.get_or_init({:user, user.id})
        assert id1 == id2
      end
    end
  end

  # ---------------------------------------------------------------------------
  # notification_prefs accessors (push-notifications cluster B3)
  # ---------------------------------------------------------------------------

  describe "default_notification_prefs/0" do
    test "returns the documented default shape (mentions ON, DMs ON, channels OFF)" do
      defaults = UserSettings.default_notification_prefs()

      assert defaults == %{
               channel_messages_all: false,
               channel_messages_only: [],
               channel_mentions: true,
               private_messages_all: true,
               private_messages_only: [],
               presence_online: false,
               presence_offline: false,
               # #866 — nothing muted by default. This map is also mirrored
               # byte-for-byte by cic's DEFAULT_NOTIFICATION_PREFS, so an
               # un-hydrated client behaves like a subject who configured
               # nothing rather than one who muted everything.
               muted_targets: %{},
               # #1480 — SILENCE, and deliberately so for existing subjects
               # too (vjt: «suono deve essere opt-in»). Asserted as a literal
               # rather than through the module attribute: the value IS the
               # ruling, and a test that reads the constant it is guarding
               # would go green on a default someone flipped.
               notification_sound: "none"
             }
    end
  end

  describe "get_notification_prefs/1" do
    test "returns defaults when no settings row exists" do
      fake_id = Ecto.UUID.generate()

      assert UserSettings.get_notification_prefs({:user, fake_id}) ==
               UserSettings.default_notification_prefs()
    end

    test "returns defaults when row exists but no notification_prefs key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})

      assert UserSettings.get_notification_prefs({:user, user.id}) ==
               UserSettings.default_notification_prefs()
    end

    test "returns defaults when stored value is malformed (not a map)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"notification_prefs" => "not-a-map"}}))

      assert UserSettings.get_notification_prefs({:user, user.id}) ==
               UserSettings.default_notification_prefs()
    end

    test "merges partially-populated stored prefs with defaults" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      # Persist only a subset of keys (legacy / cross-version row).
      Repo.update!(
        Settings.changeset(settings, %{
          data: %{
            "notification_prefs" => %{
              "channel_messages_all" => true,
              "channel_messages_only" => ["#italia"]
            }
          }
        })
      )

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_all == true
      assert result.channel_messages_only == ["#italia"]
      # Missing keys filled from defaults.
      assert result.channel_mentions == true
      assert result.private_messages_all == true
      assert result.private_messages_only == []
    end

    test "a legacy row written before #378 inherits both presence prefs OFF" do
      # The rollout contract: `notification_prefs` is string-keyed JSON in the
      # existing `:map` column, so there is no migration — every row written
      # before the two keys existed flows through `merge_with_defaults/1` and
      # inherits `false`/`false`. Presence push is therefore opt-IN: nobody
      # who never opened Settings starts receiving lockscreen banners.
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(
        Settings.changeset(settings, %{
          data: %{
            "notification_prefs" => %{
              "channel_messages_all" => false,
              "channel_messages_only" => [],
              "channel_mentions" => true,
              "private_messages_all" => true,
              "private_messages_only" => []
            }
          }
        })
      )

      result = UserSettings.get_notification_prefs({:user, user.id})

      assert result.presence_online == false
      assert result.presence_offline == false
    end

    test "drops empty strings from stored whitelist on read (defensive)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(
        Settings.changeset(settings, %{
          data: %{
            "notification_prefs" => %{
              "channel_mentions" => true,
              "channel_messages_only" => ["#valid", "", "#italia"]
            }
          }
        })
      )

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_only == ["#valid", "#italia"]
    end
  end

  describe "put_notification_prefs/2" do
    test "persists a complete prefs map and reads back identically" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: ["#sbiffo"],
        channel_mentions: true,
        private_messages_all: false,
        private_messages_only: ["alice"],
        presence_online: false,
        presence_offline: false,
        muted_targets: %{"azzurra #noisy" => %{"until" => nil}},
        notification_sound: "icq"
      }

      assert {:ok, %Settings{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
      assert UserSettings.get_notification_prefs({:user, user.id}) == prefs
    end

    test "lowercases + trims whitelist members" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: ["  #SBiffo  ", "#Italia"],
        channel_mentions: true,
        private_messages_all: false,
        private_messages_only: ["  Alice ", "BOB"],
        presence_online: false,
        presence_offline: false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_only == ["#sbiffo", "#italia"]
      assert result.private_messages_only == ["alice", "bob"]
    end

    test "folds BOTH nick and channel whitelists under ASCII casemapping (#525)" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        # #525: channels fold via canonical_target under CASEMAPPING=ascii
        # (A-Z only, brackets preserved), so `#Foo[X]` → `#foo[x]` (was the
        # #364 rfc1459 `#foo{x}` over-fold).
        channel_messages_only: ["#Foo[X]"],
        channel_mentions: true,
        private_messages_all: false,
        # Nicks fold via the same canonical_target (ASCII): case only; `[ ~` are kept.
        private_messages_only: ["Foo[Bar]", "quux~"],
        presence_online: false,
        presence_offline: false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_only == ["#foo[x]"]
      assert result.private_messages_only == ["foo[bar]", "quux~"]
    end

    test "deduplicates whitelist members preserving first-occurrence order" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: ["#a", "#b", "#A", "#c", "#B"],
        channel_mentions: true,
        private_messages_all: true,
        private_messages_only: [],
        presence_online: false,
        presence_offline: false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_only == ["#a", "#b", "#c"]
    end

    test "stores whitelist even when corresponding _all is true (UI fallback)" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: true,
        channel_messages_only: ["#sbiffo"],
        channel_mentions: true,
        private_messages_all: true,
        private_messages_only: ["alice"],
        presence_online: false,
        presence_offline: false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_messages_only == ["#sbiffo"]
      assert result.private_messages_only == ["alice"]
    end

    test "rejects when no trigger is enabled" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: [],
        channel_mentions: false,
        private_messages_all: false,
        private_messages_only: [],
        presence_online: false,
        presence_offline: false
      }

      assert {:error, %Ecto.Changeset{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
    end

    test "rejects a PUT that omits the presence keys (deploy-skew 422, stated)" do
      # `cast_bools/2` requires EVERY `@prefs_bool_keys` member present, which
      # is the contract the three original booleans already had. A cic bundle
      # older than #378 therefore 422s until it reloads — accepted: server and
      # bundle ship together, so the window is already-open tabs. Making the
      # two new booleans optional would create two classes of boolean in one
      # map, which is worse than the window.
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: [],
        channel_mentions: true,
        private_messages_all: true,
        private_messages_only: []
      }

      assert {:error, %Ecto.Changeset{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
    end

    test "presence prefs are NOT triggers — all message triggers off still rejects" do
      # The `@prefs_trigger_keys` exclusion, pinned behaviourally. That
      # validator exists to reject a map that silently mutes all MESSAGE push.
      # If the presence keys joined the list, this map would pass validation
      # because `presence_online` is true — muting messages, which is exactly
      # what the guard prevents. Consequence, accepted for v1: a
      # presence-only-push configuration is unrepresentable.
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: [],
        channel_mentions: false,
        private_messages_all: false,
        private_messages_only: [],
        presence_online: true,
        presence_offline: true
      }

      assert {:error, %Ecto.Changeset{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
    end

    test "tolerates string-keyed prefs (post-JSON-decode shape)" do
      user = user_fixture()

      prefs = %{
        "channel_messages_all" => false,
        "channel_messages_only" => ["#italia"],
        "channel_mentions" => true,
        "private_messages_all" => true,
        "private_messages_only" => [],
        "presence_online" => false,
        "presence_offline" => false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)

      result = UserSettings.get_notification_prefs({:user, user.id})
      assert result.channel_mentions == true
      assert result.channel_messages_only == ["#italia"]
    end

    test "rejects when a boolean field has a non-boolean value" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: [],
        channel_mentions: "yes",
        private_messages_all: true,
        private_messages_only: [],
        presence_online: false,
        presence_offline: false
      }

      assert {:error, %Ecto.Changeset{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
    end

    test "rejects when a list field is not a list" do
      user = user_fixture()

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: "#italia",
        channel_mentions: true,
        private_messages_all: true,
        private_messages_only: [],
        presence_online: false,
        presence_offline: false
      }

      assert {:error, %Ecto.Changeset{}} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
    end

    test "preserves other data keys (highlight_patterns) when writing prefs" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo", "bar"])

      prefs = %{
        channel_messages_all: false,
        channel_messages_only: [],
        channel_mentions: true,
        private_messages_all: true,
        private_messages_only: [],
        presence_online: false,
        presence_offline: false
      }

      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, prefs)
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end
  end

  # ---------------------------------------------------------------------------
  # muted_targets — per-conversation mute (#866)
  # ---------------------------------------------------------------------------

  defp base_prefs(muted) do
    %{
      channel_messages_all: false,
      channel_messages_only: [],
      channel_mentions: true,
      private_messages_all: true,
      private_messages_only: [],
      presence_online: false,
      presence_offline: false,
      muted_targets: muted
    }
  end

  defp put_muted(user, muted),
    do: UserSettings.put_notification_prefs({:user, user.id}, base_prefs(muted))

  defp read_muted(user),
    do: UserSettings.get_notification_prefs({:user, user.id}).muted_targets

  # ---------------------------------------------------------------------------
  # notification_sound — the in-app beep preset (#1480)
  # ---------------------------------------------------------------------------

  defp put_sound(user, prefs),
    do:
      UserSettings.put_notification_prefs(
        {:user, user.id},
        Map.merge(base_prefs(%{}), prefs)
      )

  defp read_sound(user),
    do: UserSettings.get_notification_prefs({:user, user.id}).notification_sound

  describe "notification_prefs notification_sound (#1480 — the closed-set twin)" do
    test "round-trips a member of the closed set" do
      user = user_fixture()

      assert {:ok, _} = put_sound(user, %{notification_sound: "xp_notify"})
      assert read_sound(user) == "xp_notify"
    end

    test "the WRITE rejects a value outside the closed set, naming the set" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{} = cs} =
               put_sound(user, %{notification_sound: "airhorn"})

      assert {"notification_sound must be one of " <> _, _} =
               Keyword.fetch!(cs.errors, :notification_prefs)
    end

    test "a rejected write leaves the STORED value untouched" do
      user = user_fixture()
      assert {:ok, _} = put_sound(user, %{notification_sound: "chime"})

      assert {:error, %Ecto.Changeset{}} = put_sound(user, %{notification_sound: "airhorn"})

      # The 422 is only half the contract: a validator that errors AFTER
      # writing would be indistinguishable at the changeset and would still
      # have clobbered the subject's pick.
      assert read_sound(user) == "chime"
    end

    test "the READ falls back to silence on a value the BEAM cannot name" do
      user = user_fixture()

      # Not reachable through the writer — that is the point. This is the row
      # a NEWER cic bundle wrote (a preset added after this BEAM shipped), or
      # one hand-edited in the DB. The reader must degrade to the default
      # rather than hand the client a name it will not match either.
      poison_stored_sound(user, "preset_from_the_future")

      assert read_sound(user) == "none"
    end

    test "the READ falls back to silence when the key is absent entirely" do
      user = user_fixture()
      # The pre-#1480 row: prefs configured, no sound key at all.
      assert {:ok, _} = put_muted(user, %{})
      drop_stored_sound(user)

      assert read_sound(user) == "none"
    end

    test "an OLD bundle's save preserves the pick instead of resetting it" do
      user = user_fixture()
      assert {:ok, _} = put_sound(user, %{notification_sound: "icq"})

      # `base_prefs/1` is byte-for-byte the pre-#1480 PUT body: every key the
      # old cic knows, and no `notification_sound`. The endpoint is a full
      # replace, so absence has to mean "I am saying nothing about the sound"
      # — reading it as "set it to the default" would silence an opted-in
      # subject the first time they tick any other checkbox.
      assert {:ok, _} = put_muted(user, %{})

      assert read_sound(user) == "icq"
    end

    test "an explicit \"none\" is a real choice, not an absence" do
      user = user_fixture()
      assert {:ok, _} = put_sound(user, %{notification_sound: "chime"})

      assert {:ok, _} = put_sound(user, %{notification_sound: "none"})

      assert read_sound(user) == "none"
    end
  end

  # Write a value straight into the stored blob, bypassing the validator. Used
  # only to stage rows the writer cannot produce (a future preset name, or the
  # pre-#1480 shape) — the reader's tolerance is the thing under test.
  defp poison_stored_sound(user, value),
    do: rewrite_stored_prefs(user, &Map.put(&1, "notification_sound", value))

  defp drop_stored_sound(user),
    do: rewrite_stored_prefs(user, &Map.delete(&1, "notification_sound"))

  defp rewrite_stored_prefs(user, fun) do
    {:ok, settings} = UserSettings.get_or_init({:user, user.id})
    prefs = Map.get(settings.data, "notification_prefs", %{})
    next = Map.put(settings.data, "notification_prefs", fun.(prefs))

    Repo.update!(Settings.changeset(settings, %{data: next}))
  end

  describe "notification_prefs muted_targets (#866, network-keyed since #1038)" do
    test "folds the TARGET and keeps the slug, so the stored key is the one a row matches" do
      user = user_fixture()

      assert {:ok, _} =
               put_muted(user, %{
                 "  azzurra #SBiffo " => %{"until" => nil},
                 "azzurra Alice" => %{"until" => nil}
               })

      # A-Z only on the target half, and the whole key trimmed. The slug rides
      # through VERBATIM — cic's `channelKey` does not fold it either, and a
      # server that did would store a key no lookup can rebuild. The same
      # `Identifier.channel_key/2` that `Triggers.muted?/4` builds from the
      # incoming row is what composes this.
      assert read_muted(user) == %{
               "azzurra #sbiffo" => %{"until" => nil},
               "azzurra alice" => %{"until" => nil}
             }
    end

    test "the SAME channel on two networks is two independent mutes (the #1038 point)" do
      user = user_fixture()

      assert {:ok, _} =
               put_muted(user, %{
                 "azzurra #linux" => %{"until" => nil},
                 "libera #linux" => %{"until" => nil}
               })

      assert map_size(read_muted(user)) == 2
    end

    test "unmuting on one network leaves the other network's mute standing" do
      user = user_fixture()

      assert {:ok, _} =
               put_muted(user, %{
                 "azzurra #linux" => %{"until" => nil},
                 "libera #linux" => %{"until" => nil}
               })

      # What the client does to unmute: PUT back the map without that key.
      assert {:ok, _} = put_muted(user, %{"libera #linux" => %{"until" => nil}})

      assert read_muted(user) == %{"libera #linux" => %{"until" => nil}}
    end

    # -------------------------------------------------------------------
    # The bare (pre-#1038) key shape — what an OLD cic bundle still sends
    # -------------------------------------------------------------------

    test "a BARE key is dropped at the boundary instead of stored network-blind" do
      user = user_fixture()

      # A key with no separator is not a ChannelKey. Storing it verbatim would
      # recreate exactly the defect #1038 exists to remove: a row that reads as
      # muted in settings and silences nothing, because no lookup ever builds
      # that string. `PresenceFilter.Resolver` has dropped separator-less pins
      # since they shipped; this is the same posture, not a new one.
      assert {:ok, _} = put_muted(user, %{"#noisy" => %{"until" => nil}})

      assert read_muted(user) == %{}
    end

    test "a bare key does NOT fail the whole PUT — the rest of the map survives" do
      user = user_fixture()

      # The constraint #1038 states outright: an old bundle that still sends
      # bare keys must not be able to corrupt or wipe a migrated map. Erroring
      # the request would land the noise on the wrong person (the old bundle
      # could then save NO notification setting at all) and would break the
      # tolerant contract `cast_muted_targets/2` already keeps for an absent
      # key. Unknown-is-never-fatal, in both directions (#447).
      assert {:ok, _} =
               put_muted(user, %{
                 "#noisy" => %{"until" => nil},
                 "azzurra #keepme" => %{"until" => nil}
               })

      assert read_muted(user) == %{"azzurra #keepme" => %{"until" => nil}}
    end

    test "an old bundle's read-modify-write cannot wipe a migrated mute" do
      user = user_fixture()
      assert {:ok, _} = put_muted(user, %{"azzurra #migrated" => %{"until" => nil}})

      # The old bundle GETs the prefs, spreads the map it does not understand,
      # and adds its own bare key. The composite entries are opaque strings to
      # it, so they ride back out untouched.
      old_bundle_body = Map.put(read_muted(user), "#freshly-muted-by-old-cic", %{"until" => nil})

      assert {:ok, _} = put_muted(user, old_bundle_body)

      assert read_muted(user) == %{"azzurra #migrated" => %{"until" => nil}}
    end

    test "does not over-fold non-ASCII, so #CAFÉ and #café stay two mutes (#525)" do
      user = user_fixture()

      assert {:ok, _} =
               put_muted(user, %{
                 "azzurra #CAFÉ" => %{"until" => nil},
                 "azzurra #café" => %{"until" => nil}
               })

      assert map_size(read_muted(user)) == 2
    end

    test "keeps a snooze whose until is still ahead" do
      user = user_fixture()
      until = System.os_time(:second) + 3_600

      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => until}})
      assert read_muted(user) == %{"azzurra #noisy" => %{"until" => until}}
    end

    test "drops a snooze whose until has elapsed, on READ (Q3)" do
      user = user_fixture()
      elapsed = System.os_time(:second) - 1

      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => elapsed}})

      assert read_muted(user) == %{}
    end

    test "expiry is a read projection — the elapsed row is still in the column" do
      user = user_fixture()
      elapsed = System.os_time(:second) - 1

      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => elapsed}})
      assert read_muted(user) == %{}

      # The point of Q3 being "on read": no sweeper, and the GET does not turn
      # into a write. `Push.BadgeCount` calls the reader per recount, so a
      # pruning read would issue a write per badge refresh.
      settings = Repo.get_by!(Settings, user_id: user.id)

      assert %{"muted_targets" => %{"azzurra #noisy" => %{"until" => ^elapsed}}} =
               settings.data["notification_prefs"]
    end

    test "an elapsed entry disappears from storage on the next write, without a sweeper" do
      user = user_fixture()
      elapsed = System.os_time(:second) - 1

      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => elapsed}})
      # A client PUTs back what it read, and what it read had the entry gone.
      assert {:ok, _} = put_muted(user, read_muted(user))

      settings = Repo.get_by!(Settings, user_id: user.id)
      assert settings.data["notification_prefs"]["muted_targets"] == %{}
    end

    test "an ABSENT muted_targets key leaves the stored mutes alone" do
      user = user_fixture()
      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => nil}})

      # A cic bundle predating #866 saves an unrelated checkbox. It is saying
      # nothing about mutes, not asserting there are none — clearing them here
      # would be silent data loss for the whole rollout window.
      legacy = Map.delete(base_prefs(%{}), :muted_targets)
      assert {:ok, _} = UserSettings.put_notification_prefs({:user, user.id}, legacy)

      assert read_muted(user) == %{"azzurra #noisy" => %{"until" => nil}}
    end

    test "an EXPLICIT empty map does clear them — that is how the client unmutes" do
      user = user_fixture()
      assert {:ok, _} = put_muted(user, %{"azzurra #noisy" => %{"until" => nil}})

      assert {:ok, _} = put_muted(user, %{})

      assert read_muted(user) == %{}
    end

    test "rejects a non-integer until rather than storing a mute nobody can expire" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{} = cs} =
               put_muted(user, %{"azzurra #noisy" => %{"until" => "tomorrow"}})

      assert errors_on(cs)[:notification_prefs] != nil
    end

    test "a bare key is dropped WITHOUT judging its value" do
      user = user_fixture()

      # A dropped key stores no entry, so it has no value to validate. Failing
      # here would make an old bundle's ability to save its settings depend on
      # a field that was never going to be stored — undoing the whole reason
      # the bare key is dropped rather than rejected. A CURRENT bundle always
      # sends a composite key, so its `until` is still validated (the test
      # above); nothing is weakened for the path that can actually store.
      assert {:ok, _} = put_muted(user, %{"#noisy" => %{"until" => "tomorrow"}})
      assert read_muted(user) == %{}
    end

    test "rejects a non-positive until" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} = put_muted(user, %{"azzurra #noisy" => %{"until" => 0}})
    end

    test "rejects a value that is not a map" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} = put_muted(user, %{"azzurra #noisy" => true})
    end

    test "rejects a muted_targets that is not a map" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_notification_prefs(
                 {:user, user.id},
                 %{base_prefs(%{}) | muted_targets: ["#noisy"]}
               )
    end

    test "drops a key that trims down to a bare slug with no target" do
      user = user_fixture()

      assert {:ok, _} = put_muted(user, %{"azzurra    " => %{"until" => nil}})
      assert read_muted(user) == %{}
    end

    test "drops a key that is only whitespace" do
      user = user_fixture()

      assert {:ok, _} = put_muted(user, %{"   " => %{"until" => nil}})
      assert read_muted(user) == %{}
    end

    test "bounds the entry count, because the column is a user-writable blob" do
      user = user_fixture()

      too_many =
        Map.new(1..2_001, fn n -> {"#chan#{n}", %{"until" => nil}} end)

      assert {:error, %Ecto.Changeset{}} = put_muted(user, too_many)
    end

    test "drops a sibling key the writer invented rather than persisting an unmodelled shape" do
      user = user_fixture()

      assert {:ok, _} =
               put_muted(user, %{"azzurra #noisy" => %{"until" => nil, "reason" => "loud"}})

      assert read_muted(user) == %{"azzurra #noisy" => %{"until" => nil}}
    end

    test "the reader survives a malformed stored map, failing OPEN" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      # Hand-written column, the shape a future/miscoded writer could leave.
      data = %{
        "notification_prefs" => %{
          "channel_mentions" => true,
          "muted_targets" => %{
            "#good" => %{"until" => nil},
            "#bad-until" => %{"until" => "soon"},
            "#not-a-map" => 42,
            "" => %{"until" => nil}
          }
        }
      }

      {:ok, _} = settings |> Settings.changeset(%{data: data}) |> Repo.update()

      # Only the intelligible entry survives. The unreadable ones NOTIFY rather
      # than silence forever — a mute nobody can interpret must not be a mute.
      assert read_muted(user) == %{"#good" => %{"until" => nil}}
    end
  end

  # ---------------------------------------------------------------------------
  # upload_ttl_seconds accessors (UX-4 bucket M, 2026-05-19)
  # ---------------------------------------------------------------------------

  describe "get_upload_ttl_seconds/1" do
    test "returns nil when no settings row exists" do
      fake_id = Ecto.UUID.generate()
      assert UserSettings.get_upload_ttl_seconds({:user, fake_id}) == nil
    end

    test "returns nil when row exists but no upload_ttl_seconds key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end

    test "returns nil when stored value is malformed (string instead of integer)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"upload_ttl_seconds" => "24h"}}))

      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end

    test "returns nil when stored value is zero or negative" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"upload_ttl_seconds" => 0}}))
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil

      Repo.update!(Settings.changeset(settings, %{data: %{"upload_ttl_seconds" => -1}}))
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end

    test "returns nil when stored value exceeds upper bound" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      Repo.update!(Settings.changeset(settings, %{data: %{"upload_ttl_seconds" => 31_536_001}}))
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end

    test "returns stored integer when in-range" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 3600
    end
  end

  describe "put_upload_ttl_seconds/2" do
    test "persists a positive integer and reads back identically" do
      user = user_fixture()
      assert {:ok, %Settings{}} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 86_400)
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 86_400
    end

    test "persists nil by deleting the key (clears preference)" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 3600

      assert {:ok, %Settings{}} = UserSettings.put_upload_ttl_seconds({:user, user.id}, nil)
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == nil
    end

    test "rejects zero" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 0)
    end

    test "rejects negative" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_upload_ttl_seconds({:user, user.id}, -3600)
    end

    test "rejects value above upper bound (1 year + 1 second)" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_upload_ttl_seconds({:user, user.id}, 31_536_001)
    end

    test "accepts the upper bound exactly" do
      user = user_fixture()

      assert {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 31_536_000)
      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 31_536_000
    end

    test "rejects non-integer non-nil" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_upload_ttl_seconds({:user, user.id}, "3600")

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600.5)
    end

    test "preserves other data keys (notification_prefs + highlight_patterns)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo"])

      {:ok, _} =
        UserSettings.put_notification_prefs({:user, user.id}, %{
          channel_messages_all: false,
          channel_messages_only: [],
          channel_mentions: true,
          private_messages_all: true,
          private_messages_only: [],
          presence_online: false,
          presence_offline: false
        })

      assert {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)

      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo"]
      prefs = UserSettings.get_notification_prefs({:user, user.id})
      assert prefs.channel_mentions == true
    end

    test "works for visitor subjects (visitor-parity)" do
      visitor = visitor_fixture()
      assert {:ok, _} = UserSettings.put_upload_ttl_seconds({:visitor, visitor.id}, 3600)
      assert UserSettings.get_upload_ttl_seconds({:visitor, visitor.id}) == 3600
    end
  end

  # ---------------------------------------------------------------------------
  # upload_confirm_enabled accessor (#1883 — the pre-upload confirm opt-in)
  # ---------------------------------------------------------------------------

  describe "get_upload_confirm_enabled/1" do
    test "returns false when no settings row exists" do
      assert UserSettings.get_upload_confirm_enabled({:user, Ecto.UUID.generate()}) == false
    end

    test "returns false when a row exists but carries no upload_confirm_enabled key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == false
    end

    # The default is what makes this OPT-IN rather than opt-out, so a stored
    # value that is merely truthy must NOT read as opted in — a subject whose
    # row was written by an older or buggier client stays unasked.
    test "returns false when the stored value is malformed (not the true atom)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"upload_confirm_enabled" => "yes"}}))
      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == false
    end

    test "returns true when opted in" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)
      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == true
    end
  end

  describe "put_upload_confirm_enabled/2" do
    test "persists true and reads back identically" do
      user = user_fixture()
      assert {:ok, %Settings{}} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)
      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == true
    end

    test "persists false by DELETING the key, not by storing false" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)
      {:ok, settings} = UserSettings.put_upload_confirm_enabled({:user, user.id}, false)

      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == false
      refute Map.has_key?(settings.data, "upload_confirm_enabled")
    end

    # The whole point of a shared JSON data column: a new key must not be able
    # to take a sibling setting down with it.
    test "preserves other keys in data" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)
      {:ok, _} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)

      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 3600
      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == true
    end
  end

  # ---------------------------------------------------------------------------
  # ban_mask_form accessor (issue 2347 — the default ban type for /kb, Kickban)
  # ---------------------------------------------------------------------------

  describe "get_ban_mask_form/1" do
    test "returns :host when no settings row exists — today's /kb behaviour" do
      assert UserSettings.get_ban_mask_form({:user, Ecto.UUID.generate()}) == :host
    end

    test "returns :host when a row exists but carries no ban_mask_form key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_ban_mask_form({:user, user.id}) == :host
    end

    # A hand-edited or future-client row must not widen or narrow the ban
    # into something the subject never picked: an unknown value reads as
    # the default, never as a guess at what was meant.
    test "returns :host when the stored value is outside the closed set" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"ban_mask_form" => "domain"}}))
      assert UserSettings.get_ban_mask_form({:user, user.id}) == :host
    end

    test "returns the stored form for each member of the closed set" do
      for form <- UserSettings.ban_mask_forms() do
        user = user_fixture()
        {:ok, _} = UserSettings.put_ban_mask_form({:user, user.id}, Atom.to_string(form))
        assert UserSettings.get_ban_mask_form({:user, user.id}) == form
      end
    end
  end

  describe "put_ban_mask_form/2" do
    test "persists nick and reads it back" do
      user = user_fixture()
      assert {:ok, %Settings{}} = UserSettings.put_ban_mask_form({:user, user.id}, "nick")
      assert UserSettings.get_ban_mask_form({:user, user.id}) == :nick
    end

    test "persists the default by DELETING the key, not by storing \"host\"" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_ban_mask_form({:user, user.id}, "user_host")
      {:ok, settings} = UserSettings.put_ban_mask_form({:user, user.id}, "host")

      assert UserSettings.get_ban_mask_form({:user, user.id}) == :host
      refute Map.has_key?(settings.data, "ban_mask_form")
    end

    test "rejects a value outside the closed set with a :ban_mask_form error, storing nothing" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_ban_mask_form({:user, user.id}, "nick")

      for bad <- ["domain", "", "NICK", nil, 1, :nick] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 UserSettings.put_ban_mask_form({:user, user.id}, bad)

        assert Keyword.has_key?(cs.errors, :ban_mask_form)
      end

      assert UserSettings.get_ban_mask_form({:user, user.id}) == :nick
    end

    test "preserves other keys in data" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)
      {:ok, _} = UserSettings.put_ban_mask_form({:user, user.id}, "nick")

      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == true
      assert UserSettings.get_ban_mask_form({:user, user.id}) == :nick
    end
  end

  # ---------------------------------------------------------------------------
  # ignores accessors (#162 — the /ignore mask list)
  # ---------------------------------------------------------------------------

  describe "get_ignores/2" do
    test "reads [] when no row, no key, or a malformed value" do
      assert UserSettings.get_ignores({:user, Ecto.UUID.generate()}, "azzurra") == []

      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_ignores({:user, user.id}, "azzurra") == []

      # A malformed value must fail OPEN — never a user silently ignoring everyone.
      Repo.update!(Settings.changeset(settings, %{data: %{"ignores" => "garbage"}}))
      assert UserSettings.get_ignores({:user, user.id}, "azzurra") == []

      Repo.update!(Settings.changeset(settings, %{data: %{"ignores" => %{"azzurra" => "nope"}}}))
      assert UserSettings.get_ignores({:user, user.id}, "azzurra") == []
    end

    # issue 2294 — the list used to be bare mask STRINGS. A node running this
    # code WILL read rows an older one wrote (a hot reload runs no migration),
    # so the legacy encoding reads as a pattern-less entry rather than as junk.
    test "a legacy bare-string list reads as pattern-less entries" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(
        Settings.changeset(settings, %{
          data: %{"ignores" => %{"azzurra" => ["spambot!*@*", 42, %{"nope" => 1}]}}
        })
      )

      assert [%Ignore{mask: "spambot!*@*", text_pattern: nil}] =
               UserSettings.get_ignores({:user, user.id}, "azzurra")
    end

    test "is keyed by network — an ignore on one network does not leak to another" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      assert [%Ignore{mask: "spambot!*@*", text_pattern: nil}] =
               UserSettings.get_ignores({:user, user.id}, "azzurra")

      assert UserSettings.get_ignores({:user, user.id}, "ircnet") == []
    end
  end

  describe "add_ignore/5" do
    test "normalises a bare nick and returns the resulting list" do
      user = user_fixture()

      assert {:ok, :added, %Ignore{mask: "spambot!*@*", text_pattern: nil}, [%Ignore{mask: "spambot!*@*"}]} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "SpamBot", nil, :ascii)
    end

    test "is idempotent across spellings of the same mask" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      assert {:ok, :already_ignored, %Ignore{mask: "spambot!*@*"}, [%Ignore{mask: "spambot!*@*"}]} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "SPAMBOT!*@*", nil, :ascii)
    end

    # issue 2294 — identity is the PAIR. The relay case IS two entries on one
    # mask; collapsing them on the mask alone would make the second add a
    # no-op and the feature unusable for what it was asked for.
    test "the same mask with two text patterns is two entries, not one" do
      user = user_fixture()

      {:ok, :added, _, _} =
        UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)

      assert {:ok, :added, %Ignore{mask: "relay!*@*", text_pattern: "<B>*"}, list} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<B>*", :ascii)

      assert length(list) == 2
    end

    test "a pattern-less add beside a targeted one on the same mask is a THIRD entry" do
      user = user_fixture()

      {:ok, :added, _, _} =
        UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)

      assert {:ok, :added, %Ignore{text_pattern: nil}, [_, _]} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", nil, :ascii)
    end

    test "an identical pair is still idempotent" do
      user = user_fixture()

      {:ok, :added, _, _} =
        UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)

      assert {:ok, :already_ignored, _, [_]} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "RELAY", "<A>*", :ascii)
    end

    test "rejects an unparseable mask" do
      user = user_fixture()

      assert {:error, :invalid_mask} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "a b", nil, :ascii)

      assert UserSettings.get_ignores({:user, user.id}, "azzurra") == []
    end

    test "rejects an unusable text pattern on its own token" do
      user = user_fixture()

      assert {:error, :invalid_text_pattern} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "  ", :ascii)

      assert {:error, :invalid_text_pattern} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "a\r\nb", :ascii)

      assert UserSettings.get_ignores({:user, user.id}, "azzurra") == []
    end

    test "refuses past the per-network cap" do
      user = user_fixture()

      for i <- 1..100 do
        {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "n#{i}", nil, :ascii)
      end

      assert {:error, :list_full} =
               UserSettings.add_ignore({:user, user.id}, "azzurra", "one-more", nil, :ascii)

      # The cap is per network: another network is untouched.
      assert {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "ircnet", "fine", nil, :ascii)
    end

    test "preserves sibling settings keys" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_ttl_seconds({:user, user.id}, 3600)
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      assert UserSettings.get_upload_ttl_seconds({:user, user.id}) == 3600
    end

    # The STORED encoding, not the decoded one: a pattern-less entry writes the
    # `mask` key alone, so the common row does not grow a `null`.
    test "stores the entry as a map, omitting the text key when there is none" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)

      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      assert settings.data["ignores"]["azzurra"] == [
               %{"mask" => "relay!*@*", "text_pattern" => "<A>*"},
               %{"mask" => "spambot!*@*"}
             ]
    end
  end

  describe "remove_ignore/5" do
    test "removes by normalised mask and returns the resulting list" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      {:ok, _, _, _} =
        UserSettings.add_ignore({:user, user.id}, "azzurra", "*!*@evil.example", nil, :ascii)

      assert {:ok, :removed, %Ignore{mask: "spambot!*@*"}, [%Ignore{mask: "*!*@evil.example"}]} =
               UserSettings.remove_ignore({:user, user.id}, "azzurra", "SPAMBOT", nil, :ascii)
    end

    test "is idempotent — removing an absent mask is still ok" do
      user = user_fixture()

      assert {:ok, :not_ignored, %Ignore{mask: "nobody!*@*"}, []} =
               UserSettings.remove_ignore({:user, user.id}, "azzurra", "nobody", nil, :ascii)
    end

    test "removing an absent mask creates no settings row" do
      user = user_fixture()

      assert {:ok, :not_ignored, _, []} =
               UserSettings.remove_ignore({:user, user.id}, "azzurra", "nobody", nil, :ascii)

      assert Repo.all(Settings) == []
    end

    # issue 2294 — a removal is the EXACT inverse of the add that wrote the
    # entry. Naming no pattern must not delete a targeted rule the operator
    # never named, and naming the wrong one must not delete anything.
    test "a pattern-less removal leaves a targeted entry on the same mask standing" do
      user = user_fixture()

      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)

      assert {:ok, :not_ignored, %Ignore{text_pattern: nil}, [%Ignore{text_pattern: "<A>*"}]} =
               UserSettings.remove_ignore({:user, user.id}, "azzurra", "relay", nil, :ascii)
    end

    test "removes the pair that was named and only that one" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<A>*", :ascii)
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "relay", "<B>*", :ascii)

      assert {:ok, :removed, %Ignore{text_pattern: "<A>*"}, [%Ignore{text_pattern: "<B>*"}]} =
               UserSettings.remove_ignore({:user, user.id}, "azzurra", "RELAY", "<A>*", :ascii)
    end

    # The put_or_delete rule: an empty list is ABSENCE, not a stored [].
    test "an emptied network drops its key, and an emptied map drops the ignores key" do
      user = user_fixture()
      {:ok, _, _, _} = UserSettings.add_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      {:ok, _, _, _} =
        UserSettings.remove_ignore({:user, user.id}, "azzurra", "spambot", nil, :ascii)

      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      refute Map.has_key?(settings.data, "ignores")
    end
  end

  # ---------------------------------------------------------------------------
  # dcc_auto_accept accessors (issue 2143 — per-network DCC auto-accept opt-in)
  # ---------------------------------------------------------------------------

  describe "get_dcc_auto_accept/2" do
    # The posture is the INVERSE of get_ignores/2 above, and that inversion is
    # the point of this test. An unreadable ignore list must fail OPEN
    # (messages delivered); an unreadable auto-accept must fail CLOSED (the
    # banner stays), because the failure mode of reading garbage as `true` is
    # a stranger's file on the spool with no human in the loop.
    test "reads false when no row, no key, or a malformed value" do
      assert UserSettings.get_dcc_auto_accept({:user, Ecto.UUID.generate()}, "azzurra") == false

      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == false

      Repo.update!(Settings.changeset(settings, %{data: %{"dcc_auto_accept" => "garbage"}}))
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == false

      Repo.update!(Settings.changeset(settings, %{data: %{"dcc_auto_accept" => %{"azzurra" => "yes"}}}))

      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == false

      # Only the literal boolean true enables. A truthy-looking 1 does not.
      Repo.update!(Settings.changeset(settings, %{data: %{"dcc_auto_accept" => %{"azzurra" => 1}}}))
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == false
    end

    test "is keyed by network — enabling one network does not enable another" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", true)

      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == true
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "ircnet") == false
    end
  end

  describe "put_dcc_auto_accept/3" do
    test "round-trips true and back to false" do
      user = user_fixture()

      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", true)
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == true

      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", false)
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == false
    end

    # The put_or_delete rule, twice: false is ABSENCE (a fresh subject already
    # reads false, so a stored false would be a second spelling of the
    # default), and an emptied map drops the top key entirely.
    test "false drops its network key, and an emptied map drops the dcc_auto_accept key" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", true)
      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "ircnet", true)
      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", false)

      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      assert settings.data["dcc_auto_accept"] == %{"ircnet" => true}

      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "ircnet", false)
      {:ok, emptied} = UserSettings.get_or_init({:user, user.id})
      refute Map.has_key?(emptied.data, "dcc_auto_accept")
    end

    test "preserves other data keys" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_upload_confirm_enabled({:user, user.id}, true)
      {:ok, _} = UserSettings.put_dcc_auto_accept({:user, user.id}, "azzurra", true)

      assert UserSettings.get_upload_confirm_enabled({:user, user.id}) == true
      assert UserSettings.get_dcc_auto_accept({:user, user.id}, "azzurra") == true
    end
  end

  # ---------------------------------------------------------------------------
  # show_peer_profiles accessor (M2)
  # ---------------------------------------------------------------------------

  describe "get_show_peer_profiles/1" do
    test "returns false when no settings row exists" do
      fake_id = Ecto.UUID.generate()
      assert UserSettings.get_show_peer_profiles({:user, fake_id}) == false
    end

    test "returns false when row exists but no show_peer_profiles key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == false
    end

    test "returns false when stored value is malformed (not the true atom)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(Settings.changeset(settings, %{data: %{"show_peer_profiles" => "yes"}}))
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == false
    end

    test "returns true when opted in" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_show_peer_profiles({:user, user.id}, true)
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == true
    end
  end

  describe "put_show_peer_profiles/2" do
    test "persists true and reads back identically" do
      user = user_fixture()
      assert {:ok, %Settings{}} = UserSettings.put_show_peer_profiles({:user, user.id}, true)
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == true
    end

    test "persists false by deleting the key (clears back to default)" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_show_peer_profiles({:user, user.id}, true)
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == true

      assert {:ok, %Settings{}} = UserSettings.put_show_peer_profiles({:user, user.id}, false)
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == false
    end

    test "preserves other data keys (highlight_patterns)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo"])

      assert {:ok, _} = UserSettings.put_show_peer_profiles({:user, user.id}, true)

      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo"]
      assert UserSettings.get_show_peer_profiles({:user, user.id}) == true
    end

    test "works for visitor subjects (visitor-parity)" do
      visitor = visitor_fixture()
      assert {:ok, _} = UserSettings.put_show_peer_profiles({:visitor, visitor.id}, true)
      assert UserSettings.get_show_peer_profiles({:visitor, visitor.id}) == true
    end
  end

  # ---------------------------------------------------------------------------
  # reset_for_user/1
  # ---------------------------------------------------------------------------

  describe "reset_for_user/1" do
    test "deletes the settings row so subsequent reads return defaults" do
      user = user_fixture()
      other = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo", "bar"])
      {:ok, _} = UserSettings.set_highlight_patterns({:user, other.id}, ["keep-me"])

      # Pre-condition: both users have custom patterns
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
      assert UserSettings.get_highlight_patterns({:user, other.id}) == ["keep-me"]

      assert :ok = UserSettings.reset_for_user(user.id)

      # User's settings reset to defaults; other user's preserved.
      assert UserSettings.get_highlight_patterns({:user, user.id}) == []
      assert UserSettings.get_highlight_patterns({:user, other.id}) == ["keep-me"]
    end

    test "is idempotent when user has no settings row" do
      user = user_fixture()
      assert :ok = UserSettings.reset_for_user(user.id)
    end
  end

  # ---------------------------------------------------------------------------
  # aliases accessors (#385 user-defined command aliases)
  # ---------------------------------------------------------------------------

  describe "get_aliases/1" do
    test "returns %{} when no settings row exists" do
      fake_id = Ecto.UUID.generate()
      assert UserSettings.get_aliases({:user, fake_id}) == %{}
    end

    test "returns %{} when row exists but no aliases key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_aliases({:user, user.id}) == %{}
    end

    test "returns %{} when stored value is malformed (list instead of map)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      Repo.update!(Settings.changeset(settings, %{data: %{"aliases" => ["not", "a", "map"]}}))
      assert UserSettings.get_aliases({:user, user.id}) == %{}
    end

    test "filters non-string entries defensively (string => string only)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(
        Settings.changeset(settings, %{
          data: %{"aliases" => %{"wii" => "whois $1 $1", "bad" => 42}}
        })
      )

      assert UserSettings.get_aliases({:user, user.id}) == %{"wii" => "whois $1 $1"}
    end

    test "returns the stored map when present" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "whois $1 $1"})
      assert UserSettings.get_aliases({:user, user.id}) == %{"wii" => "whois $1 $1"}
    end
  end

  describe "set_aliases/2" do
    test "persists a map and reads back identically" do
      user = user_fixture()

      aliases = %{"wii" => "whois $1 $1", "j" => "join $*"}

      assert {:ok, %Settings{}} = UserSettings.set_aliases({:user, user.id}, aliases)
      assert UserSettings.get_aliases({:user, user.id}) == aliases
    end

    test "lowercases alias names (case-insensitive keys)" do
      user = user_fixture()
      assert {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"WII" => "whois $1 $1"})
      assert UserSettings.get_aliases({:user, user.id}) == %{"wii" => "whois $1 $1"}
    end

    test "trims surrounding whitespace from name and expansion" do
      user = user_fixture()
      assert {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"  wii  " => "  whois $1  "})
      assert UserSettings.get_aliases({:user, user.id}) == %{"wii" => "whois $1"}
    end

    test "accepts an empty map (clears all aliases)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "whois $1 $1"})
      assert {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{})
      assert UserSettings.get_aliases({:user, user.id}) == %{}
    end

    test "rejects an empty alias name" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, %{"" => "whois"})
    end

    test "rejects an alias name containing whitespace" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.set_aliases({:user, user.id}, %{"wi i" => "whois"})
    end

    test "rejects an empty expansion" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "   "})
    end

    test "rejects non-string values" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, %{"wii" => 42})
    end

    test "rejects a name longer than 32 bytes" do
      user = user_fixture()
      long = String.duplicate("a", 33)
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, %{long => "whois"})
    end

    test "rejects an expansion longer than 512 bytes" do
      user = user_fixture()
      long = String.duplicate("x", 513)
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, %{"big" => long})
    end

    test "rejects more than 200 aliases" do
      user = user_fixture()
      too_many = Map.new(1..201, fn n -> {"a#{n}", "whois"} end)
      assert {:error, %Ecto.Changeset{}} = UserSettings.set_aliases({:user, user.id}, too_many)
    end

    test "preserves other data keys (highlight_patterns)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo", "bar"])

      assert {:ok, _} = UserSettings.set_aliases({:user, user.id}, %{"wii" => "whois $1 $1"})
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end

    test "works for visitor subjects (visitor-parity)" do
      visitor = visitor_fixture()
      assert {:ok, _} = UserSettings.set_aliases({:visitor, visitor.id}, %{"wii" => "whois $1 $1"})
      assert UserSettings.get_aliases({:visitor, visitor.id}) == %{"wii" => "whois $1 $1"}
    end
  end

  # ---------------------------------------------------------------------------
  # last_client_prefix64 accessors (#543 INC-3 — dumb base16 string store)
  # ---------------------------------------------------------------------------

  describe "get/put_last_client_prefix64 — opaque base16 string store" do
    test "round-trips a base16 string" do
      user = user_fixture()
      hex = Base.encode16(<<0x20, 0x01, 0x0D, 0xB8, 0, 1, 0, 2>>)

      assert {:ok, _} = UserSettings.put_last_client_prefix64({:user, user.id}, hex)
      assert UserSettings.get_last_client_prefix64({:user, user.id}) == hex
    end

    test "last write wins (roam) — the putter replaces, not appends" do
      user = user_fixture()
      first = Base.encode16(<<1, 2, 3, 4>>)
      second = Base.encode16(<<5, 6, 7, 8>>)

      {:ok, _} = UserSettings.put_last_client_prefix64({:user, user.id}, first)
      {:ok, _} = UserSettings.put_last_client_prefix64({:user, user.id}, second)
      assert UserSettings.get_last_client_prefix64({:user, user.id}) == second
    end

    test "get returns nil when no settings row exists" do
      user = user_fixture()
      assert UserSettings.get_last_client_prefix64({:user, user.id}) == nil
    end

    test "get returns nil when the row exists but the key is absent" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_last_client_prefix64({:user, user.id}) == nil
    end

    test "get returns nil for a malformed (non-string) stored value" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      # Bypass the typed putter to inject a bad shape (a miscoded writer).
      {:ok, _} =
        Repo.update(Settings.changeset(settings, %{data: %{"last_client_prefix64" => 123}}))

      assert UserSettings.get_last_client_prefix64({:user, user.id}) == nil
    end

    test "put rejects an empty string" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = UserSettings.put_last_client_prefix64({:user, user.id}, "")
    end

    test "put rejects a non-base16 string" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_last_client_prefix64({:user, user.id}, "not-hex-zz")
    end

    test "put preserves other data keys (highlight_patterns)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo", "bar"])

      {:ok, _} = UserSettings.put_last_client_prefix64({:user, user.id}, Base.encode16(<<9, 9>>))
      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
    end

    test "works for visitor subjects (visitor-parity)" do
      visitor = visitor_fixture()
      hex = Base.encode16(<<0xCA, 0xFE>>)

      assert {:ok, _} = UserSettings.put_last_client_prefix64({:visitor, visitor.id}, hex)
      assert UserSettings.get_last_client_prefix64({:visitor, visitor.id}) == hex
    end
  end

  # ---------------------------------------------------------------------------
  # auto_away_debounce_seconds accessors (#348)
  # ---------------------------------------------------------------------------
  #
  # THREE states, one scalar — the setting is one control per vjt's ruling
  # (a delay AND an off switch), so it is one key and never a value plus a
  # sibling boolean:
  #
  #   nil         no preference — the session keeps the server-wide default
  #   :disabled   auto-away OFF for this subject: no timer is ever armed
  #   n           seconds to wait after the last visible device hides
  #
  # `:disabled` is an ATOM in the context API (CLAUDE.md: atoms for closed
  # sets) and the integer `0` on the JSON side of the boundary. The integer
  # `0` is therefore NOT a valid seconds value here — passing it in is a
  # 422, exactly like -1.

  describe "get_auto_away_debounce_seconds/1" do
    test "returns nil when no settings row exists" do
      fake_id = Ecto.UUID.generate()
      assert UserSettings.get_auto_away_debounce_seconds({:user, fake_id}) == nil
    end

    test "returns nil when the row exists but has no auto_away_debounce_seconds key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
    end

    test "decodes the stored 0 sentinel as :disabled" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})
      Repo.update!(Settings.changeset(settings, %{data: %{"auto_away_debounce_seconds" => 0}}))

      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == :disabled
    end

    test "returns nil for malformed stored values (never crashes, falls back to default)" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      for bogus <- ["600", -1, 1.5, %{"seconds" => 600}] do
        Repo.update!(Settings.changeset(settings, %{data: %{"auto_away_debounce_seconds" => bogus}}))

        assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
      end
    end

    test "returns nil for a stored value above the accepted range" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      Repo.update!(
        Settings.changeset(settings, %{
          data: %{"auto_away_debounce_seconds" => UserSettings.auto_away_debounce_seconds_max() + 1}
        })
      )

      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
    end
  end

  describe "put_auto_away_debounce_seconds/2" do
    test "persists a positive integer and reads back identically" do
      user = user_fixture()

      assert {:ok, %Settings{}} =
               UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, label(user))

      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == 120
    end

    test "persists :disabled and reads it back as :disabled" do
      user = user_fixture()

      assert {:ok, %Settings{}} =
               UserSettings.put_auto_away_debounce_seconds({:user, user.id}, :disabled, label(user))

      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == :disabled
    end

    test "nil clears the preference (back to the server default)" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, label(user))

      assert {:ok, %Settings{}} =
               UserSettings.put_auto_away_debounce_seconds({:user, user.id}, nil, label(user))

      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == nil
    end

    test "accepts both ends of the range exactly" do
      user = user_fixture()
      min = UserSettings.auto_away_debounce_seconds_min()
      max = UserSettings.auto_away_debounce_seconds_max()

      assert {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, min, label(user))
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == min

      assert {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, max, label(user))
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == max
    end

    test "rejects out-of-range, zero and non-integer values at the boundary" do
      user = user_fixture()
      min = UserSettings.auto_away_debounce_seconds_min()
      max = UserSettings.auto_away_debounce_seconds_max()

      for bogus <- [0, -1, min - 1, max + 1, "120", 1.5, :off] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 UserSettings.put_auto_away_debounce_seconds({:user, user.id}, bogus, label(user))

        assert Keyword.has_key?(cs.errors, :auto_away_debounce_seconds)
      end
    end

    test "preserves other data keys (merge semantics, not replace)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo", "bar"])

      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 300, label(user))

      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo", "bar"]
      assert UserSettings.get_auto_away_debounce_seconds({:user, user.id}) == 300
    end

    test "works for visitor subjects (visitor-parity at the store layer)" do
      visitor = visitor_fixture()

      assert {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:visitor, visitor.id}, 60, label(visitor))
      assert UserSettings.get_auto_away_debounce_seconds({:visitor, visitor.id}) == 60
    end
  end

  # ---------------------------------------------------------------------------
  # put_auto_away_debounce_seconds/3 — the two announcements (#348)
  # ---------------------------------------------------------------------------
  #
  # A write has two audiences and they need different shapes: live
  # `Session.Server` processes, which want a raw term on a bridge topic no
  # WS client can join, and the subject's other devices, which want the
  # JSON-encodable wire event on the public user topic. Both leave from
  # the context, so no door can persist the value without announcing it.

  describe "put_auto_away_debounce_seconds/3 broadcasts" do
    setup do
      user = user_fixture()
      label = label(user)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user_settings(label))

      {:ok, user: user, label: label}
    end

    test "a delay reaches sessions as a term and devices as a wire event", %{
      user: user,
      label: label
    } do
      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, label)

      assert_receive {:auto_away_debounce_changed, 120}

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :auto_away_debounce_changed, auto_away_debounce_seconds: 120}
      }
    end

    test "OFF stays an atom for sessions and becomes 0 for devices", %{user: user, label: label} do
      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, :disabled, label)

      assert_receive {:auto_away_debounce_changed, :disabled}

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :auto_away_debounce_changed, auto_away_debounce_seconds: 0}
      }
    end

    test "clearing the preference is announced too, as nil/null", %{user: user, label: label} do
      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, label)
      assert_receive {:auto_away_debounce_changed, 120}

      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, nil, label)

      assert_receive {:auto_away_debounce_changed, nil}

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :auto_away_debounce_changed, auto_away_debounce_seconds: nil}
      }
    end

    test "a rejected value announces nothing", %{user: user, label: label} do
      over = UserSettings.auto_away_debounce_seconds_max() + 1

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_auto_away_debounce_seconds({:user, user.id}, over, label)

      refute_receive {:auto_away_debounce_changed, _}, 100
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :auto_away_debounce_changed}}, 100
    end

    test "another subject's topics stay silent", %{user: user, label: label} do
      other = user_fixture()
      other_label = label(other)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user_settings(other_label))

      {:ok, _} = UserSettings.put_auto_away_debounce_seconds({:user, user.id}, 120, label)

      assert_receive {:auto_away_debounce_changed, 120}
      refute_receive {:auto_away_debounce_changed, _}, 100
    end
  end

  # ---------------------------------------------------------------------------
  # Leave reasons (issue 2150) — the remembered QUIT/PART message and the
  # auto-away reason
  # ---------------------------------------------------------------------------
  #
  # Two keys, ONE shape, because they answer the same question in two
  # voices: free text the subject wants on the wire when they leave, or
  # when the bouncer marks them away for them. Both are `String.t() | nil`,
  # both refuse CR/LF/NUL AT SAVE TIME, and for both the empty string is
  # the SAME state as no key at all.
  #
  # The empty-string rule is the one worth a test of its own: were `""`
  # stored, "no default" would have two spellings and every reader
  # downstream would owe a second check. The store answers that here, once,
  # by deleting the key.

  describe "get/put_quit_part_reason — the remembered leave message" do
    test "returns nil when no settings row exists" do
      assert UserSettings.get_quit_part_reason({:user, Ecto.UUID.generate()}) == nil
    end

    test "returns nil when the row exists but has no quit_part_reason key" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})

      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
    end

    test "persists a reason and reads it back byte-identical" do
      user = user_fixture()

      assert {:ok, %Settings{}} =
               UserSettings.put_quit_part_reason({:user, user.id}, "gone fishing", label(user))

      assert UserSettings.get_quit_part_reason({:user, user.id}) == "gone fishing"
    end

    test "the empty string CLEARS the key rather than storing \"\"" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label(user))

      assert {:ok, %Settings{} = saved} =
               UserSettings.put_quit_part_reason({:user, user.id}, "", label(user))

      # Both halves matter: the accessor says "no default", AND the key is
      # physically absent from `data`. Asserting only the first would pass
      # on a stored `""` that some later reader treats as a real value.
      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
      refute Map.has_key?(saved.data, "quit_part_reason")
    end

    test "nil clears the key too, the same state the empty string leaves" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label(user))

      assert {:ok, %Settings{} = saved} =
               UserSettings.put_quit_part_reason({:user, user.id}, nil, label(user))

      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
      refute Map.has_key?(saved.data, "quit_part_reason")
    end

    test "refuses CR/LF/NUL at SAVE time, so no stored value can smuggle a line" do
      user = user_fixture()

      for smuggled <- ["bye\r\nJOIN #evil", "bye\nJOIN #evil", "bye\rJOIN #evil", "bye\x00"] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 UserSettings.put_quit_part_reason({:user, user.id}, smuggled, label(user))

        assert Keyword.has_key?(cs.errors, :quit_part_reason)
      end

      # Nothing was stored on the way to those rejections.
      assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
    end

    test "refuses a value past the byte ceiling, and accepts one exactly at it" do
      user = user_fixture()
      max = UserSettings.leave_reason_max_bytes()

      assert {:error, %Ecto.Changeset{} = cs} =
               UserSettings.put_quit_part_reason(
                 {:user, user.id},
                 String.duplicate("a", max + 1),
                 label(user)
               )

      assert Keyword.has_key?(cs.errors, :quit_part_reason)

      at_cap = String.duplicate("a", max)
      assert {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, at_cap, label(user))
      assert UserSettings.get_quit_part_reason({:user, user.id}) == at_cap
    end

    test "the ceiling counts BYTES, not graphemes" do
      user = user_fixture()
      max = UserSettings.leave_reason_max_bytes()

      # Each `è` is two bytes: a grapheme count would admit twice the
      # material the wire has room for.
      over = String.duplicate("è", div(max, 2) + 1)
      assert byte_size(over) > max
      assert String.length(over) <= max

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_quit_part_reason({:user, user.id}, over, label(user))
    end

    test "refuses a non-binary, non-nil value" do
      user = user_fixture()

      for bogus <- [42, :bye, %{"reason" => "bye"}, ["bye"]] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 UserSettings.put_quit_part_reason({:user, user.id}, bogus, label(user))

        assert Keyword.has_key?(cs.errors, :quit_part_reason)
      end
    end

    test "preserves other data keys (merge semantics, not replace)" do
      user = user_fixture()
      {:ok, _} = UserSettings.set_highlight_patterns({:user, user.id}, ["foo"])

      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label(user))

      assert UserSettings.get_highlight_patterns({:user, user.id}) == ["foo"]
      assert UserSettings.get_quit_part_reason({:user, user.id}) == "bbl"
    end

    test "works for visitor subjects (visitor-parity at the store layer)" do
      visitor = visitor_fixture()

      assert {:ok, _} =
               UserSettings.put_quit_part_reason({:visitor, visitor.id}, "ciao", label(visitor))

      assert UserSettings.get_quit_part_reason({:visitor, visitor.id}) == "ciao"
    end

    test "a malformed stored value reads back as nil rather than crashing" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      for bogus <- [42, %{"a" => 1}, ["bye"], true] do
        Repo.update!(Settings.changeset(settings, %{data: %{"quit_part_reason" => bogus}}))

        assert UserSettings.get_quit_part_reason({:user, user.id}) == nil
      end
    end
  end

  describe "get/put_auto_away_reason — the timed-away message" do
    test "returns nil when nothing is stored, so the caller keeps its constant" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})

      assert UserSettings.get_auto_away_reason({:user, user.id}) == nil
    end

    test "persists a reason and reads it back byte-identical" do
      user = user_fixture()

      assert {:ok, _} =
               UserSettings.put_auto_away_reason({:user, user.id}, "afk, back later", label(user))

      assert UserSettings.get_auto_away_reason({:user, user.id}) == "afk, back later"
    end

    test "the empty string CLEARS the key rather than storing \"\"" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "afk", label(user))

      assert {:ok, %Settings{} = saved} =
               UserSettings.put_auto_away_reason({:user, user.id}, "", label(user))

      assert UserSettings.get_auto_away_reason({:user, user.id}) == nil
      refute Map.has_key?(saved.data, "auto_away_reason")
    end

    test "refuses CR/LF/NUL at SAVE time" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{} = cs} =
               UserSettings.put_auto_away_reason({:user, user.id}, "afk\r\nQUIT", label(user))

      assert Keyword.has_key?(cs.errors, :auto_away_reason)
    end

    test "the two leave-reason keys are independent of one another" do
      user = user_fixture()

      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "leaving", label(user))
      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "idle", label(user))

      assert UserSettings.get_quit_part_reason({:user, user.id}) == "leaving"
      assert UserSettings.get_auto_away_reason({:user, user.id}) == "idle"

      # Clearing one must not disturb the other — they share a JSON blob and
      # a write path, which is exactly where a careless `Map.put` would fuse
      # them.
      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "", label(user))

      assert UserSettings.get_quit_part_reason({:user, user.id}) == "leaving"
      assert UserSettings.get_auto_away_reason({:user, user.id}) == nil
    end
  end

  describe "get/put_away_nick_suffix — the auto-away nick rename (#1894)" do
    test "returns nil when nothing is stored — the rename ships OFF" do
      user = user_fixture()
      {:ok, _} = UserSettings.get_or_init({:user, user.id})

      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "persists a suffix and reads it back byte-identical" do
      user = user_fixture()

      assert {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, "-away", label(user))
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == "-away"
    end

    test "the empty string CLEARS the key rather than storing \"\"" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, "-away", label(user))

      assert {:ok, %Settings{} = saved} =
               UserSettings.put_away_nick_suffix({:user, user.id}, "", label(user))

      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
      refute Map.has_key?(saved.data, "away_nick_suffix")
    end

    test "nil switches it off the same way" do
      user = user_fixture()
      {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, "-away", label(user))

      assert {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, nil, label(user))
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "refuses anything that is not a legal nick tail" do
      user = user_fixture()

      for bad <- [" away", "-away!", "-a way", "-away\r\nQUIT", "-caffè"] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 UserSettings.put_away_nick_suffix({:user, user.id}, bad, label(user)),
               "expected #{inspect(bad)} to be refused"

        assert Keyword.has_key?(cs.errors, :away_nick_suffix)
      end

      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "refuses a non-string" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{} = cs} =
               UserSettings.put_away_nick_suffix({:user, user.id}, 42, label(user))

      assert Keyword.has_key?(cs.errors, :away_nick_suffix)
    end

    # The bound is the nick ceiling minus the one character a base needs,
    # read from the production constant rather than retyped.
    test "refuses a suffix with no room left for a base nick" do
      user = user_fixture()
      too_long = String.duplicate("a", Grappa.IRC.Identifier.max_nick_length())

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_away_nick_suffix({:user, user.id}, too_long, label(user))

      assert {:ok, _} =
               UserSettings.put_away_nick_suffix(
                 {:user, user.id},
                 String.duplicate("a", Grappa.IRC.Identifier.max_nick_length() - 1),
                 label(user)
               )
    end

    # A row hand-edited past the writer's guard must not reach an outbound
    # NICK line. The reader re-runs the same predicate and degrades to OFF.
    test "a stored value the writer could not have produced reads back as OFF" do
      user = user_fixture()
      {:ok, settings} = UserSettings.get_or_init({:user, user.id})

      {:ok, _} =
        settings
        |> Ecto.Changeset.change(data: Map.put(settings.data, "away_nick_suffix", " oops\r\n"))
        |> Grappa.Repo.update()

      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end

    test "it is independent of the leave-reason keys that share the blob" do
      user = user_fixture()

      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "idle", label(user))
      {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, "-away", label(user))

      assert UserSettings.get_auto_away_reason({:user, user.id}) == "idle"
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == "-away"

      {:ok, _} = UserSettings.put_away_nick_suffix({:user, user.id}, "", label(user))

      assert UserSettings.get_auto_away_reason({:user, user.id}) == "idle"
      assert UserSettings.get_away_nick_suffix({:user, user.id}) == nil
    end
  end

  # ---------------------------------------------------------------------------
  # The leave-reason announcements (issue 2150)
  # ---------------------------------------------------------------------------
  #
  # The two keys do NOT have the same audience, and that asymmetry is the
  # design rather than an oversight:
  #
  #   * `quit_part_reason` is resolved per-REQUEST at the web edge, so no
  #     live `Session.Server` holds a copy that could go stale. It needs the
  #     user topic (other devices) and nothing else. A bridge broadcast
  #     would be a message with no reader.
  #   * `auto_away_reason` IS carried on session state, so it needs both —
  #     the bridge term for the live sessions and the wire event for the
  #     devices. That is the #348 shape exactly.

  describe "leave-reason broadcasts (issue 2150)" do
    setup do
      user = user_fixture()
      label = label(user)

      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user(label))
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user_settings(label))

      {:ok, user: user, label: label}
    end

    test "a quit/part reason reaches the devices as a wire event", %{user: user, label: label} do
      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label)

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :quit_part_reason_changed, quit_part_reason: "bbl"}
      }
    end

    test "a quit/part reason sends NO bridge term — no session holds it", %{
      user: user,
      label: label
    } do
      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label)

      # The positive control is the assertion in the test above: the wire
      # event DID go out for this same write, so silence here is the bridge
      # being deliberately quiet, not the broadcast machinery being asleep.
      assert_receive %Phoenix.Socket.Broadcast{payload: %{kind: :quit_part_reason_changed}}
      refute_receive {:quit_part_reason_changed, _}, 100
    end

    test "clearing is announced too, as null", %{user: user, label: label} do
      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "bbl", label)
      assert_receive %Phoenix.Socket.Broadcast{payload: %{quit_part_reason: "bbl"}}

      {:ok, _} = UserSettings.put_quit_part_reason({:user, user.id}, "", label)

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :quit_part_reason_changed, quit_part_reason: nil}
      }
    end

    test "an auto-away reason reaches sessions as a term AND devices as an event", %{
      user: user,
      label: label
    } do
      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "idle", label)

      assert_receive {:auto_away_reason_changed, "idle"}

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :auto_away_reason_changed, auto_away_reason: "idle"}
      }
    end

    test "clearing the auto-away reason announces nil on both surfaces", %{
      user: user,
      label: label
    } do
      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "idle", label)
      assert_receive {:auto_away_reason_changed, "idle"}

      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "", label)

      assert_receive {:auto_away_reason_changed, nil}

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{kind: :auto_away_reason_changed, auto_away_reason: nil}
      }
    end

    test "a rejected value announces nothing on either key", %{user: user, label: label} do
      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_quit_part_reason({:user, user.id}, "bye\r\nJOIN #evil", label)

      assert {:error, %Ecto.Changeset{}} =
               UserSettings.put_auto_away_reason({:user, user.id}, "idle\r\nJOIN #evil", label)

      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :quit_part_reason_changed}}, 100
      refute_receive %Phoenix.Socket.Broadcast{payload: %{kind: :auto_away_reason_changed}}, 100
      refute_receive {:auto_away_reason_changed, _}, 100
    end

    test "another subject's bridge topic stays silent", %{user: user, label: label} do
      other_label = label(user_fixture())
      :ok = Phoenix.PubSub.subscribe(Grappa.PubSub, Topic.user_settings(other_label))

      {:ok, _} = UserSettings.put_auto_away_reason({:user, user.id}, "idle", label)

      assert_receive {:auto_away_reason_changed, "idle"}
      refute_receive {:auto_away_reason_changed, _}, 100
    end
  end

  # ---------------------------------------------------------------------------
  # #1374 P-S7 — the in-transaction (`!`) seam
  # ---------------------------------------------------------------------------

  describe "in-transaction seam (#1374 P-S7)" do
    # `Grappa.Visitors.create_anon/4` seeds the incognito upload TTL as the
    # third statement of an already-open `BusyRetry.run(fn ->
    # immediate_transaction(…) end)`. The retrying spelling ran TWO more
    # retry loops in there — `get_or_init/1` and `persist/1` — each sleeping
    # while holding the transaction's connection and each converting the
    # busy into a return value that `Repo.rollback/1` then surfaced as a 503
    # WITHOUT the enclosing engine ever spending its budget.
    #
    # What this measures: the `!` spelling has NO retry loop, so the armed
    # fault (which fires only at the top of a `BusyRetry.run` attempt) has
    # nothing to grab and the write lands; its retrying twin, on the same
    # armed faults, degrades. That is the whole difference between the two,
    # and it is what a mutant swapping `persist!/1` back to `persist/1`
    # breaks.
    #
    # What it does NOT establish: that a REAL SQLITE_BUSY raises through to
    # the caller's transaction. The pool_size:1 Sandbox cannot produce one
    # (that is why the injection seam exists), and the seam reaches only
    # code already inside a retry loop — the very thing the `!` variant
    # lacks. The raise-through is argued from `Repo.update/1`'s own
    # behaviour, not measured here.
    test "the `!` setters carry no retry loop, where their twins degrade" do
      seam_visitor = visitor_fixture()
      twin_visitor = visitor_fixture()

      Repo.BusyRetry.inject_transient_faults(10_000)

      assert {:ok, %Settings{}} =
               UserSettings.put_upload_ttl_seconds!({:visitor, seam_visitor.id}, 3_600)

      assert UserSettings.get_upload_ttl_seconds({:visitor, seam_visitor.id}) == 3_600

      assert {:error, :db_unavailable} =
               UserSettings.put_upload_ttl_seconds({:visitor, twin_visitor.id}, 3_600)

      assert UserSettings.get_upload_ttl_seconds({:visitor, twin_visitor.id}) == nil
    end
  end
end
